import AppKit
import UserNotifications

/// Just-In-Time download pipeline (Architecture.md §4.2, plan WS-3.6).
///
/// Queue items hold *provider coordinates*, not stream URLs. Links are
/// resolved through the daemon immediately before each attempt — and again
/// before every mirror failover or retry once they are older than
/// `linkFreshness` — so neither batch season downloads nor late failovers run
/// into 15–30 minute host token expiry (Invariant 8).
///
/// Execution model (one structured task per item run):
/// * `runs[itemID]` holds the run's task, a generation `token`, and the live
///   job. Every completion path checks its token, so a superseded run (cancel
///   → retry, quit) can never mutate the item's newer attempt.
/// * A cancelled run is *torn down* before the item may start again: the next
///   attempt never overlaps a still-exiting ffmpeg writing the same file.
/// * Failures carry a disposition (retry same mirror once / next mirror /
///   terminal), Android `DownloadStatus` parity: a full disk fails once
///   instead of burning through every mirror.
/// * Transfers write to `<base>.part` and are atomically renamed on success;
///   direct files resume with HTTP `Range`, HLS/DASH are remuxed by ffmpeg.
///
/// Every spawned ffmpeg process is registered with `DaemonSupervisor` so app
/// quit terminates downloads too (zero-orphan contract).
@MainActor
@Observable
final class DownloadService {
    static let shared = DownloadService()

    typealias FailureReason = DownloadPolicy.FailureReason

    nonisolated static let defaultUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    /// Links older than this are re-resolved before a new attempt.
    static let linkFreshness: TimeInterval = 120
    /// An attempt that added this much to a direct file shows a working
    /// mirror: its next interruption is not held against it…
    static let meaningfulGain: Int64 = 1_048_576
    /// …at most this many times in a row.
    static let maximumProgressResumes = 20
    private static let engineDownDetail = "The engine isn’t running"
    private static let noInternetDetail = "Waiting for the internet"

    private enum ActiveJob {
        case ffmpeg(FFmpegJob)
        case direct(DirectFileJob)

        func stop() {
            switch self {
            case .ffmpeg(let job): job.terminate()
            case .direct(let job): job.cancel()
            }
        }
    }

    private struct ActiveRun {
        let token: UUID
        let task: Task<Void, Never>
        var job: ActiveJob?
        /// The transfer is over and its file is being checked for holes.
        var isCheckingFile = false
    }

    private enum AttemptResult {
        case completed(URL)
        /// Playable, but the source left out this many pieces of the video.
        case incomplete(URL, missing: Int)
        case failed(FailureReason)
        /// Paused (direct), cancelled, superseded, or app quitting.
        case stopped
    }

    private enum ResolutionOutcome {
        case ready
        case failed(FailureReason)
        /// The engine is down: not this item's fault, so it waits in the queue.
        case engineUnavailable
        case stopped
    }

    /// Whether providers are available for link resolution. Injectable so
    /// tests can pin the engine state; production reads AppState.
    @ObservationIgnored
    var isEngineReady: () -> Bool = { AppState.shared.isEngineBootstrapped }
    /// Profile a newly queued download belongs to.
    @ObservationIgnored var originProfile: () -> UUID? = { ProfileStore.shared.activeID }
    /// Store name of an existing profile; nil when it was deleted.
    @ObservationIgnored var profileStoreName: (UUID) -> String? = { id in ProfileStore.shared.profiles.first { $0.id == id }?.storeName }
    /// Tests stop finalization at a boundary, as a crash there would.
    enum FinalizationBoundary: CaseIterable { case intentSaved, renamed, completionSaved }
    @ObservationIgnored var finalizationFault: ((FinalizationBoundary) -> Bool)?
    /// Test seam: an error the final rename fails with instead of running.
    @ObservationIgnored var finalizationRenameFault: (() -> Error?)?
    @ObservationIgnored
    var engineFailure: () -> String? = {
        if case .error(let message) = AppState.shared.daemonState { return message }
        return nil
    }
    /// Production waits on connection changes. Fixtures that supply their own
    /// readiness closures can disable this and use the cancellable poll below.
    @ObservationIgnored
    var engineWait: (() async throws -> Void)? = { try await AppState.shared.waitForUsableEngine() }

    /// Link resolution (the daemon's `/links`). `refresh` skips the engine's
    /// short-lived copy of an earlier answer. Injectable for end-to-end queue
    /// tests against a local HTTP server.
    @ObservationIgnored
    var linkResolver: (_ provider: String, _ data: String, _ refresh: Bool) async throws -> LinksResponseDto

    /// Engine relay registration for credentialed streams.
    /// Injectable so queue tests can run against a real engine they launch.
    @ObservationIgnored
    var relayRegistrar: @Sendable ([MediaRelayResourceDto]) async throws -> DaemonClient.MediaRelaySession = {
        try await DaemonClient.shared.registerMediaRelay($0)
    }
    @ObservationIgnored
    var relayRevoker: @Sendable (String) async -> Void = { await DaemonClient.shared.revokeMediaRelay(sessionID: $0) }

    /// Extractor keep-alive of a link while it is downloaded. Injectable like the relay.
    @ObservationIgnored
    var verifierStarter: @Sendable (_ source: String, _ extractorData: String) async throws -> String? = {
        try await DaemonClient.shared.startExtractorVerifier(source: $0, extractorData: $1)
    }
    @ObservationIgnored
    var verifierStopper: @Sendable (String) async -> Void = { await DaemonClient.shared.stopExtractorVerifier(jobId: $0) }

    /// How many pieces a finished HLS download lacks. Injectable to hold that check open.
    @ObservationIgnored
    var missingPieces: @Sendable (URL) async -> Int = { DownloadPolicy.missingPieces(inMP4: $0) }

    /// The drives, and whether the internet can be reached. Injectable, so that
    /// tests can fill a disk, pull out a drive or end the internet.
    @ObservationIgnored
    var drives = DownloadPolicy.Drives()
    @ObservationIgnored
    var internetWorks: @Sendable () async -> Bool = { await DownloadPolicy.internetWorks() }

    /// No progress for this long while downloading → the watchdog stops the
    /// attempt as stalled (ffmpeg's own `-rw_timeout` usually fires first).
    @ObservationIgnored
    var stallTimeout: TimeInterval = 120
    @ObservationIgnored
    var watchdogInterval: TimeInterval = 15

    private(set) var queue: [QueueItem] = []
    @ObservationIgnored private var runs: [UUID: ActiveRun] = [:]
    @ObservationIgnored private var teardowns: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var notificationPermissionRequested = false
    @ObservationIgnored private var powerActivity: NSObjectProtocol?
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private var isTerminating = false
    /// True while the Mac has no network path: nothing new starts, and the
    /// transfers that were running are paused until the path returns.
    private(set) var isNetworkSuspended = false
    @ObservationIgnored private var networkPausedIDs: Set<UUID> = []
    /// True while there is a network but no internet behind it: nothing new
    /// starts until a look finds it back.
    private(set) var isInternetHeld = false
    /// Looks again every minute while something is held.
    @ObservationIgnored private var holdTask: Task<Void, Never>?
    /// Drives whose hold was announced (nil: the startup disk): once for all
    /// downloads that wait for it.
    @ObservationIgnored private(set) var announcedDrives: Set<String?> = []

    /// Monotonic trigger bumped on additions, state transitions, and
    /// completions — refreshes storage usage and the Dock badge, also while
    /// no window is open.
    private(set) var activityTrigger: Int = 0 {
        didSet { DockBadge.update(count: totalActiveOrQueuedCount) }
    }

    @ObservationIgnored private var completedIndex: [String: DownloadRecord] = [:]
    @ObservationIgnored private var completedIndexVersion: UInt64?

    /// A finished video as it lies on its drive.
    struct FileState: Equatable, Sendable {
        var availability: FileAvailability
        var bytes: Int64
        var hasKey: Bool
    }
    /// What views show of the finished videos, by record. They never ask the
    /// drive themselves: one that sleeps, or a share whose server is gone,
    /// would stop the whole app while it draws.
    private(set) var files: [UUID: FileState] = [:]
    @ObservationIgnored private var filesPass = 0

    private init() {
        linkResolver = { provider, data, refresh in
            try await DaemonClient.shared.links(provider: provider, data: data, refresh: refresh)
        }
        do {
            try restorePersistedQueue()
            removeOrphanedPartials()
        } catch {
            _ = LibraryStore.shared.readForDisplay(or: false, { throw error })
        }
        let signs: [(NotificationCenter, Notification.Name)] = [
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didMountNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didUnmountNotification),
            (.default, NSApplication.didBecomeActiveNotification),
        ]
        for (center, name) in signs {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshFiles()
                    await self?.lookAgain()
                }
            }
        }
        refreshFiles()
        // For the restored items, once the app is there.
        Task { @MainActor [weak self] in self?.activityTrigger += 1 }
    }

    /// Tests: forget an item's in-memory state, as quitting would, so the
    /// next restore decides its fate from the durable record and the files.
    func discardInMemoryItem(id: UUID) {
        runs[id]?.task.cancel()
        runs[id] = nil
        queue.removeAll { $0.id == id }
    }

    func retryRestoringQueue() throws {
        try restorePersistedQueue()
        removeOrphanedPartials()
        drainQueue()
    }

    /// Deletes `.part` files left by transfers that no longer exist (crash,
    /// force-quit, record cleared on another profile). Only files carrying
    /// our `.part.json` resume sidecar are touched — other apps (Firefox)
    /// also use `.part` in shared folders like ~/Movies.
    private func removeOrphanedPartials() {
        guard let records: [DownloadRecord] = LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.downloadRecords() }) else { return }
        // An empty list proves nothing: the store may have been replaced.
        guard !records.isEmpty else { return }
        DownloadKeys.standard.removeAll(except: Set(records.map(\.id)))
        let directories = Set([UserPreferences.shared.downloadDirectory] + records.map { $0.destinationURL.deletingLastPathComponent() })
        // An ffmpeg that outlived a crash of the app still writes one of the
        // queue's files; it is stopped before those files are looked at.
        let unfinished = Set(queue.map { $0.partURL.path })
        let ffmpeg = unfinished.isEmpty || AppEnvironment.isUnitTestHost ? nil : Self.ffmpegBinaryPath()
        Task.detached(priority: .utility) {
            if let ffmpeg { await OrphanedTransfers.reap(ffmpegPath: ffmpeg, parts: unfinished) }
            let removed = await Self.sweepOrphanedPartials(in: Array(directories)) {
                Set(DownloadService.shared.queue.map { Self.realPath($0.partURL) })
            }
            if removed > 0 {
                DaemonLog.client("download.orphans_removed", fields: ["count": "\(removed)"])
            }
        }
    }

    /// Deletes the orphaned `.part` files in `directories`; returns how many.
    /// The queue's own files (`live`) are asked for after the folders were
    /// read: a download that starts meanwhile is then either not in the
    /// listing or in the queue.
    nonisolated static func sweepOrphanedPartials(in directories: [URL], live: @MainActor @Sendable () -> Set<String>) async -> Int {
        let found = orphanedPartials(in: directories, live: [])
        guard !found.isEmpty else { return 0 }
        let inUse = await live()
        let removed = found.filter { !inUse.contains(realPath($0)) }
        for url in removed {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: DirectFileJob.metadataURL(forPart: url))
        }
        return removed.count
    }

    /// One spelling for a file whose folder is known under two paths, one of
    /// them through a link. The file itself needn't exist.
    nonisolated static func realPath(_ file: URL) -> String {
        file.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(file.lastPathComponent).path
    }

    /// `.part` files in `directories` (non-recursive) that have a valid
    /// resume sidecar and whose path is not in `live`.
    nonisolated static func orphanedPartials(in directories: [URL], live: Set<String>) -> [URL] {
        let manager = FileManager.default
        return Set(directories.map { $0.resolvingSymlinksInPath() }).flatMap { directory -> [URL] in
            let contents = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            // A resume sidecar can outlive its part (a crash right after the
            // completed video was committed); it is swept with the same proof.
            let parts = Set(contents.filter { $0.pathExtension == "part" }
                + contents.filter { $0.pathExtension == "json" && $0.deletingPathExtension().pathExtension == "part" }
                    .map { $0.deletingPathExtension() })
            return parts.sorted { $0.path < $1.path }.filter { url in
                guard !live.contains(realPath(url)),
                      let data = try? Data(contentsOf: DirectFileJob.metadataURL(forPart: url)),
                      (try? JSONDecoder().decode(DirectFileJob.ResumeMetadata.self, from: data)) != nil else { return false }
                return true
            }
        }
    }

    // MARK: - Queries

    var activeCount: Int {
        queue.filter { $0.state == .downloading || $0.state == .resolving }.count
    }

    var totalActiveOrQueuedCount: Int {
        queue.filter { $0.state.isActive }.count
    }

    /// Downloads that quitting would cut short (quit confirmation): those
    /// under way, and paused ones that hold a frozen ffmpeg, which starts over.
    /// A paused direct file goes on from its part and doesn't count.
    var transfersInFlight: Int {
        queue.filter { item in
            if item.state == .paused, case .ffmpeg? = runs[item.id]?.job { return true }
            return item.state == .downloading || item.state == .resolving
        }.count
    }

    func queueItem(forProvider provider: String, episodeData: String) -> QueueItem? {
        if let active = queue.last(where: { $0.provider == provider && $0.episodeData == episodeData && $0.state.isActive }) {
            return active
        }
        return queue.last(where: { $0.provider == provider && $0.episodeData == episodeData })
    }

    /// Active (not finished) queue item for an episode, if any.
    func activeItem(forProvider provider: String, episodeData: String) -> QueueItem? {
        queue.last { $0.provider == provider && $0.episodeData == episodeData && $0.state.isActive }
    }

    /// Completed download whose file is still on disk: asks the drive, so not
    /// for a view's body, which takes `shownRecord`.
    func completedRecord(provider: String, episodeData: String) -> DownloadRecord? {
        indexedRecord(provider: provider, episodeData: episodeData).flatMap { $0.existsOnDisk ? $0 : nil }
    }

    /// The same as the last look at the drives found it (`files`).
    func shownRecord(provider: String, episodeData: String) -> DownloadRecord? {
        guard let record = indexedRecord(provider: provider, episodeData: episodeData),
              files[record.id].map({ $0.availability == .present }) ?? true else { return nil }
        return record
    }

    /// Looks at the finished videos, off the main thread.
    @discardableResult
    func refreshFiles() -> Task<Void, Never>? {
        guard let records: [DownloadRecord] = LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.downloadRecords() }) else { return nil }
        let wanted = records.filter { $0.status == .completed }.map { (id: $0.id, url: $0.destinationURL) }
        filesPass += 1
        let pass = filesPass
        return Task {
            let found = await Task.detached(priority: .utility) {
                Dictionary(wanted.map { file in
                    (file.id, FileState(availability: Self.availability(of: file.url), bytes: Self.fileSize(file.url),
                                        hasKey: DownloadKeys.standard.hasKey(file.id)))
                }, uniquingKeysWith: { first, _ in first })
            }.value
            // A look that began later knows better.
            if pass == filesPass, files != found { files = found }
        }
    }

    /// Backed by an index rebuilt once per change of the download records —
    /// episode rows used to fetch every record on every render.
    private func indexedRecord(provider: String, episodeData: String) -> DownloadRecord? {
        let version = LibraryStore.shared.downloadsVersion
        if completedIndexVersion != version {
            var index: [String: DownloadRecord] = [:]
            // Newest first: the most recent completed copy wins.
            guard let records: [DownloadRecord] = LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.downloadRecords() }) else { return nil }
            for record in records where record.status == .completed {
                let key = Self.key(provider: record.provider, episodeData: record.episodeData)
                if index[key] == nil { index[key] = record }
            }
            completedIndex = index
            completedIndexVersion = version
        }
        return completedIndex[Self.key(provider: provider, episodeData: episodeData)]
    }

    /// The key of a downloaded file whose source sends it encrypted, for the
    /// player alone; nil for every other file.
    func savedKey(for file: URL) -> ClearKeyDto? {
        guard let records: [DownloadRecord] = LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.downloadRecords() }) else { return nil }
        return records.first { $0.status == .completed && $0.destinationURL.path == file.path }
            .flatMap { DownloadKeys.standard.key($0.id) }
    }

    private static func key(provider: String, episodeData: String) -> String {
        "\(provider)\u{0}\(episodeData)"
    }

    // MARK: - Filename safety (U-49)

    nonisolated static func sanitizedFileName(_ raw: String) -> String {
        DownloadPolicy.sanitizedFileName(raw)
    }

    /// How two paths are compared: Mac volumes ignore case by default, and
    /// write one accented name in more than one way.
    nonisolated static func pathKey(_ url: URL) -> String {
        url.standardizedFileURL.path.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// First destination for `baseName` that collides neither with a file on
    /// disk (any video extension or an in-progress `.part`) nor with a path
    /// in `reserved` (base paths without extension).
    nonisolated static func uniqueDestination(
        directory: URL,
        baseName: String,
        reserved: Set<String> = [],
    ) -> URL {
        uniqueDestination(directory: directory, baseName: baseName,
                          reservedKeys: Set(reserved.map { pathKey(URL(fileURLWithPath: $0)) }))
    }

    /// The same, with the reserved base paths given as [pathKey]s.
    private nonisolated static func uniqueDestination(directory: URL, baseName: String, reservedKeys: Set<String>) -> URL {
        let base = sanitizedFileName(baseName)
        let fm = FileManager.default
        func isTaken(_ stem: URL) -> Bool {
            if reservedKeys.contains(pathKey(stem)) { return true }
            if fm.fileExists(atPath: stem.appendingPathExtension("part").path) { return true }
            return DownloadPolicy.videoExtensions.contains { fm.fileExists(atPath: stem.appendingPathExtension($0).path) }
        }
        var stem = directory.appendingPathComponent(base)
        var counter = 2
        while isTaken(stem) {
            stem = directory.appendingPathComponent("\(base) (\(counter))")
            counter += 1
        }
        return stem.appendingPathExtension("mp4")
    }

    /// Base paths currently claimed by queue items and completed records,
    /// as [pathKey]s.
    private func reservedBasePaths(excluding itemID: UUID? = nil) throws -> Set<String> {
        var paths = Set<String>()
        for item in queue where item.id != itemID {
            paths.insert(Self.pathKey(item.baseURL))
        }
        for record in try LibraryStore.shared.downloadRecords() where record.id != itemID && record.status == .completed {
            paths.insert(Self.pathKey(record.destinationURL.deletingPathExtension()))
        }
        return paths
    }

    // MARK: - Queueing

    /// Preferred entry point: the service picks a collision-free destination.
    @discardableResult
    func enqueue(_ request: Request, reportDuplicates: Bool = true) -> EnqueueResult {
        // An earlier try that failed or was cancelled still holds the title's
        // name: continue it, or drop it before a name is chosen. Only the same
        // request goes on: an item keeps its extension and its profile.
        if activeItem(forProvider: request.provider, episodeData: request.episodeData) == nil,
           completedRecord(provider: request.provider, episodeData: request.episodeData) == nil,
           let earlier = queue.last(where: { $0.provider == request.provider && $0.episodeData == request.episodeData
               && $0.state.isFinished && $0.state != .completed }) {
            if earlier.providerID == request.providerID, earlier.originProfileID == originProfile(),
               earlier.preferredSource == request.preferredSource,
               Self.pathKey(earlier.destinationURL.deletingLastPathComponent()) == Self.pathKey(request.directory) {
                retry(earlier)
                return earlier.state == .failed || earlier.state == .cancelled ? .persistenceFailed : .enqueued
            }
            // While its process is still exiting, its name stays taken.
            if teardowns[earlier.id] == nil, !dropFinished(earlier) { return .persistenceFailed }
        }
        let reserved: Set<String>
        do { reserved = try reservedBasePaths() }
        catch { AppState.shared.presentError("Couldn’t read download records: \(error.localizedDescription)"); return .persistenceFailed }
        let destination = Self.uniqueDestination(directory: request.directory, baseName: request.baseName, reservedKeys: reserved)
        return enqueue(
            title: request.title,
            episodeLabel: request.episodeLabel,
            provider: request.provider,
            providerID: request.providerID,
            episodeData: request.episodeData,
            resolvedDestination: destination,
            durationSeconds: request.durationSeconds,
            reportDuplicates: reportDuplicates,
            preferredSource: request.preferredSource,
        )
    }

    /// Queues many episodes (season download). Already-queued and
    /// already-downloaded episodes are skipped silently and summarized once.
    /// The records are read once and the new ones saved together: one read
    /// and one save per episode froze the app for a very long season.
    @discardableResult
    func enqueueBatch(_ requests: [Request]) -> (enqueued: Int, skipped: Int) {
        guard dropCancelledTries(of: requests) else { return (0, requests.count) }
        var reserved: Set<String>
        do { reserved = try reservedBasePaths() }
        catch {
            AppState.shared.presentError("Couldn’t read download records: \(error.localizedDescription)")
            return (0, requests.count)
        }
        var activeKeys = Set<String>()
        var finishedKeys = Set<String>()
        for item in queue {
            let key = Self.key(provider: item.provider, episodeData: item.episodeData)
            if item.state.isActive { activeKeys.insert(key) } else { finishedKeys.insert(key) }
        }

        var items: [QueueItem] = []
        var earlierTries: [Request] = []
        var skipped = 0
        let now = Date()
        let origin = originProfile()
        for request in requests {
            let key = Self.key(provider: request.provider, episodeData: request.episodeData)
            guard !activeKeys.contains(key),
                  completedRecord(provider: request.provider, episodeData: request.episodeData) == nil else {
                skipped += 1
                continue
            }
            activeKeys.insert(key)
            if finishedKeys.contains(key) {
                earlierTries.append(request)
                continue
            }
            let destination = Self.uniqueDestination(directory: request.directory, baseName: request.baseName, reservedKeys: reserved)
            reserved.insert(Self.pathKey(destination.deletingPathExtension()))
            items.append(QueueItem(
                title: request.title,
                episodeLabel: request.episodeLabel,
                provider: request.provider,
                episodeData: request.episodeData,
                destinationURL: destination,
                durationSeconds: request.durationSeconds,
                // Distinct times: the queue is restored in this order.
                createdAt: now.addingTimeInterval(Double(items.count) * 0.001),
                providerID: request.providerID,
                preferredSource: request.preferredSource,
                originProfileID: origin,
            ))
        }

        if !items.isEmpty {
            let records = items.map { item in
                NewDownloadRecord(id: item.id, title: item.title, episodeLabel: item.episodeLabel, provider: item.provider,
                                  providerID: item.providerID, episodeData: item.episodeData, destinationPath: item.destinationURL.path,
                                  durationSeconds: item.durationSeconds, createdAt: item.createdAt,
                                  preferredSource: item.preferredSource?.storage, originProfileID: item.originProfileID)
            }
            do { try LibraryStore.shared.insertDownloadRecords(records) }
            catch {
                AppState.shared.presentError("Couldn’t save the downloads: \(error.localizedDescription)")
                return (0, requests.count)
            }
            queue.append(contentsOf: items)
            activityTrigger += 1
            requestNotificationPermissionIfNeeded()
            drainQueue()
        }
        var enqueued = items.count
        for request in earlierTries {
            if enqueue(request, reportDuplicates: false) == .enqueued {
                enqueued += 1
            } else {
                skipped += 1
            }
        }
        if enqueued == 0, skipped > 0 {
            AppState.shared.presentError(
                skipped == 1 ? "That episode is already downloaded or queued"
                    : "All \(skipped) episodes are already downloaded or queued",
            )
        }
        return (enqueued, skipped)
    }

    /// A cancelled download has no partial file to continue, so a batch takes
    /// it off the list, all with one save, and queues it as a new one.
    /// Returns false when that couldn't be saved.
    private func dropCancelledTries(of requests: [Request]) -> Bool {
        var tries: [String: [QueueItem]] = [:]
        for item in queue { tries[Self.key(provider: item.provider, episodeData: item.episodeData), default: []].append(item) }
        var dropped: [QueueItem] = []
        for request in requests {
            // Removed from the lookup: one episode can be asked for twice.
            guard let items = tries.removeValue(forKey: Self.key(provider: request.provider, episodeData: request.episodeData)),
                  // While its process is still exiting, its name stays taken.
                  items.allSatisfy({ $0.state == .cancelled && teardowns[$0.id] == nil }),
                  completedRecord(provider: request.provider, episodeData: request.episodeData) == nil else { continue }
            dropped += items
        }
        guard !dropped.isEmpty else { return true }
        let ids = Set(dropped.map(\.id))
        guard LibraryStore.shared.perform({ try LibraryStore.shared.deleteDownloadRecords(ids: Array(ids)) }) else { return false }
        for item in dropped { discardPartialFiles(for: item) }
        queue.removeAll { ids.contains($0.id) }
        return true
    }

    /// Compatibility entry point taking an explicit destination. A
    /// destination that collides with another item is moved to a free name.
    @discardableResult
    func enqueue(
        title: String,
        episodeLabel: String,
        provider: String,
        episodeData: String,
        destinationURL: URL,
        durationSeconds: Double? = nil,
    ) -> Bool {
        let reserved: Set<String>
        do { reserved = try reservedBasePaths() }
        catch { AppState.shared.presentError("Couldn’t read download records: \(error.localizedDescription)"); return false }
        let stem = destinationURL.deletingPathExtension()
        let destination: URL
        if reserved.contains(Self.pathKey(stem))
            || DownloadPolicy.videoExtensions.contains(where: { FileManager.default.fileExists(atPath: stem.appendingPathExtension($0).path) }) {
            destination = Self.uniqueDestination(
                directory: destinationURL.deletingLastPathComponent(),
                baseName: stem.lastPathComponent,
                reservedKeys: reserved,
            )
        } else {
            destination = destinationURL
        }
        return enqueue(
            title: title,
            episodeLabel: episodeLabel,
            provider: provider,
            episodeData: episodeData,
            resolvedDestination: destination,
            durationSeconds: durationSeconds,
            reportDuplicates: true,
        ) == .enqueued
    }

    private func enqueue(
        title: String,
        episodeLabel: String,
        provider: String,
        providerID: String? = nil,
        episodeData: String,
        resolvedDestination: URL,
        durationSeconds: Double?,
        reportDuplicates: Bool,
        preferredSource: DownloadPolicy.SourceChoice? = nil,
    ) -> EnqueueResult {
        // Identity is provider + data: meta-providers can share data strings.
        if activeItem(forProvider: provider, episodeData: episodeData) != nil {
            if reportDuplicates {
                AppState.shared.presentError("“\(episodeLabel)” is already in the download queue")
            }
            return .alreadyQueued
        }
        if completedRecord(provider: provider, episodeData: episodeData) != nil {
            if reportDuplicates {
                AppState.shared.presentError("“\(episodeLabel)” is already downloaded")
            }
            return .alreadyDownloaded
        }

        // Drop a stale finished entry for the same episode from the list;
        // its record goes too unless it's a completed download (which lives
        // on in Downloaded Titles).
        let stale = queue.filter {
            $0.provider == provider && $0.episodeData == episodeData && $0.state.isFinished
        }
        for item in stale {
            guard dropFinished(item) else { return .persistenceFailed }
        }

        let item = QueueItem(
            title: title,
            episodeLabel: episodeLabel,
            provider: provider,
            episodeData: episodeData,
            destinationURL: resolvedDestination,
            durationSeconds: durationSeconds,
            providerID: providerID,
            preferredSource: preferredSource,
            originProfileID: originProfile(),
        )
        queue.append(item)
        activityTrigger += 1
        guard upsertRecord(for: item) else { return .persistenceFailed }
        requestNotificationPermissionIfNeeded()
        drainQueue()
        return .enqueued
    }

    /// A video that has its final name, but whose completion could not be
    /// saved, is a finished download: it is recorded now, before its row would
    /// take its key along. True when that still fails and the row has to stay.
    private func isUnrecordedVideo(_ item: QueueItem) -> Bool {
        func holdsVideo() -> Bool {
            guard item.state == .failed, case .finalizeFailed = item.failureReason else { return false }
            return FileManager.default.fileExists(atPath: item.destinationURL.path) && !FileManager.default.fileExists(atPath: item.partURL.path)
        }
        guard holdsVideo() else { return false }
        reconcileFinalizing(item)
        return holdsVideo()
    }

    /// Takes a finished item off the list. A completed download keeps its
    /// record and file; anything else loses its record and partial files.
    private func dropFinished(_ item: QueueItem) -> Bool {
        if isUnrecordedVideo(item) { return false }
        if item.state != .completed {
            guard LibraryStore.shared.perform({ try LibraryStore.shared.deleteDownloadRecord(id: item.id) }) else { return false }
            discardPartialFiles(for: item)
        }
        queue.removeAll { $0.id == item.id }
        return true
    }

    // MARK: - Transport controls

    /// ffmpeg remuxes are frozen with SIGSTOP (keeps the stream position for
    /// short pauses); direct files stop and later resume with HTTP Range.
    /// Either way a paused item frees its concurrency slot.
    func pause(_ item: QueueItem) {
        if item.state == .paused {
            // A user pause of a network-held or resume-pending item sticks.
            guard item.resumeRequested || item.isHeld || networkPausedIDs.contains(item.id) else { return }
            item.resumeRequested = false
            item.isHeld = false
            networkPausedIDs.remove(item.id)
            item.statusDetail = nil
            activityTrigger += 1
            upsertRecord(for: item)
            return
        }
        guard item.state == .downloading || item.state == .resolving || item.state == .queued else { return }

        if item.state == .queued {
            item.state = .paused
            item.resumeRequested = false
            item.isHeld = false
            networkPausedIDs.remove(item.id)
            item.statusDetail = nil
            activityTrigger += 1
            upsertRecord(for: item)
            return
        }

        // A finished file being checked: ending the run now would throw it
        // away, and the next attempt would download it all again.
        if let run = runs[item.id], run.isCheckingFile { return }

        // Nothing is transferring yet: links are looked for, or the transfer
        // is being prepared. The run is dropped; it notices before it starts.
        if item.state == .resolving || runs[item.id]?.job == nil {
            item.state = .paused
            item.resumeRequested = false
            item.statusDetail = nil
            if let run = runs[item.id] {
                run.task.cancel()
                runs[item.id] = nil
            }
            activityTrigger += 1
            upsertRecord(for: item)
            updatePowerAssertion()
            drainQueue()
            return
        }

        guard item.state == .downloading, let run = runs[item.id], let job = run.job else { return }
        switch job {
        case .ffmpeg(let ffmpeg):
            guard ffmpeg.suspend() else { return }
            item.state = .paused
        case .direct(let direct):
            item.state = .paused
            direct.cancel()
        }
        item.resumeRequested = false
        item.speedBytesPerSecond = 0
        activityTrigger += 1
        upsertRecord(for: item)
        updatePowerAssertion()
        drainQueue()
    }

    /// Every way back into an active transfer passes admission: a frozen
    /// ffmpeg process stays stopped until `drainQueue` grants it a slot and
    /// the network is available; anything else re-queues.
    func resume(_ item: QueueItem) {
        guard item.state == .paused else { return }
        endInternetHold()
        resumePaused(item)
    }

    private func resumePaused(_ item: QueueItem) {
        item.isHeld = false
        if item.awaitsFinalization {
            reconcileFinalizing(item)
            activityTrigger += 1
            drainQueue()
            return
        }
        if let run = runs[item.id], case .ffmpeg? = run.job {
            item.resumeRequested = true
            item.statusDetail = isNetworkSuspended ? "Waiting for network" : "Waiting for a free slot"
            upsertRecord(for: item)
        } else {
            // Direct file (resumes from its .part) or restored after relaunch.
            item.state = .queued
            item.statusDetail = isNetworkSuspended ? "Waiting for network" : nil
            upsertRecord(for: item)
        }
        activityTrigger += 1
        updatePowerAssertion()
        drainQueue()
    }

    // MARK: - Connectivity

    /// Network path lost: pause every running transfer (direct files keep
    /// their `.part` for a Range resume) and hold the queue. Items the user
    /// paused themselves are not touched and stay paused on reconnect.
    func suspendForNetworkLoss() {
        guard !isNetworkSuspended else { return }
        isNetworkSuspended = true
        let running = queue.filter { $0.state == .downloading }
        for item in running {
            // Before the pause saves the item: a hold is not the user's pause.
            networkPausedIDs.insert(item.id)
            pause(item)
            if item.state == .paused {
                item.statusDetail = "Waiting for network"
            } else {
                networkPausedIDs.remove(item.id)
            }
        }
        activityTrigger += 1
        DaemonLog.client("downloads.network_suspended", fields: ["paused": String(networkPausedIDs.count)])
    }

    /// Network path back: resume what connectivity loss paused, then drain.
    func resumeAfterNetworkReturn() {
        guard isNetworkSuspended else { return }
        isNetworkSuspended = false
        endInternetHold()
        let ids = networkPausedIDs
        networkPausedIDs.removeAll()
        for item in queue where ids.contains(item.id) && item.state == .paused {
            item.statusDetail = nil
            resume(item)
        }
        for item in queue where item.statusDetail == "Waiting for network" { item.statusDetail = nil }
        activityTrigger += 1
        drainQueue()
        DaemonLog.client("downloads.network_resumed", fields: ["resumed": String(ids.count)])
    }

    // MARK: - Holds

    private var heldItems: [QueueItem] { queue.filter { $0.isHeld && $0.state.isActive } }

    /// Back to the queue until there is room or the drive is there again.
    /// Nothing is asked of a site meanwhile.
    private func holdBack(_ item: QueueItem, _ reason: FailureReason) {
        item.isHeld = true
        // Without this a stream of unknown size would fill the disk anew each time.
        if reason == .diskFull { item.neededBytes = max(item.neededBytes ?? 0, item.bytesWritten) }
        item.speedBytesPerSecond = 0
        discardWorthlessPart(of: item)
        requeue(item, detail: Self.holdDetail(reason, item))
        announceHold(of: item)
    }

    private static func holdDetail(_ reason: FailureReason, _ item: QueueItem) -> String {
        if case .driveMissing(let name) = reason { return "Waiting for the drive “\(name)”" }
        return "Waiting for free space" + (DownloadPolicy.externalDrive(of: item.directory).map { " on “\($0)”" } ?? "")
    }

    private func announceHold(of item: QueueItem) {
        if announcedDrives.insert(DownloadPolicy.externalDrive(of: item.directory)).inserted {
            DaemonLog.client("downloads.held", fields: ["item": item.id.uuidString])
            notify(.held(item.statusDetail ?? ""), item)
        }
        watchHolds()
    }

    /// The internet is gone behind the network. No source is to blame, so all
    /// of them are tried again afterwards.
    private func holdForInternet(_ item: QueueItem) {
        isInternetHeld = true
        item.resetForRetry()
        item.forceResolve = true
        requeue(item, detail: Self.noInternetDetail)
        DaemonLog.client("downloads.internet_held")
        watchHolds()
    }

    private func endInternetHold() {
        guard isInternetHeld else { return }
        isInternetHeld = false
        for item in queue where item.statusDetail == Self.noInternetDetail { item.statusDetail = nil }
    }

    private func watchHolds() {
        guard holdTask == nil, !isTerminating else { return }
        holdTask = Task { @MainActor [weak self] in
            while true {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard let self else { return }
                guard !self.heldItems.isEmpty || self.isInternetHeld else {
                    self.announcedDrives = []
                    self.holdTask = nil
                    return
                }
                await self.lookAgain()
            }
        }
    }

    /// Lets go on what waited for room, its drive or the internet, where that
    /// is back. What still has to wait isn't touched.
    func lookAgain() async {
        let held = heldItems.map { (id: $0.id, directory: $0.directory, part: $0.partURL, total: $0.neededBytes) }
        guard !held.isEmpty || isInternetHeld else { return }
        let drives = self.drives
        let free = await Task.detached(priority: .utility) {
            Set(held.filter { DownloadService.destinationProblem($0.directory, part: $0.part, total: $0.total, drives: drives)?.isHold != true }.map { $0.id })
        }.value
        if isInternetHeld, await internetWorks() { endInternetHold() }
        guard !isTerminating else { return }
        for item in heldItems where free.contains(item.id) {
            item.isHeld = false
            item.statusDetail = nil
            if item.state == .paused { resumePaused(item) }
        }
        drainQueue()
    }

    /// Cancels an *active* item. Finished items are never touched — a
    /// completed download must not lose its file to a bulk cancel.
    func cancel(_ item: QueueItem) {
        guard item.state.isActive else { return }
        item.state = .cancelled
        item.statusDetail = nil
        item.speedBytesPerSecond = 0
        activityTrigger += 1
        upsertRecord(for: item)
        stopRun(for: item, discardPartial: true)
        updatePowerAssertion()
        drainQueue()
    }

    func cancelAll() {
        // Snapshot first: cancelling drains the queue, and draining must not
        // start items we are about to cancel.
        let targets = queue.filter { $0.state.isActive }
        for item in targets {
            item.state = .cancelled
            item.statusDetail = nil
            upsertRecord(for: item)
        }
        for item in targets {
            stopRun(for: item, discardPartial: true)
        }
        activityTrigger += 1
        updatePowerAssertion()
        drainQueue()
    }

    /// "Download Next": moves a waiting item ahead of every other waiting
    /// item (Android queue reordering). Persisted via its queue timestamp.
    func moveToFront(_ item: QueueItem) {
        guard item.state == .queued, let index = queue.firstIndex(where: { $0.id == item.id }) else { return }
        let waiting = queue.filter { $0.state == .queued && $0.id != item.id }
        if let earliest = waiting.map(\.createdAt).min(), earliest <= item.createdAt {
            item.createdAt = earliest.addingTimeInterval(-1)
        }
        queue.remove(at: index)
        let insertAt = queue.firstIndex { $0.state == .queued } ?? queue.count
        queue.insert(item, at: insertAt)
        activityTrigger += 1
        upsertRecord(for: item)
        guard item.isHeld || isInternetHeld else { return }
        item.isHeld = false
        item.statusDetail = nil
        endInternetHold()
        drainQueue()
    }

    func retry(_ item: QueueItem) {
        guard item.state == .failed || item.state == .cancelled else { return }
        endInternetHold()
        // A finished transfer whose rename failed: retry the rename, never the
        // download (a re-download would delete the finished part first).
        if case .finalizeFailed = item.failureReason {
            reconcileFinalizing(item)
            activityTrigger += 1
            drainQueue()
            return
        }
        // Its destination may have been taken while it sat failed.
        let reserved: Set<String>
        do { reserved = try reservedBasePaths(excluding: item.id) }
        catch { AppState.shared.presentError("Couldn’t read download records: \(error.localizedDescription)"); return }
        let stem = item.baseURL
        if reserved.contains(Self.pathKey(stem))
            || DownloadPolicy.videoExtensions.contains(where: { FileManager.default.fileExists(atPath: stem.appendingPathExtension($0).path) }) {
            item.destinationURL = Self.uniqueDestination(
                directory: stem.deletingLastPathComponent(),
                baseName: stem.lastPathComponent,
                reservedKeys: reserved,
            )
        }
        item.resetForRetry()
        // The engine remembers links for minutes: the ones that just failed.
        item.forceResolve = true
        item.state = .queued
        activityTrigger += 1
        upsertRecord(for: item)
        drainQueue()
    }

    /// Removes an item from the Active Queue list. For a completed item this
    /// only hides the row — the file and its Downloaded Titles entry stay.
    func removeFromQueue(_ item: QueueItem) {
        if item.state.isActive {
            cancel(item)
        }
        if isUnrecordedVideo(item) { return }
        if item.state != .completed {
            guard LibraryStore.shared.perform({ try LibraryStore.shared.deleteDownloadRecord(id: item.id) }) else { return }
            if teardowns[item.id] == nil { discardPartialFiles(for: item) }
        }
        queue.removeAll { $0.id == item.id }
        activityTrigger += 1
        drainQueue()
    }

    enum DeletionResult: Equatable {
        /// File and records removed; sidecars that could not be removed are named.
        case deleted(sidecarFailures: [String])
        /// An active transfer is still producing this file.
        case busy
        /// The file is not there, but its folder is: nothing was changed.
        /// `forgetMissingDownload` removes the record if the user wants that.
        case fileMissing
        /// The volume is not mounted: the file may still exist.
        case volumeUnavailable
        /// Nothing was removed, or the records could not be updated afterwards.
        case failed(String)

        var message: String? {
            switch self {
            case .deleted(let failures):
                return failures.isEmpty ? nil : "The video was deleted, but these subtitle files could not be removed: \(failures.joined(separator: ", "))"
            case .busy: return "This download is still in progress. Cancel it first."
            case .fileMissing: return "The downloaded file is no longer at its saved location. You can remove it from the list instead."
            case .volumeUnavailable: return "The disk that holds this download is not connected. Connect it and try again."
            case .failed(let detail): return "Couldn’t delete the download: \(detail)"
            }
        }
    }

    enum FileAvailability: Equatable { case present, missing, volumeUnavailable }

    /// An unplugged volume is "unavailable", never "definitely absent".
    nonisolated static func availability(of url: URL) -> FileAvailability {
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) { return .present }
        let components = url.standardizedFileURL.pathComponents
        if components.count > 2, components[1] == "Volumes",
           !manager.fileExists(atPath: "/Volumes/" + components[2]) { return .volumeUnavailable }
        return .missing
    }

    /// Deletes a completed download: file, subtitle sidecars, library entry,
    /// and record. The record goes only after the video is really gone.
    @discardableResult
    func deleteCompleted(recordID: UUID, provider: String, destinationURL: URL) -> DeletionResult {
        let result = performDeletion(recordID: recordID, destinationURL: destinationURL)
        if let message = result.message { AppState.shared.presentError(message) }
        return result
    }

    private func performDeletion(recordID: UUID, destinationURL: URL) -> DeletionResult {
        if let item = queue.first(where: { $0.id == recordID }), item.state.isActive {
            return .busy // never delete a file an active transfer is producing
        }
        switch Self.availability(of: destinationURL) {
        case .volumeUnavailable: return .volumeUnavailable
        case .missing: return .fileMissing
        case .present: break
        }
        // 1. Durable intent first; without it nothing is touched.
        do { try LibraryStore.shared.setDownloadDeletionIntent(id: recordID, at: Date()) }
        catch { return .failed(error.localizedDescription) }
        // 2. The video. On failure the download is still intact: withdraw the intent.
        do { try FileManager.default.removeItem(at: destinationURL) }
        catch {
            try? LibraryStore.shared.setDownloadDeletionIntent(id: recordID, at: nil)
            return .failed(error.localizedDescription)
        }
        // 3. Sidecars, reported individually.
        var sidecarFailures: [String] = []
        for sidecar in Self.sidecarSubtitleFiles(for: destinationURL) {
            do { try FileManager.default.removeItem(at: sidecar) }
            catch { sidecarFailures.append(sidecar.lastPathComponent) }
        }
        // 4. Records. If this fails the saved intent finishes the job at the
        // next launch; the file is already gone, so the record is not kept as
        // a playable download.
        do { try removeRecords(recordID) }
        catch { return .failed("The video was deleted, but its entry could not be removed yet (\(error.localizedDescription)). It will be removed the next time CloudStream starts.") }
        return .deleted(sidecarFailures: sidecarFailures)
    }

    private func removeRecords(_ recordID: UUID) throws {
        let origin = try LibraryStore.shared.downloadRecord(id: recordID)?.originProfileID
        try LibraryStore.shared.removeDownloadedEntry(downloadID: recordID)
        if let origin, let store = profileStoreName(origin) {
            try LibraryStore.shared.removeDownloadedEntry(downloadID: recordID, inProfileStore: store)
        }
        try LibraryStore.shared.deleteDownloadRecord(id: recordID)
        DownloadKeys.standard.remove(recordID)
        // Its subtitles may still be arriving.
        runs[recordID]?.task.cancel()
        queue.removeAll { $0.id == recordID }
        activityTrigger += 1
        refreshFiles()
    }

    /// Explicit "remove from the list" for a download whose file is already
    /// gone. Refuses while the file exists or its volume is merely unplugged.
    @discardableResult
    func forgetMissingDownload(recordID: UUID, provider: String, destinationURL: URL) -> DeletionResult {
        guard Self.availability(of: destinationURL) == .missing else {
            let result: DeletionResult = Self.availability(of: destinationURL) == .volumeUnavailable ? .volumeUnavailable
                : .failed("The file still exists. Delete it instead.")
            if let message = result.message { AppState.shared.presentError(message) }
            return result
        }
        do { try removeRecords(recordID) }
        catch {
            AppState.shared.presentError("Couldn’t remove the download from the list: \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
        return .deleted(sidecarFailures: [])
    }

    /// Finishes or withdraws deletions interrupted after their intent was saved.
    private func reconcileDeletionIntents(_ records: [DownloadRecord]) {
        for record in records where record.deletionRequestedAt != nil {
            let (id, url) = (record.id, record.destinationURL)
            switch Self.availability(of: url) {
            case .missing:
                // The video was removed; only the records were left behind.
                for sidecar in Self.sidecarSubtitleFiles(for: url) { try? FileManager.default.removeItem(at: sidecar) }
                try? removeRecords(id)
                DaemonLog.client("download.deletion_reconciled", fields: ["item": id.uuidString, "outcome": "removed"])
            case .present:
                // Interrupted before the file was touched: the download stays.
                try? LibraryStore.shared.setDownloadDeletionIntent(id: id, at: nil)
                DaemonLog.client("download.deletion_reconciled", fields: ["item": id.uuidString, "outcome": "kept"])
            case .volumeUnavailable:
                continue // decide when the volume is back
            }
        }
    }

    func deleteCompleted(_ item: QueueItem) {
        deleteCompleted(recordID: item.id, provider: item.provider, destinationURL: item.destinationURL)
    }

    func clearFinished() {
        let unrecorded = Set(queue.filter { isUnrecordedVideo($0) }.map(\.id))
        let finished = queue.filter { $0.state.isFinished && !unrecorded.contains($0.id) }
        let nonCompleted = finished.filter { $0.state != .completed }
        guard LibraryStore.shared.perform({ try LibraryStore.shared.deleteDownloadRecords(ids: nonCompleted.map(\.id)) }) else { return }
        for item in nonCompleted where teardowns[item.id] == nil {
            discardPartialFiles(for: item)
        }
        queue.removeAll { $0.state.isFinished && !unrecorded.contains($0.id) }
        activityTrigger += 1
        drainQueue()
    }

    /// App quit: stop every transfer *without* changing persisted states, so
    /// the next launch restores them (direct files resume from `.part`).
    func prepareForTermination() {
        isTerminating = true
        for run in runs.values {
            run.job?.stop()
            run.task.cancel()
        }
        watchdogTask?.cancel()
        holdTask?.cancel()
        endPowerAssertion()
    }

    private func stopRun(for item: QueueItem, discardPartial: Bool) {
        guard let run = runs.removeValue(forKey: item.id) else {
            if discardPartial, teardowns[item.id] == nil { discardPartialFiles(for: item) }
            return
        }
        run.job?.stop()
        run.task.cancel()
        let itemID = item.id
        // The next attempt of this item waits until the old job has fully
        // exited, and only then are its partial files removed.
        teardowns[itemID] = Task { @MainActor [weak self] in
            await run.task.value
            guard let self else { return }
            self.teardowns[itemID] = nil
            // Skip if the user already retried: the new attempt owns the path.
            let stillListed = self.queue.contains { $0.id == itemID }
            if discardPartial, item.state == .cancelled || !stillListed {
                self.discardPartialFiles(for: item)
            }
            self.drainQueue()
        }
    }

    private func discardPartialFiles(for item: QueueItem) {
        DownloadKeys.standard.remove(item.id)
        try? FileManager.default.removeItem(at: item.partURL)
        try? FileManager.default.removeItem(at: DirectFileJob.metadataURL(forPart: item.partURL))
    }

    // MARK: - Persistence

    /// What the next launch should do with the item: only a pause the user
    /// chose stays a pause. One held by a lost connection or a full disk, or
    /// waiting for a slot to continue, goes on by itself.
    static func persistedStatus(for item: QueueItem, heldByNetwork: Bool) -> ItemState {
        if item.state == .failed, case .finalizeFailed = item.failureReason { return .finalizing }
        if item.state == .paused, heldByNetwork || item.isHeld || item.resumeRequested { return .queued }
        return item.state
    }

    @discardableResult
    private func upsertRecord(for item: QueueItem) -> Bool {
        do {
            try LibraryStore.shared.upsertDownloadRecord(
                id: item.id,
                title: item.title,
                episodeLabel: item.episodeLabel,
                provider: item.provider,
                episodeData: item.episodeData,
                destinationPath: item.destinationURL.path,
                // Deliberate mismatch: a failed rename shows as failed, but is
                // stored as `finalizing` so the next launch (or Retry) goes
                // through reconcileFinalizing and retries it; the finished
                // part is never downloaded again. Older builds also reconcile
                // `finalizing`, so no new persisted status exists.
                statusRaw: Self.persistedStatus(for: item, heldByNetwork: networkPausedIDs.contains(item.id)).rawValue,
                bytesWritten: item.bytesWritten,
                durationSeconds: item.durationSeconds,
                failureReason: item.failureReason?.label,
                completedAt: item.state == .completed ? Date() : nil,
                createdAt: item.createdAt,
                providerID: item.providerID,
                preferredSource: item.preferredSource?.storage,
                originProfileID: item.originProfileID,
            )
            return true
        } catch {
            item.state = .failed
            item.failureReason = .unknown("Couldn’t save download state: \(error.localizedDescription)")
            activityTrigger += 1
            AppState.shared.presentError(item.failureReason?.label ?? "Couldn’t save download state.")
            stopRun(for: item, discardPartial: false)
            return false
        }
    }

    /// Restores the queue after a restart, oldest first. Unfinished items
    /// re-queue (JIT resolution makes them safe to retry; direct files resume
    /// from their `.part`), paused items stay paused, and failed/cancelled
    /// items come back visible so they can be retried or cleared instead of
    /// lingering invisibly in the store.
    private func restorePersistedQueue() throws {
        let savedRecords = try LibraryStore.shared.downloadRecords()
        reconcileDeletionIntents(savedRecords)
        let records = savedRecords.filter { $0.status != .completed }
            .sorted { $0.createdAt < $1.createdAt }
        let knownIDs = Set(queue.map(\.id))
        for record in records where !knownIDs.contains(record.id) {
            let item = QueueItem(
                id: record.id,
                title: record.title,
                episodeLabel: record.episodeLabel,
                provider: record.provider,
                episodeData: record.episodeData,
                destinationURL: record.destinationURL,
                durationSeconds: record.durationSeconds,
                createdAt: record.createdAt,
                providerID: record.providerID,
                preferredSource: DownloadPolicy.SourceChoice(storage: record.preferredSource),
                originProfileID: record.originProfileID,
            )
            item.bytesWritten = record.bytesWritten
            switch record.status {
            case .finalizing:
                reconcileFinalizing(item)
            case .paused:
                item.state = .paused
                item.statusDetail = "Paused"
            case .failed:
                item.state = .failed
                item.failureReason = .unknown(record.failureReason ?? "Download failed")
            case .cancelled:
                item.state = .cancelled
            default:
                item.state = .queued
            }
            queue.append(item)
        }
        if queue.contains(where: { $0.state == .queued }) {
            drainQueue()
        }
    }

    // MARK: - Queue processing (bounded concurrency)

    /// Starts as many queued items as the global and per-provider budgets
    /// allow. An item never starts while a previous run of it is still
    /// alive or tearing down.
    func drainQueue() {
        guard !isTerminating, !isNetworkSuspended, !isInternetHeld else { return }
        let preferences = UserPreferences.shared
        let maxConcurrent = max(1, preferences.maxConcurrentDownloads)
        let maxPerProvider = max(1, preferences.maxDownloadsPerProvider)

        var busyByProvider: [String: Int] = [:]
        var busyTotal = 0
        for item in queue where runs[item.id] != nil && (item.state == .resolving || item.state == .downloading) {
            busyTotal += 1
            busyByProvider[item.provider, default: 0] += 1
        }

        // Frozen transfers asking to continue take free slots first; they
        // were admitted before anything still waiting in the queue.
        for item in queue where item.state == .paused && item.resumeRequested {
            guard busyTotal < maxConcurrent else { break }
            guard busyByProvider[item.provider, default: 0] < maxPerProvider else { continue }
            item.resumeRequested = false
            if let run = runs[item.id], case .ffmpeg(let ffmpeg)? = run.job, ffmpeg.resume() {
                item.state = .downloading
                item.statusDetail = nil
                item.lastSampleAt = nil
                item.lastSampleBytes = 0
                item.lastProgressAt = Date()
                busyTotal += 1
                busyByProvider[item.provider, default: 0] += 1
            } else {
                // The process is gone: start over through the ordinary queue.
                stopRun(for: item, discardPartial: false)
                item.state = .queued
                item.statusDetail = nil
            }
            activityTrigger += 1
            upsertRecord(for: item)
        }

        // With the engine down every item would fail in turn; they wait for
        // it instead (AppState drains the queue once it is usable again).
        let engineIsDown = engineFailure() != nil
        for item in queue where item.state == .queued && !item.isHeld {
            if engineIsDown { item.statusDetail = Self.engineDownDetail }
            else if item.statusDetail == Self.engineDownDetail { item.statusDetail = nil }
        }
        for item in queue where item.state == .queued && !item.isHeld && !engineIsDown {
            guard busyTotal < maxConcurrent else { break }
            guard runs[item.id] == nil, teardowns[item.id] == nil else { continue }
            guard busyByProvider[item.provider, default: 0] < maxPerProvider else { continue }

            busyTotal += 1
            busyByProvider[item.provider, default: 0] += 1
            item.state = .resolving
            item.statusDetail = nil
            activityTrigger += 1
            guard upsertRecord(for: item) else { continue }

            let token = UUID()
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runItem(item, token: token)
            }
            runs[item.id] = ActiveRun(token: token, task: task, job: nil)
        }
        updatePowerAssertion()
        ensureWatchdog()
    }

    private func isCurrent(_ item: QueueItem, _ token: UUID) -> Bool {
        !isTerminating && !Task.isCancelled && runs[item.id]?.token == token
    }

    /// One item's lifecycle: resolve → pick mirror → attempt → classify →
    /// retry/failover/finish, re-resolving stale links before each attempt.
    private func runItem(_ item: QueueItem, token: UUID) async {
        defer {
            if runs[item.id]?.token == token {
                runs[item.id] = nil
            }
            updatePowerAssertion()
            drainQueue()
        }

        while isCurrent(item, token), item.state == .resolving || item.state == .downloading {
            // 1. A place for the file, before a site is asked for anything.
            let problem = await destinationProblem(for: item)
            guard isCurrent(item, token) else { return }
            if let problem {
                if problem.isHold { holdBack(item, problem) } else { fail(item, problem) }
                return
            }

            // 2. Fresh links (JIT) — first attempt, retries, and failovers.
            let stale = item.linksResolvedAt.map { Date().timeIntervalSince($0) > Self.linkFreshness } ?? true
            if item.orderedLinks.isEmpty || stale || item.forceResolve {
                item.state = .resolving
                let resolution = await resolveLinks(for: item, token: token)
                // Paused or cancelled meanwhile: its state is not touched again.
                guard isCurrent(item, token) else { return }
                switch resolution {
                case .ready: break
                case .stopped: return
                case .engineUnavailable:
                    requeue(item, detail: Self.engineDownDetail)
                    return
                case .failed(.linkResolution(_)) where isNetworkSuspended, .failed(.noLinks) where isNetworkSuspended:
                    // Being offline says nothing about this title's links.
                    requeue(item, detail: "Waiting for network")
                    return
                case .failed(let reason):
                    await failUnlessOffline(item, reason, token: token)
                    return
                }
            }
            // The network went away while links were resolving: do not start
            // IO. The item waits in the queue until the path returns.
            if isNetworkSuspended {
                requeue(item, detail: "Waiting for network")
                return
            }

            // 3. Choose the mirror: the current one when retrying it,
            //    otherwise the first not yet given up on.
            var selected = selectMirror(for: item)
            if selected == nil, let key = item.nearCompleteMirrorKey {
                // No source has the whole video: go back to the one that
                // lacked only a few pieces, and keep it this time.
                item.nearCompleteMirrorKey = nil
                item.triedMirrorKeys.remove(key)
                item.activeLinkIndex = item.triedMirrorKeys.count
                item.currentMirrorKey = key
                item.retriedCurrentMirror = true
                selected = selectMirror(for: item)
            }
            guard let (link, mirrorKey) = selected else {
                await failUnlessOffline(item, item.lastFailure ?? .unknown("None of the sources could be downloaded."), token: token)
                return
            }
            if mirrorKey != item.currentMirrorKey {
                item.retriedCurrentMirror = false
                item.useMatroska = false
            }
            item.currentMirrorKey = mirrorKey
            if let choice = item.preferredSource, choice.matchRank(link) == nil {
                item.fallbackSourceName = link.name.isEmpty ? link.source : link.name
            } else {
                item.fallbackSourceName = nil
            }

            // 4. Attempt.
            item.resetTransferMetrics()
            item.state = .downloading
            item.statusDetail = nil
            item.startedAt = Date()
            item.lastProgressAt = Date()
            activityTrigger += 1
            guard upsertRecord(for: item) else { return }

            let startingBytes = Self.resumableBytes(at: item.partURL)
            let result = await attempt(item, link: link, mirrorKey: mirrorKey, token: token)
            guard isCurrent(item, token), item.state == .downloading else { return }

            let reason: FailureReason
            switch result {
            case .stopped:
                return
            case .completed(let partURL):
                await finalize(item, partURL: partURL, token: token)
                return
            case .incomplete(let partURL, let missing):
                let isNearlyWhole = missing <= DownloadPolicy.acceptedMissingParts
                let hasOtherMirror = item.orderedMirrorKeys.contains { $0 != mirrorKey && !item.triedMirrorKeys.contains($0) }
                if isNearlyWhole, item.retriedCurrentMirror, !hasOtherMirror {
                    // Every source was tried: a few short holes are better than no video.
                    DaemonLog.client("download.completed_with_gaps", fields: ["item": item.id.uuidString, "missing": "\(missing)"])
                    item.missingParts = missing
                    await finalize(item, partURL: partURL, token: token)
                    return
                }
                if isNearlyWhole { item.nearCompleteMirrorKey = mirrorKey }
                reason = .truncated
            case .failed(let failure):
                reason = failure
            }

            item.lastFailure = reason
            DaemonLog.client("download.attempt_failed", fields: [
                "item": item.id.uuidString,
                "mirror": "\(item.activeLinkIndex + 1)",
                "reason": reason.code,
            ])
            // A drive that is full or was pulled out shows in many ways.
            let local: FailureReason? = await reason.isHold ? reason : destinationProblem(for: item)
            guard isCurrent(item, token), item.state == .downloading else { return }
            if let local, local.isHold {
                holdBack(item, local)
                return
            }
            let gained = Self.resumableBytes(at: item.partURL) - startingBytes
            switch reason.disposition {
            case .terminal:
                fail(item, reason)
                return
            case .retrySameMirror where reason == .incompatibleContainer && !item.useMatroska:
                // Stream codecs MP4 can't hold (DTS, TrueHD, PGS…): same
                // mirror, Matroska output. Doesn't consume the retry.
                item.useMatroska = true
                item.statusDetail = "Retrying as MKV…"
            case .retrySameMirror where gained >= Self.meaningfulGain && item.progressResumes < Self.maximumProgressResumes:
                // A dropped connection in the middle of a long transfer: the
                // mirror works, so continue from here. Doesn't consume the retry.
                item.progressResumes += 1
                item.retriedCurrentMirror = false
                item.forceResolve = true
                item.statusDetail = "Retrying…"
            case .retrySameMirror where !item.retriedCurrentMirror:
                item.retriedCurrentMirror = true
                item.forceResolve = true
                item.statusDetail = "Retrying…"
            case .retrySameMirror, .nextMirror:
                item.triedMirrorKeys.insert(mirrorKey)
                item.activeLinkIndex += 1
                item.retriedCurrentMirror = false
                item.progressResumes = 0
                item.useMatroska = false
                item.neededBytes = nil
                item.forceResolve = true
                item.statusDetail = "Trying another source…"
            }
            item.state = .resolving
            guard upsertRecord(for: item) else { return }
        }
    }

    /// Back to the queue with nothing lost: what stopped the item was not its own doing.
    private func requeue(_ item: QueueItem, detail: String) {
        item.state = .queued
        item.statusDetail = detail
        activityTrigger += 1
        upsertRecord(for: item)
    }

    /// The item is over, unless the internet is: then it waits for that.
    private func failUnlessOffline(_ item: QueueItem, _ reason: FailureReason, token: UUID) async {
        var isOffline = false
        switch reason {
        case .linkResolution, .noLinks, .network, .stalled: isOffline = await !internetWorks()
        default: break
        }
        guard isCurrent(item, token) else { return }
        if isOffline { holdForInternet(item) } else { fail(item, reason) }
    }

    /// Bytes a next attempt can continue from. Only a direct file has any, and
    /// only when its host can say that it is still the same file.
    nonisolated private static func resumableBytes(at part: URL) -> Int64 {
        guard DirectFileJob.loadMetadata(at: DirectFileJob.metadataURL(forPart: part))?.canResume == true else { return 0 }
        return fileSize(part)
    }

    nonisolated private static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }

    // MARK: - Link resolution

    /// The sources a download of this episode can use, in automatic order
    /// (for the "Download from…" picker). Throws `DownloadPolicy.EncryptedOnly`
    /// when they can only be streamed.
    func availableSources(provider: String, providerID: String?, episodeData: String) async throws -> [StreamLinkDto] {
        let response = try await linkResolver(providerID ?? provider, episodeData, false)
        if DownloadPolicy.isEncryptedOnly(response.links) { throw DownloadPolicy.EncryptedOnly() }
        return DownloadPolicy.orderedCandidates(
            response.links,
            preferredQuality: UserPreferences.shared.preferredQuality,
            sources: UserPreferences.shared.sourcePreferences,
        )
    }

    enum ResolutionError: Equatable {
        case transient(String)
        /// The engine's own sentence saying why (turned off, failed to start, ambiguous…), when it gave one.
        case providerMissing(String?)
        case fatal(String)
        case cancelled
    }

    private func resolveLinks(for item: QueueItem, token: UUID) async -> ResolutionOutcome {
        // Never fail a download because the engine is still booting (restored
        // queue at launch) or restarting: wait for it instead.
        if !isEngineReady() {
            item.statusDetail = "Waiting for streaming engine…"
            if let outcome = await awaitEngine(for: item, token: token) { return outcome }
        }
        item.statusDetail = "Resolving links…"

        // The first resolution may use what the engine remembers; every later
        // one is needed because those links failed or are old.
        let refresh = item.forceResolve || item.linksResolvedAt != nil
        var lastError = ""
        let backoff: [UInt64] = [2, 4, 8, 16]
        for attempt in 0...backoff.count {
            guard isCurrent(item, token) else { return .stopped }
            if isNetworkSuspended, attempt > 0 { return .failed(.linkResolution(lastError)) }
            do {
                let response = try await linkResolver(item.providerID ?? item.provider, item.episodeData, refresh)
                guard isCurrent(item, token) else { return .stopped }
                let ordered = DownloadPolicy.orderedCandidates(
                    response.links,
                    preferredQuality: UserPreferences.shared.preferredQuality,
                    sources: UserPreferences.shared.sourcePreferences,
                    choice: item.preferredSource,
                )
                if ordered.isEmpty {
                    // Keep previously resolved mirrors if a re-resolve comes
                    // back empty (transient scrape failure).
                    if item.orderedLinks.isEmpty {
                        return .failed(DownloadPolicy.isEncryptedOnly(response.links) ? .encryptedOnly : .noLinks)
                    }
                } else {
                    item.orderedLinks = ordered
                    item.orderedMirrorKeys = DownloadPolicy.mirrorKeys(for: ordered)
                    item.subtitles = response.subtitles
                    item.linksResolvedAt = Date()
                }
                item.forceResolve = false
                item.statusDetail = nil
                return .ready
            } catch {
                switch Self.classifyResolutionError(error) {
                case .cancelled:
                    return .stopped
                case .providerMissing(let reason):
                    return .failed(.providerUnavailable(provider: item.provider, reason: reason))
                case .fatal(let detail):
                    if !item.orderedLinks.isEmpty { item.forceResolve = false; return .ready }
                    return .failed(.linkResolution(detail))
                case .transient(let detail):
                    lastError = detail
                    guard attempt < backoff.count else { break }
                    item.statusDetail = "Engine busy — retrying…"
                    do {
                        try await Task.sleep(for: .seconds(backoff[attempt]))
                    } catch {
                        return .stopped
                    }
                    // A restart mid-backoff: wait for readiness again.
                    if let outcome = await awaitEngine(for: item, token: token) { return outcome }
                }
            }
        }
        // Out of retries: fall back to the last known mirrors if we have any.
        if !item.orderedLinks.isEmpty {
            item.forceResolve = false
            return .ready
        }
        return .failed(.linkResolution(lastError))
    }

    private func awaitEngine(for item: QueueItem, token: UUID) async -> ResolutionOutcome? {
        do {
            if !isEngineReady(), let engineWait { try await engineWait() }
            while !isEngineReady() {
                if engineFailure() != nil { return .engineUnavailable }
                try await Task.sleep(for: .milliseconds(500))
                guard isCurrent(item, token) else { return .stopped }
            }
            return isCurrent(item, token) ? nil : .stopped
        } catch is CancellationError { return .stopped }
        catch is EngineConnection.Unavailable { return .engineUnavailable }
        catch { return .failed(.linkResolution(error.localizedDescription)) }
    }

    static func classifyResolutionError(_ error: Error) -> ResolutionError {
        if error is CancellationError { return .cancelled }
        if let urlError = error as? URLError {
            return urlError.code == .cancelled ? .cancelled : .transient(urlError.localizedDescription)
        }
        if let daemonError = error as? DaemonClient.DaemonError {
            switch daemonError {
            case .notReady:
                return .transient("engine not ready")
            case .operationFailure(let failure):
                // The engine's own retryable flag decides (capacity, timeout,
                // worker exit, network); the message is presentation only.
                return failure.retryable ? .transient(failure.publicMessage) : .fatal(failure.publicMessage)
            case .http(let status, let detail):
                if status == 422 || status == 400 { return .providerMissing(detail) }
                if status == 408 || status == 429 || status >= 500 {
                    return .transient("HTTP \(status)")
                }
                return .fatal(detail ?? "HTTP \(status)")
            default:
                return .fatal(daemonError.localizedDescription)
            }
        }
        return .fatal(error.localizedDescription)
    }

    private func selectMirror(for item: QueueItem) -> (StreamLinkDto, String)? {
        let pairs = Array(zip(item.orderedLinks, item.orderedMirrorKeys))
        if item.retriedCurrentMirror || item.useMatroska,
           let current = item.currentMirrorKey,
           !item.triedMirrorKeys.contains(current),
           let match = pairs.first(where: { $0.1 == current }) {
            return match
        }
        guard let first = pairs.first(where: { !item.triedMirrorKeys.contains($0.1) }) else { return nil }
        // Equal sources change places between resolutions. A partial file can
        // only be continued from its own source, so that one goes first
        // unless a better one is there now.
        if FileManager.default.fileExists(atPath: item.partURL.path),
           let held = DirectFileJob.loadMetadata(at: DirectFileJob.metadataURL(forPart: item.partURL))?.mirrorKey,
           !item.triedMirrorKeys.contains(held),
           let match = pairs.first(where: { $0.1 == held }),
           match.0.quality >= first.0.quality,
           item.preferredSource?.matchRank(first.0) == nil || item.preferredSource?.matchRank(match.0) != nil {
            return match
        }
        return first
    }

    // MARK: - Destination

    private func destinationProblem(for item: QueueItem) async -> FailureReason? {
        let (directory, part, total, drives) = (item.directory, item.partURL, item.neededBytes, self.drives)
        return await Task.detached(priority: .userInitiated) {
            Self.destinationProblem(directory, part: part, total: total, drives: drives)
        }.value
    }

    nonisolated private static func destinationProblem(_ directory: URL, part: URL, total: Int64?, drives: DownloadPolicy.Drives) -> FailureReason? {
        // Its part is either continued or replaced, so that room is there.
        DownloadPolicy.destinationProblem(directory, needs: total.map { $0 - fileSize(part) } ?? 0, drives: drives)
    }

    // MARK: - Attempt

    private func attempt(_ item: QueueItem, link: StreamLinkDto, mirrorKey: String, token: UUID) async -> AttemptResult {
        let verifierID = await startVerifierIfNeeded(for: link)
        defer {
            if let verifierID {
                let stop = verifierStopper
                Task { await stop(verifierID) }
            }
        }
        // Paused or cancelled meanwhile: nothing starts and no file is touched.
        guard isCurrent(item, token), item.state == .downloading else { return .stopped }
        // Of an earlier attempt, from another source.
        DownloadKeys.standard.remove(item.id)

        if DownloadPolicy.isDirectFile(link) {
            let direct = await attemptDirect(item, link: link, mirrorKey: mirrorKey, token: token)
            switch direct {
            case .notDirect(let manifest):
                // The "direct" link served a playlist or manifest: remux it instead.
                guard isCurrent(item, token), item.state == .downloading else { return .stopped }
                return await attemptStream(item, link: link, token: token, manifest: manifest)
            case .result(let result):
                return result
            }
        }
        return await attemptStream(item, link: link, token: token)
    }

    /// The qualities an HLS address offers. Tests replace it.
    var readQualities: @Sendable (StreamLinkDto) async -> HLSLadder? = { link in
        guard let resource = try? PlaybackResource.remote(link.url),
              let scout = HLSScout.make(for: resource, headers: link.headers,
                                        userAgent: link.headers.first { $0.key.lowercased() == "user-agent" }?.value ?? DownloadService.defaultUserAgent,
                                        isCertain: true) else { return nil }
        return await scout.ladder()
    }

    /// An HLS stream may hold several qualities: "Download quality" chooses
    /// among them too. One that needs the relay, a key or its list's cookies
    /// is left to ffmpeg, which takes the largest.
    private func attemptStream(_ item: QueueItem, link: StreamLinkDto, token: UUID,
                               manifest: DirectFileJob.Manifest? = nil) async -> AttemptResult {
        var one = link
        if manifest == .hls || DownloadPolicy.isHLS(url: link.url, type: link.type), link.drm == nil, !DownloadPolicy.needsRelay(link),
           let ladder = await readQualities(link), ladder.cookies == nil {
            one = DownloadPolicy.oneQuality(of: link, in: ladder, preferred: UserPreferences.shared.preferredQuality)
        }
        guard isCurrent(item, token), item.state == .downloading else { return .stopped }
        return await attemptFFmpeg(item, link: one, token: token, manifest: manifest, soundIsHLS: one.audioTracks.count > link.audioTracks.count)
    }

    private enum DirectAttempt {
        case result(AttemptResult)
        case notDirect(DirectFileJob.Manifest)
    }

    private func attemptDirect(_ item: QueueItem, link: StreamLinkDto, mirrorKey: String, token: UUID) async -> DirectAttempt {
        guard let url = URL(string: link.url) else { return .result(.failed(.protocolUnsupported)) }
        let headers: [(name: String, value: String)]
        do {
            try MediaResourcePolicy.validate(link)
            headers = try DownloadPolicy.sanitizedHeaders(link.headers)
        } catch { return .result(.failed(.invalidMedia)) }
        let itemID = item.id
        let job = DirectFileJob(
            url: url,
            headers: headers,
            partURL: item.partURL,
            mirrorKey: mirrorKey,
        ) { written, total in
            Task { @MainActor in
                DownloadService.shared.applyDirectProgress(written: written, total: total, itemID: itemID, token: token)
            }
        }
        job.freeBytes = drives.freeBytes
        runs[item.id]?.job = .direct(job)
        let outcome = await job.run()
        if runs[item.id]?.token == token { runs[item.id]?.job = nil }

        switch outcome {
        case .completed(let bytes, let mimeType):
            let ext = DownloadPolicy.directFileExtension(url: url, mimeType: mimeType)
            item.destinationURL = item.baseURL.appendingPathExtension(ext)
            item.bytesWritten = bytes
            return .result(.completed(item.partURL))
        case .failed(let reason):
            item.neededBytes = job.expectedBytes
            if item.stallDetected { return .result(.failed(.stalled)) }
            return .result(.failed(reason))
        case .notDirect(let manifest):
            return .notDirect(manifest)
        case .cancelled:
            // Pause, cancel, or quit — or the watchdog stopping a stall.
            if item.stallDetected, isCurrent(item, token), item.state == .downloading {
                return .result(.failed(.stalled))
            }
            if isCurrent(item, token), item.state == .downloading {
                return .result(.failed(.network("transfer interrupted")))
            }
            return .result(.stopped)
        }
    }

    /// [manifest]: what a link that looked like a file really served; its
    /// address does not say so. [soundIsHLS]: nor do those of separate sound.
    private func attemptFFmpeg(_ item: QueueItem, link: StreamLinkDto, token: UUID,
                               manifest: DirectFileJob.Manifest? = nil, soundIsHLS: Bool = false) async -> AttemptResult {
        guard let ffmpegPath = Self.ffmpegBinaryPath() else {
            return .failed(.unknown("bundled ffmpeg missing"))
        }
        let partURL = item.partURL
        // Only MP4 can be written encrypted.
        let format = item.useMatroska && link.drm == nil ? "matroska" : "mp4"
        try? FileManager.default.removeItem(at: partURL)
        try? FileManager.default.removeItem(at: DirectFileJob.metadataURL(forPart: partURL))

        // Input kinds come from the original addresses: a relay URL has no extension.
        let videoIsHLS = manifest == .hls || DownloadPolicy.isHLS(url: link.url, type: link.type)
        let hlsInputs = [videoIsHLS]
            + link.audioTracks.map { soundIsHLS || DownloadPolicy.isHLS(url: $0.url, type: nil) }
        let videoInput: KeyedDownload.Input = switch manifest {
        case .hls?: .hls
        case .dash?: .dash
        case nil: KeyedDownload.Input(url: link.url, type: link.type)
        }
        let keyed = link.drm.map { key in
            KeyedDownload(id: item.id, key: key,
                          inputs: [videoInput] + link.audioTracks.map { KeyedDownload.Input(url: $0.url, type: nil) })
        }
        // Set only while this run's own files are there: until then a paused
        // item can already have a newer run, whose files these would be.
        var ownsKeyFiles = false, keepsKey = false
        defer { if ownsKeyFiles { keyed?.finish(keepsKey: keepsKey) } }
        var activeLink = link
        var relaySessionID: String? = nil
        // Only headers every browser sends travel in ffmpeg's argv, where any
        // same-user process could read them. A link with any other is read
        // through the engine relay, playlist or manifest included, which adds
        // each resource's headers itself.
        if DownloadPolicy.needsRelay(link) {
            let resources = MediaResourcePolicy.relayResources(
                video: link.url, headers: DownloadPolicy.withoutTransferHeaders(link.headers),
                orderedAudio: link.audioTracks.map {
                    AudioTrackDto(url: $0.url, label: $0.label, language: $0.language, headers: DownloadPolicy.withoutTransferHeaders($0.headers))
                })
            let revoke = relayRevoker
            guard let session = await registerRelayShielded(resources) else {
                return .failed(.relayUnavailable) // Fail closed: never fall back to argv headers.
            }
            guard session.urls.count == resources.count, let primary = session.urls.first else {
                await revoke(session.sessionID)
                return .failed(.relayUnavailable)
            }
            // A pause or cancel during registration revokes the session instead of leaking it.
            guard isCurrent(item, token), item.state == .downloading else {
                // A request made by a cancelled task is never sent.
                Task { await revoke(session.sessionID) }
                return .stopped
            }
            relaySessionID = session.sessionID
            let relayedAudio = link.audioTracks.enumerated().map { index, track in
                AudioTrackDto(url: session.urls[index + 1], label: track.label, language: track.language, headers: [:])
            }
            activeLink = StreamLinkDto(url: primary, name: link.name, source: link.source, quality: link.quality,
                                       type: link.type, headers: [:], isPlaylist: link.isPlaylist,
                                       playlist: link.playlist, audioTracks: relayedAudio, drm: link.drm)
        }
        defer {
            if let relaySessionID {
                let revoke = relayRevoker
                Task { await revoke(relaySessionID) }
            }
        }

        ownsKeyFiles = keyed != nil
        do { try keyed?.prepare() } catch {
            return .failed(error is MediaResourcePolicy.Rejection ? .wrongKey : .keyNotStored)
        }
        let itemID = item.id
        let arguments: [String]
        do {
            arguments = try Self.ffmpegArguments(link: activeLink, outputPath: partURL.path, format: format,
                                                 hlsInputs: hlsInputs, forceHLS: manifest == .hls, keyed: keyed)
        }
        catch { return .failed(.invalidMedia) }
        let job = FFmpegJob(
            executableURL: URL(fileURLWithPath: ffmpegPath),
            arguments: arguments,
            stopsOnUnknownDuration: videoIsHLS,
            maximumGaps: DownloadPolicy.acceptedMissingParts,
            onProgress: { block in
                Task { @MainActor in
                    DownloadService.shared.applyProgressBlock(block, itemID: itemID, token: token)
                }
            },
            onInputDuration: { duration in
                Task { @MainActor in
                    DownloadService.shared.applyInputDuration(duration, itemID: itemID, token: token)
                }
            },
        )
        runs[item.id]?.job = .ffmpeg(job)
        let outcome = await job.run { process in
            Task { @MainActor in DaemonSupervisor.shared.track(child: process) }
        }
        if runs[item.id]?.token == token { runs[item.id]?.job = nil }
        untrackFinishedChildren()

        if let launchError = outcome.launchError {
            return .failed(.unknown("ffmpeg failed to start: \(launchError)"))
        }
        if outcome.isLiveInput { return .failed(.liveStream) }
        if outcome.gaveUpOnGaps { return .failed(.truncated) }
        if outcome.wasTerminated {
            if item.stallDetected, isCurrent(item, token), item.state == .downloading {
                return .failed(.stalled)
            }
            return .stopped
        }
        if outcome.exitStatus != 0 {
            if let served = keyed?.nextGuess(stderrTail: outcome.stderrTail) {
                guard isCurrent(item, token), item.state == .downloading else { return .stopped }
                keyed?.finish(keepsKey: false)
                ownsKeyFiles = false
                return await attemptFFmpeg(item, link: link, token: token, manifest: served)
            }
            let reason = DownloadPolicy.classifyFFmpegFailure(exitStatus: outcome.exitStatus, stderrTail: outcome.stderrTail)
            return .failed(keyed != nil && reason == .incompatibleContainer ? .encryptedFormat : reason)
        }

        // ffmpeg exits 0 on a playlist that died mid-way; verify.
        let size = Self.fileSize(partURL)
        guard size >= 64 * 1024 else { return .failed(.invalidMedia) }
        if DownloadPolicy.isTruncated(written: outcome.lastOutTimeSeconds, expected: outcome.inputDurationSeconds) {
            return .failed(.truncated)
        }
        var missing = outcome.missingSegments
        if hlsInputs.contains(true) {
            // Reads the file, so off the main thread; the item may be cancelled meanwhile.
            if runs[item.id]?.token == token { runs[item.id]?.isCheckingFile = true }
            let check = missingPieces
            let inFile = await Task.detached(priority: .utility) { await check(partURL) }.value
            if runs[item.id]?.token == token { runs[item.id]?.isCheckingFile = false }
            guard isCurrent(item, token), item.state == .downloading else { return .stopped }
            missing = max(missing, inFile)
        }
        if let keyed {
            if runs[item.id]?.token == token { runs[item.id]?.isCheckingFile = true }
            let failure = await Self.checkEncrypted(partURL, keyed: keyed, ffmpegPath: ffmpegPath, tracks: outcome.mappedStreams,
                                                    duration: outcome.inputDurationSeconds ?? outcome.lastOutTimeSeconds)
            if runs[item.id]?.token == token { runs[item.id]?.isCheckingFile = false }
            untrackFinishedChildren()
            guard isCurrent(item, token), item.state == .downloading else { return .stopped }
            if let failure { return .failed(failure) }
            keepsKey = true
        }
        item.destinationURL = item.baseURL.appendingPathExtension(format == "matroska" ? "mkv" : "mp4")
        item.bytesWritten = size
        return missing > 0 ? .incomplete(partURL, missing: missing) : .completed(partURL)
    }

    /// What is wrong with a finished encrypted file: a track that isn't
    /// encrypted, one of the [tracks] that ffmpeg set out to copy missing (its
    /// key is another one), or no place where picture and sound open with the
    /// key. nil when it is good.
    nonisolated static func checkEncrypted(_ file: URL, keyed: KeyedDownload, ffmpegPath: String, tracks: Int, duration: Double?) async -> FailureReason? {
        guard let written = await Task.detached(priority: .utility, operation: { DownloadPolicy.encryptedTracks(inMP4: file) }).value else {
            return .encryptedFormat
        }
        guard written >= tracks else { return .wrongKey }
        let positions = KeyedDownload.checkPositions(duration: duration)
        for (position, keyPictureOnly) in positions.map({ ($0, false) }) + positions.map({ ($0, true) }) {
            guard !Task.isCancelled else { return .wrongKey }
            let job = FFmpegJob(executableURL: URL(fileURLWithPath: ffmpegPath),
                                arguments: keyed.checkArguments(file: file, at: position, keyPictureOnly: keyPictureOnly),
                                onProgress: { _ in }, onInputDuration: { _ in })
            let outcome = await job.run { process in
                Task { @MainActor in DaemonSupervisor.shared.track(child: process) }
            }
            if outcome.exitStatus == 0, !outcome.wasTerminated, outcome.launchError == nil { return nil }
        }
        return .wrongKey
    }

    /// Registration runs in its own task, so a cancelled caller still receives
    /// the session and can revoke it, rather than abandoning a live one.
    private func registerRelayShielded(_ resources: [MediaRelayResourceDto]) async -> DaemonClient.MediaRelaySession? {
        let register = relayRegistrar
        let registration = Task { try await register(resources) }
        do { return try await registration.value } catch {
            DaemonLog.client("download.relay_unavailable", fields: ["error": "\(type(of: error))"])
            return nil
        }
    }

    /// Removes ffmpeg processes that have exited from the supervisor's list.
    private func untrackFinishedChildren() {
        DaemonSupervisor.shared.untrackExitedChildren()
    }

    /// An engine restart ends this keep-alive with the old engine. Unlike the
    /// player, a download does not restart it: a link that then
    /// expires fails over and is resolved again, which also renews its job.
    private func startVerifierIfNeeded(for link: StreamLinkDto) async -> String? {
        guard let data = link.extractorData, !data.isEmpty else { return nil }
        let start = verifierStarter, source = link.source
        // Its own task: a paused or cancelled download still learns the job's
        // ID and can stop it.
        return await Task { try? await start(source, data) }.value
    }

    // MARK: - Completion

    private func finalize(_ item: QueueItem, partURL: URL, token: UUID) async {
        // Final name: the planned stem with the real extension; if something
        // else appeared there meanwhile, take the next free name.
        var final = item.destinationURL
        var partURL = partURL
        let fm = FileManager.default
        if fm.fileExists(atPath: final.path) {
            let reserved: Set<String>
            do { reserved = try reservedBasePaths(excluding: item.id) }
            catch {
                item.state = .failed
                item.failureReason = .unknown("Couldn’t read download records: \(error.localizedDescription)")
                activityTrigger += 1
                upsertRecord(for: item)
                AppState.shared.presentError(item.failureReason?.label ?? "Couldn’t prepare the completed download.")
                return
            }
            let unique = Self.uniqueDestination(
                directory: final.deletingLastPathComponent(),
                baseName: final.deletingPathExtension().lastPathComponent,
                reservedKeys: reserved,
            )
            final = unique.deletingPathExtension().appendingPathExtension(final.pathExtension)
            do { partURL = try movePart(partURL, besides: final) }
            catch {
                failFinalization(item, error)
                return
            }
        }

        // 1. Journal the intent: planned final path and byte count, before
        // the rename. If this cannot be saved the part stays recoverable.
        item.destinationURL = final
        item.state = .finalizing
        item.statusDetail = nil
        item.speedBytesPerSecond = 0
        activityTrigger += 1
        guard upsertRecord(for: item) else { return }
        if finalizationFault?(.intentSaved) == true { return }

        // 2. Rename within the folder (same filesystem). A name taken in the
        // meantime gets one more unique name; any other failure keeps the
        // finished part and the journal, so Retry or the next launch can
        // complete the rename instead of downloading again.
        do {
            try renamePart(partURL, to: final)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            do {
                let reserved = try reservedBasePaths(excluding: item.id)
                let unique = Self.uniqueDestination(directory: final.deletingLastPathComponent(),
                    baseName: final.deletingPathExtension().lastPathComponent, reservedKeys: reserved)
                final = unique.deletingPathExtension().appendingPathExtension(final.pathExtension)
                partURL = try movePart(partURL, besides: final)
                item.destinationURL = final
                guard upsertRecord(for: item) else { return }
                try renamePart(partURL, to: final)
            } catch {
                failFinalization(item, error)
                return
            }
        } catch {
            failFinalization(item, error)
            return
        }
        if finalizationFault?(.renamed) == true { return }

        // 3. Commit the completed video immediately. Sidecars, the library
        // entry and the notification follow the committed state.
        guard commitFinalization(item, part: partURL) else { return }
        if finalizationFault?(.completionSaved) == true { return }
        notify(.completed(note: DownloadPolicy.missingPartsNote(item.missingParts)), item)

        // 4. Subtitle sidecars (Android parity): bounded, best effort, and
        // unable to turn the saved video back into an unrecorded transfer.
        let wanted = DownloadPolicy.subtitlesToDownload(
            item.subtitles,
            preferredLanguage: UserPreferences.shared.preferredSubtitleLanguages.first ?? "",
        )
        if !wanted.isEmpty {
            await Self.downloadSubtitles(wanted, for: final)
        }
    }

    /// Gives the part the name of a changed destination, before that
    /// destination is journaled: recovery finds the part by it.
    private func movePart(_ part: URL, besides final: URL) throws -> URL {
        let fm = FileManager.default
        let target = DownloadPolicy.partURL(for: final)
        try fm.moveItem(at: part, to: target)
        let metadata = DirectFileJob.metadataURL(forPart: target)
        try? fm.removeItem(at: metadata)
        try? fm.moveItem(at: DirectFileJob.metadataURL(forPart: part), to: metadata)
        return target
    }

    private func renamePart(_ part: URL, to final: URL) throws {
        if let injected = finalizationRenameFault?() { throw injected }
        try FileManager.default.moveItem(at: part, to: final)
    }

    /// The rename is done: record the completed video and tidy its sidecar.
    /// Shared by [finalize] and [reconcileFinalizing].
    @discardableResult
    private func commitFinalization(_ item: QueueItem, part: URL) -> Bool {
        item.state = .completed
        item.progress = 1
        item.failureReason = nil
        item.statusDetail = DownloadPolicy.missingPartsNote(item.missingParts)
        activityTrigger += 1
        guard upsertRecord(for: item) else {
            // The file has its final name already: Retry records it, and never
            // downloads it again over a key that belongs to it.
            item.failureReason = .finalizeFailed(item.failureReason?.label ?? "Couldn’t save download state")
            return false
        }
        try? FileManager.default.removeItem(at: DirectFileJob.metadataURL(forPart: part))
        addToLibrary(item)
        refreshFiles()
        return true
    }

    /// The finished part stays where it is; the record stays `finalizing`.
    private func failFinalization(_ item: QueueItem, _ error: Error) {
        let reason = FailureReason.finalizeFailed(DirectFileJob.fileSystemFailure(error).label)
        item.state = .failed
        item.failureReason = reason
        item.statusDetail = nil
        item.speedBytesPerSecond = 0
        activityTrigger += 1
        upsertRecord(for: item)
        DaemonLog.client("download.finalize_failed", fields: ["item": item.id.uuidString, "reason": reason.code])
        notify(.unsaved(reason), item)
    }

    /// Launch reconciliation for a record left in `finalizing`: the transfer
    /// was complete, so the outcome is decided from the files — never by
    /// downloading again over, or overwriting, something that is there.
    private func reconcileFinalizing(_ item: QueueItem) {
        item.awaitsFinalization = false
        let fm = FileManager.default
        let final = item.destinationURL
        let part = item.partURL
        func size(_ url: URL) -> Int64? { (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil }
        let expected = item.bytesWritten
        let finalSize = size(final), partSize = size(part)
        switch (finalSize, partSize) {
        case (let bytes?, nil) where expected <= 0 || bytes == expected:
            // Crash after the rename, before the completion was saved.
            guard commitFinalization(item, part: part) else { return }
            DaemonLog.client("download.finalize_reconciled", fields: ["item": item.id.uuidString, "outcome": "completed"])
        case (nil, let bytes?) where expected <= 0 || bytes == expected:
            // Crash before the rename (or a rename that failed): the finished part is still ours.
            do { try renamePart(part, to: final) }
            catch {
                failFinalization(item, error)
                return
            }
            guard commitFinalization(item, part: part) else { return }
            DaemonLog.client("download.finalize_reconciled", fields: ["item": item.id.uuidString, "outcome": "renamed"])
        case (nil, nil) where Self.availability(of: final) == .volumeUnavailable:
            // Unplugged, not absent: keep the journal and decide on Resume
            // or at the next launch.
            item.state = .paused
            item.awaitsFinalization = true
            item.statusDetail = "The download’s disk is not connected"
        default:
            // Missing, a different size, or both a part and a final file:
            // something else owns one of them. Report it; never overwrite.
            item.state = .failed
            item.failureReason = .unknown(finalSize == nil && partSize == nil
                ? "The finished file is missing from its folder."
                : "The finished file does not match what was downloaded. Check the folder, then retry.")
            upsertRecord(for: item)
            DaemonLog.client("download.finalize_reconciled", fields: ["item": item.id.uuidString, "outcome": "conflict"])
        }
    }

    private func fail(_ item: QueueItem, _ reason: FailureReason) {
        item.state = .failed
        item.failureReason = reason
        item.statusDetail = nil
        item.speedBytesPerSecond = 0
        // A finished part whose rename failed is never deleted.
        if case .finalizeFailed = reason {} else { discardWorthlessPart(of: item) }
        activityTrigger += 1
        upsertRecord(for: item)
        DaemonLog.client("download.failed", fields: ["item": item.id.uuidString, "reason": reason.code])
        notify(.failed(reason), item)
    }

    /// A remux partial is worthless; a direct partial stays so a later attempt
    /// can resume it (its sidecar metadata proves which file it belongs to).
    private func discardWorthlessPart(of item: QueueItem) {
        DownloadKeys.standard.remove(item.id)
        if !FileManager.default.fileExists(atPath: DirectFileJob.metadataURL(forPart: item.partURL).path) {
            try? FileManager.default.removeItem(at: item.partURL)
        }
    }

    // MARK: - Progress delivery

    private func applyProgressBlock(_ block: [String: String], itemID: UUID, token: UUID) {
        guard runs[itemID]?.token == token, let item = queue.first(where: { $0.id == itemID }) else { return }
        for key in ["out_time_us", "total_size", "speed", "progress"] {
            if let value = block[key] {
                item.ingest(progressKey: key, value: value)
            }
        }
    }

    private func applyInputDuration(_ duration: Double, itemID: UUID, token: UUID) {
        guard runs[itemID]?.token == token, let item = queue.first(where: { $0.id == itemID }) else { return }
        item.inputDurationSeconds = duration
    }

    private func applyDirectProgress(written: Int64, total: Int64?, itemID: UUID, token: UUID) {
        guard runs[itemID]?.token == token, let item = queue.first(where: { $0.id == itemID }) else { return }
        item.ingestDirect(written: written, total: total)
    }

    // MARK: - Watchdog & power

    private func ensureWatchdog() {
        guard watchdogTask == nil, !isTerminating else { return }
        watchdogTask = Task { @MainActor [weak self] in
            var lastTick = Date()
            while !Task.isCancelled {
                let interval = self?.watchdogInterval ?? 15
                try? await Task.sleep(for: .seconds(interval))
                guard let self else { return }
                let now = Date()
                if Self.spansSleep(last: lastTick, now: now, interval: interval) {
                    // The Mac slept: that time counts against no transfer.
                    for item in self.queue where item.state == .downloading { item.lastProgressAt = now }
                } else {
                    self.checkForStalls()
                }
                await self.pauseWhereTheDiskIsFull()
                lastTick = now
                if self.runs.isEmpty {
                    self.watchdogTask = nil
                    return
                }
            }
        }
    }

    /// Whether a watchdog tick came so late that the Mac must have slept.
    nonisolated static func spansSleep(last: Date, now: Date, interval: TimeInterval) -> Bool {
        now.timeIntervalSince(last) > interval + 30
    }

    private func checkForStalls() {
        let now = Date()
        for item in queue where item.state == .downloading {
            guard let run = runs[item.id], let job = run.job,
                  let last = item.lastProgressAt, now.timeIntervalSince(last) > stallTimeout,
                  !item.stallDetected else { continue }
            item.stallDetected = true
            DaemonLog.client("download.stalled", fields: ["item": item.id.uuidString])
            job.stop()
        }
    }

    /// Room was checked when the transfers began, but they and other programs
    /// use it up. What was fetched stays, and goes on when there is room.
    private func pauseWhereTheDiskIsFull() async {
        let directories = Set(queue.filter { $0.state == .downloading }.map(\.directory))
        guard !directories.isEmpty else { return }
        let freeBytes = drives.freeBytes
        let full = await Task.detached(priority: .utility) {
            directories.filter { (freeBytes($0) ?? .max) < DownloadPolicy.minimumFreeBytes }
        }.value
        guard !isTerminating else { return }
        for item in queue where item.state == .downloading && full.contains(item.directory) {
            // Before the pause saves the item: a hold is not the user's pause.
            item.isHeld = true
            pause(item)
            guard item.state == .paused else {
                item.isHeld = false
                continue
            }
            item.statusDetail = Self.holdDetail(.diskFull, item)
            announceHold(of: item)
        }
    }

    /// Keeps the Mac from idle-sleeping mid-download (the supervisor's own
    /// activity deliberately allows idle sleep).
    private func updatePowerAssertion() {
        let busy = queue.contains { $0.state == .downloading || $0.state == .resolving }
        if busy, powerActivity == nil, !isTerminating {
            powerActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .userInitiated],
                reason: "Downloading videos",
            )
        } else if !busy {
            endPowerAssertion()
        }
    }

    private func endPowerAssertion() {
        if let activity = powerActivity {
            ProcessInfo.processInfo.endActivity(activity)
            powerActivity = nil
        }
    }

    // MARK: - Notifications

    private func requestNotificationPermissionIfNeeded() {
        guard !notificationPermissionRequested else { return }
        notificationPermissionRequested = true
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    enum Notice: Equatable {
        case completed(note: String?)
        case unsaved(FailureReason)
        case failed(FailureReason)
        /// What the downloads wait for.
        case held(String)
    }

    /// What a notification says. A locked app names no title and no reason,
    /// which can hold a title or an extension's name.
    nonisolated static func notificationText(for notice: Notice, name: String, locked: Bool) -> (title: String, body: String) {
        switch notice {
        case .completed where locked: return ("Downloads", "A download finished.")
        case .unsaved where locked, .failed where locked, .held where locked: return ("Downloads", "A download needs attention.")
        case .completed(let note): return ("Download complete", name + (note.map { ". \($0)." } ?? ""))
        case .unsaved(let reason): return ("Download couldn’t be saved", "\(name): \(reason.label)")
        case .failed(let reason): return ("Download failed", "\(name): \(reason.label)")
        case .held(let detail): return ("Downloads are waiting", "\(detail). They go on by themselves.")
        }
    }

    private func notify(_ notice: Notice, _ item: QueueItem) {
        let text = Self.notificationText(for: notice, name: "\(item.title) — \(item.episodeLabel)", locked: AppLock.shared.isLocked)
        let content = UNMutableNotificationContent()
        content.title = text.title
        content.body = text.body
        content.sound = .default
        let request = UNNotificationRequest(identifier: item.id.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// The library entry belongs to the profile that queued the
    /// download, not to whichever profile is selected when it finishes.
    private func addToLibrary(_ item: QueueItem) {
        // Legacy records carry no owner: the download stays shared and is
        // filed only when someone adds it to their library explicitly.
        guard let origin = item.originProfileID else { return }
        guard let store = profileStoreName(origin) else {
            AppState.shared.presentError("“\(item.title)” was downloaded, but the profile that queued it no longer exists, so it was not added to a library. It is available in Downloads.")
            return
        }
        do {
            try LibraryStore.shared.markDownloaded(downloadID: item.id, provider: item.provider,
                url: item.destinationURL.path, title: item.title, inProfileStore: store)
        } catch {
            AppState.shared.presentError("“\(item.title)” was downloaded, but could not be added to its profile’s library: \(error.localizedDescription)")
        }
    }

    /// Explicit "Add to Library" for a completed download (e.g. a legacy one
    /// with no recorded owner): files it into the selected profile.
    func addCompletedToCurrentLibrary(_ record: DownloadRecord) {
        LibraryStore.shared.perform { try LibraryStore.shared.markDownloaded(
            downloadID: record.id, provider: record.provider, url: record.destinationPath, title: record.title) }
    }

    // MARK: - Subtitle sidecars

    /// The subtitle files CloudStream saved next to the video, named
    /// `<video base>.<lang>.<ext>`. These are deleted with it, so a longer
    /// name ("Dune.Part.Two.srt" beside "Dune.mp4") and the subtitles of
    /// another video ("Dune.Part.srt" beside "Dune.Part.mkv") don't count.
    nonisolated static func sidecarSubtitleFiles(for videoURL: URL) -> [URL] {
        let directory = videoURL.deletingLastPathComponent()
        let prefix = videoURL.deletingPathExtension().lastPathComponent + "."
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles],
        )) ?? []
        return contents.filter { url in
            guard url.lastPathComponent.hasPrefix(prefix),
                  DownloadPolicy.subtitleExtensions.contains(url.pathExtension.lowercased()) else { return false }
            let stem = url.deletingPathExtension()
            let language = stem.lastPathComponent.dropFirst(prefix.count)
            return !language.isEmpty && !language.contains(".") && !DownloadPolicy.videoExtensions.contains {
                FileManager.default.fileExists(atPath: stem.appendingPathExtension($0).path)
            }
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Sidecars as player subtitle tracks for local playback, with a file
    /// the user put there under the video's own name (`<video base>.srt`).
    nonisolated static func sidecarSubtitles(for videoURL: URL) -> [SubtitleDto] {
        let stem = videoURL.deletingPathExtension()
        let own = DownloadPolicy.subtitleExtensions.map { stem.appendingPathExtension($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        return (sidecarSubtitleFiles(for: videoURL) + own).map { file in
            let middle = file.deletingPathExtension().lastPathComponent.dropFirst(stem.lastPathComponent.count + 1)
            let language = middle.isEmpty ? "und" : String(middle)
            return SubtitleDto(url: file.path, language: language, label: language.uppercased(), mimeType: nil)
        }
    }

    /// Optional enrichment: a sidecar that is unavailable or over its byte
    /// budget is skipped and never fails the saved video. Nothing is left
    /// beside a video that was deleted or moved in the meantime.
    nonisolated static func downloadSubtitles(_ subtitles: [SubtitleDto], for videoURL: URL,
                                              maxBytes: Int = BoundedHTTPResource.subtitleBytes) async {
        func videoExists() -> Bool { FileManager.default.fileExists(atPath: videoURL.path) }
        var usedNames = Set<String>()
        for subtitle in subtitles {
            guard !Task.isCancelled, let url = URL(string: subtitle.url), DownloadPolicy.isAllowedRemoteURL(subtitle.url) else { continue }
            var request = URLRequest(url: url)
            request.setValue(defaultUserAgent, forHTTPHeaderField: "User-Agent")
            // The limit holds while bytes arrive, not after a full body is buffered.
            guard let data = try? await BoundedHTTPResource.load(request, maxBytes: maxBytes) else { continue }
            let language = DownloadPolicy.sanitizedFileName(subtitle.language)
                .replacing(".", with: "_")
                .replacing(" ", with: "_")
            var name = language.isEmpty ? "und" : language
            var counter = 2
            while usedNames.contains(name) {
                name = "\(language)_\(counter)"
                counter += 1
            }
            usedNames.insert(name)
            let target = videoURL.deletingPathExtension()
                .appendingPathExtension(name)
                .appendingPathExtension(DownloadPolicy.subtitleExtension(for: subtitle))
            guard !Task.isCancelled, videoExists() else { return }
            try? data.write(to: target, options: .atomic)
            // Deleted during the write: the deletion could not see this file yet.
            if !videoExists() { try? FileManager.default.removeItem(at: target) }
        }
    }

    // MARK: - ffmpeg

    nonisolated static func ffmpegBinaryPath() -> String? {
        if let path = Bundle.main.path(forResource: "ffmpeg", ofType: nil, inDirectory: "Binaries") {
            return path
        }
        // Development fallback: Homebrew/system ffmpeg
        #if DEBUG
        if FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg") {
            return "/opt/homebrew/bin/ffmpeg"
        }
        if FileManager.default.isExecutableFile(atPath: "/usr/local/bin/ffmpeg") {
            return "/usr/local/bin/ffmpeg"
        }
        #endif
        return nil
    }

    /// ffmpeg invocation for one input (+ separate audio tracks).
    ///
    /// Security: `-protocol_whitelist` confines the input and everything it
    /// references (segments, keys, nested playlists) to http(s); header
    /// values are stripped of control characters so they can't inject
    /// header lines. Headers travel in argv, which other processes of the
    /// same user can read, so a link with any but the usual ones never reaches
    /// here with them: [attemptFFmpeg] relays it and passes no headers at all.
    /// [hlsInputs]: whether each input (video, then audio) is HLS, taken from
    /// the original addresses when the inputs are relay URLs. [forceHLS]:
    /// name the video's format, for a playlist that neither its address nor
    /// its content type gives away; ffmpeg refuses to guess it. [keyed]: how
    /// an encrypted stream is read and written encrypted again; without it, or
    /// into anything but MP4, such a stream is refused.
    nonisolated static func ffmpegArguments(link: StreamLinkDto, outputPath: String, format: String,
                                            hlsInputs: [Bool]? = nil, forceHLS: Bool = false,
                                            keyed: KeyedDownload? = nil) throws -> [String] {
        try MediaResourcePolicy.validate(link)
        guard link.drm == keyed?.key, keyed.map({ format == "mp4" && $0.inputs.count == link.audioTracks.count + 1 }) ?? true else {
            throw MediaResourcePolicy.Rejection.invalidDecryptionKey
        }
        if DownloadPolicy.needsRelay(link) { throw MediaResourcePolicy.Rejection.unsupportedURL }
        var arguments = [
            "-hide_banner",
            "-nostdin",
            "-y",
            "-loglevel", "info",
            "-progress", "pipe:1",
            "-nostats",
        ]

        func inputOptions(headers rawHeaders: [String: String], hls: Bool) throws -> [String] {
            let headers = try DownloadPolicy.sanitizedHeaders(DownloadPolicy.withoutTransferHeaders(rawHeaders))
            var options = [
                "-protocol_whitelist", DownloadPolicy.ffmpegProtocolWhitelist,
            ]
            // Only an HLS input consumes these; ffmpeg rejects options the
            // chosen demuxer leaves unused.
            if hls { options.append(contentsOf: DownloadPolicy.ffmpegHLSInputOptions) }
            options += [
                "-reconnect", "1",
                "-reconnect_streamed", "1",
                "-reconnect_on_network_error", "1",
                "-reconnect_delay_max", "10",
                "-rw_timeout", "30000000", // 30 s without I/O → error
            ]
            // These two have options of their own.
            let extra = headers
                .filter { !["user-agent", "referer"].contains($0.name.lowercased()) }
                .map { "\($0.name): \($0.value)" }
                .joined(separator: "\r\n")
            if !extra.isEmpty {
                options.append(contentsOf: ["-headers", extra + "\r\n"])
            }
            if let referer = DownloadPolicy.header("Referer", in: headers), !referer.isEmpty {
                options.append(contentsOf: ["-referer", referer])
            }
            let userAgent = DownloadPolicy.header("User-Agent", in: headers).flatMap { $0.isEmpty ? nil : $0 }
                ?? defaultUserAgent
            options.append(contentsOf: ["-user_agent", userAgent])
            return options
        }

        func isHLS(_ index: Int, url: String, type: String?) -> Bool {
            if let hlsInputs, hlsInputs.indices.contains(index) { return hlsInputs[index] }
            return DownloadPolicy.isHLS(url: url, type: type)
        }
        arguments.append(contentsOf: try inputOptions(headers: link.headers, hls: isHLS(0, url: link.url, type: link.type)))
        arguments += keyed?.inputArguments(0) ?? []
        if forceHLS { arguments.append(contentsOf: ["-f", "hls"]) }
        arguments.append(contentsOf: ["-i", link.url])

        // Split audio (separate audio renditions): add each as an input and
        // map video + all audio explicitly. Otherwise ffmpeg's default
        // selection keeps the best video and best audio stream.
        let audioTracks = link.audioTracks
        if !audioTracks.isEmpty {
            for (index, track) in audioTracks.enumerated() {
                arguments.append(contentsOf: try inputOptions(headers: track.headers.isEmpty ? link.headers : track.headers,
                                                              hls: isHLS(index + 1, url: track.url, type: nil)))
                arguments += keyed?.inputArguments(index + 1) ?? []
                arguments.append(contentsOf: ["-i", track.url])
            }
            // Separate tracks map first so output audio stream N is track N
            // (language tags line up); any audio muxed into input 0 follows.
            arguments.append(contentsOf: ["-map", "0:v:0"])
            for index in audioTracks.indices {
                arguments.append(contentsOf: ["-map", "\(index + 1):a:0"])
            }
            arguments.append(contentsOf: ["-map", "0:a?"])
            for (index, track) in audioTracks.enumerated() {
                if let language = track.language, !language.isEmpty {
                    arguments.append(contentsOf: ["-metadata:s:a:\(index)", "language=\(language)"])
                }
            }
        }

        arguments.append(contentsOf: [
            "-c", "copy",
            "-sn",
            "-dn",
        ])
        arguments += keyed?.outputArguments ?? []
        // No +faststart for MP4: it helps only a file streamed from the web,
        // and rewrites the whole file at the end, silently, which on a slow
        // disk outlasts the stall watchdog.
        arguments.append(contentsOf: ["-f", format, outputPath])
        return arguments
    }
}
