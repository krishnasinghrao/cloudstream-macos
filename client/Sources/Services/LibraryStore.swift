import Foundation
import SwiftData

/// A download to file in the queue, before it has a stored row.
struct NewDownloadRecord: Sendable {
    let id: UUID
    let title: String
    let episodeLabel: String
    let provider: String
    let providerID: String?
    let episodeData: String
    let destinationPath: String
    let durationSeconds: Double?
    let createdAt: Date
    let preferredSource: String?
    let originProfileID: UUID?
}

/// SwiftData persistence facade for library, watch history, and search history
/// (Architecture.md §2.1 Storage).
///
/// Mutations use an exclusively owned context, rollback on read/save failure,
/// and throw to their caller. Only successful `save()` calls bump
/// a counter: `version`, `downloadsVersion` or `galleryVersion`, by what was
/// saved. Views read `LibraryStore.shared.version` once per body so the
/// Observation system invalidates them on change — no `.id()` nukes, no
/// polling timers.
@MainActor
@Observable
final class LibraryStore {
    static let shared = LibraryStore(storeDirectory: AppEnvironment.crashFixtureStoreDirectory)

    /// The app-wide store: download records plus the default profile's
    /// library (the original single-user database, unchanged on disk).
    private(set) var container: ModelContainer?
    /// A non-default profile's library store; nil = default.
    private var profileContainer: ModelContainer?
    private let inMemory: Bool
    @ObservationIgnored private let storeDirectory: URL?
    /// The shot gallery's image folders, one per profile store (ADR-0024).
    @ObservationIgnored let galleryFiles: GalleryFiles
    /// The posters users chose for titles, one folder per profile store (ADR-0025).
    @ObservationIgnored let customPosterFiles: CustomPosterFiles
    /// Chosen posters by title ID (merged sources included), for the
    /// library version and profile store they were read in.
    @ObservationIgnored private var customPosterCache: (version: UInt64, store: String, map: [String: String])?
    /// Chosen posters being downloaded again after a restore.
    @ObservationIgnored private var customPosterRepairs = Set<String>()
    /// Stills whose credits are being asked of TMDB now.
    @ObservationIgnored var galleryCreditsInFlight = Set<String>()
    @ObservationIgnored private var libraryContext: ModelContext? {
        didSet { savedTitles = nil }
    }
    /// The open library's titles, once something asked for all of them;
    /// `save` keeps them current (see `titles(in:)`).
    @ObservationIgnored private var savedTitles: [SavedTitle]?
    @ObservationIgnored private var downloadsContext: ModelContext?
    @ObservationIgnored private let containerFactory: (Schema, [ModelConfiguration]) throws -> ModelContainer
    private struct ProgressKey: Hashable {
        let owner: ObjectIdentifier
        let item: String
        let episode: String?
    }
    private struct PendingProgress {
        let context: ModelContext
        let details: DetailsDto
        let episode: EpisodeDto?
        let position: Double
        let duration: Double
        let recordedAt: Date
        let order: ContinuousClock.Instant
        let notify: Bool
        /// The player says this play is over: watched, wherever it stopped.
        let finished: Bool
    }
    @ObservationIgnored private var pendingProgress: [ProgressKey: PendingProgress] = [:]
    /// Positions played while the selected profile's store could not be
    /// opened. They wait for that same store and are never written to another
    /// profile. Unsaved positions are also journaled to disk
    /// (`progressJournalURL`), so quitting first does not lose them.
    private struct UnownedProgressKey: Hashable {
        let storeName: String
        let item: String
        let episode: String?
    }
    private struct UnownedProgress {
        let details: DetailsDto
        let episode: EpisodeDto?
        let position: Double
        let duration: Double
        let recordedAt: Date
        let order: ContinuousClock.Instant
        let finished: Bool
    }
    @ObservationIgnored private var unownedProgress: [UnownedProgressKey: UnownedProgress] = [:]
    /// One unsaved position on disk, replayed into its store at the next launch.
    private struct ProgressJournalEntry: Codable {
        let storeName: String
        let details: DetailsDto
        let episode: EpisodeDto?
        let position: Double
        let duration: Double
        let recordedAt: Date
        /// Absent in journals written before it existed.
        let finished: Bool?
    }
    /// Unsaved positions survive a quit here; nil keeps them in memory only.
    @ObservationIgnored private let progressJournalURL: URL?
    @ObservationIgnored private var progressJournalOnDisk = false
    /// Store the selected profile is meant to use, whether or not it opened.
    @ObservationIgnored private var intendedProfileStoreName = LibraryStore.defaultStoreName
    var unownedProgressCount: Int { unownedProgress.count }
    private(set) var pendingProgressFailure: String?
    /// True while a restore writes this profile's store off the main thread.
    private(set) var isImporting = false
    private(set) var identityMigrationFailure: String?

    enum StoreHealth: Equatable {
        case opening
        case available
        case failed(String)
    }
    private(set) var sharedStoreHealth: StoreHealth = .opening
    private(set) var profileStoreHealth: StoreHealth = .opening
    private(set) var readFailure: String?
    @ObservationIgnored private var scheduledReadFailure: String?
    @ObservationIgnored private var scheduledReadGeneration: UInt64?

    /// Narrow fault seam: tests fail actual read/commit boundaries, retaining
    /// the production SwiftData transaction and model graph.
    enum PersistenceBoundary: Equatable {
        case snapshotRead, restoreRead, restoreCommit, mutationRead, mutationCommit, queryRead
        case identitySnapshot, identityCommit
    }
    @ObservationIgnored var mutationClock: () -> Date = Date.init
    @ObservationIgnored var persistenceFault: ((PersistenceBoundary) throws -> Void)?

    /// Bumped on every saved change of titles, history and pages; the
    /// observation hook for views.
    private(set) var version: UInt64 = 0 {
        didSet { versionChanged?() }
    }
    /// For work that goes on without a window, where no view observes `version`.
    @ObservationIgnored var versionChanged: (@MainActor () -> Void)?

    /// Bumped only when download records change: a download's steps don't
    /// read the library again.
    private(set) var downloadsVersion: UInt64 = 0

    /// Bumped when the background fill learned facts that only suggestions
    /// use (`TitleFacts`): Home shows a pick's backdrop, plot and logo then,
    /// and no other screen reads the library again.
    private(set) var factsVersion: UInt64 = 0
    @ObservationIgnored private var hasNewFacts = false

    /// Bumped only when the gallery's stills, boards or filings change, or
    /// the store behind them does: the Gallery screen redraws on this, not
    /// on every library change.
    private(set) var galleryVersion: UInt64 = 0

    /// Unlike `version`, this changes only when the selected store's ownership
    /// changes. Returning to the same profile must not revive suspended work.
    private(set) var profileGeneration: UInt64 = 0
    /// Store file name of the selected profile (default store when none).
    @ObservationIgnored private var activeProfileStoreName = LibraryStore.defaultStoreName
    struct ProfileOperationContext: Equatable {
        fileprivate let store: ObjectIdentifier
        fileprivate let context: ObjectIdentifier
        fileprivate let generation: UInt64
    }

    func captureProfileOperation() throws -> ProfileOperationContext {
        guard let context, profileStoreHealth == .available else { throw ImportError.storeUnavailable }
        return ProfileOperationContext(store: ObjectIdentifier(self), context: ObjectIdentifier(context),
                                       generation: profileGeneration)
    }

    func owns(_ operation: ProfileOperationContext) -> Bool {
        guard let context, profileStoreHealth == .available else { return false }
        return operation.store == ObjectIdentifier(self) && operation.context == ObjectIdentifier(context)
            && operation.generation == profileGeneration
    }

    /// `CS_IN_MEMORY_DB=1` keeps the old behavior for smoke tests; tests can
    /// also construct an isolated store directly. An explicit directory permits
    /// disk-backed fixtures without ever opening the production database.
    /// - Parameter progressJournalURL: where unsaved playback positions are
    ///   kept across launches; nil uses the store directory (or Application
    ///   Support) for disk-backed stores and no journal for in-memory ones.
    init(inMemory: Bool = false,
         storeDirectory: URL? = nil,
         progressJournalURL: URL? = nil,
         containerFactory: @escaping (Schema, [ModelConfiguration]) throws -> ModelContainer = {
             try ModelContainer(for: $0, configurations: $1)
         }) {
        self.inMemory = inMemory || (AppEnvironment.isIsolated() && storeDirectory == nil)
        self.storeDirectory = storeDirectory
        galleryFiles = GalleryFiles(root: GalleryFiles.defaultRoot(storeDirectory: storeDirectory))
        customPosterFiles = CustomPosterFiles(root: CustomPosterFiles.defaultRoot(storeDirectory: storeDirectory))
        self.containerFactory = containerFactory
        if let progressJournalURL {
            self.progressJournalURL = progressJournalURL
        } else if self.inMemory {
            self.progressJournalURL = nil
        } else {
            let base = storeDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("CloudStream", isDirectory: true)
            self.progressJournalURL = base?.appendingPathComponent("PendingProgress.json")
        }
        do {
            let schema = Schema(Self.modelTypes)
            let configuration = try configuration(named: Self.defaultStoreName, schema: schema)
            container = try containerFactory(schema, [configuration])
            libraryContext = ModelContext(container!)
            libraryContext?.autosaveEnabled = false
            downloadsContext = ModelContext(container!)
            downloadsContext?.autosaveEnabled = false
            sharedStoreHealth = .available
            profileStoreHealth = .available
        } catch {
            DaemonLog.client("store.container_failed", fields: ["error": error.localizedDescription])
            container = nil
            sharedStoreHealth = .failed(error.localizedDescription)
            profileStoreHealth = .failed(error.localizedDescription)
        }
        if container != nil {
            removeDownloadOrphansLogged()
            clearLegacyLearnedSourcesLogged()
        }
        loadProgressJournal()
    }

    /// Every persisted model. Evolution is additive-only with defaulted
    /// properties so SwiftData lightweight-migrates (docs/adr/0006).
    static let modelTypes: [any PersistentModel.Type] = [
        StoredMediaItem.self,
        DownloadRecord.self,
        EpisodeProgress.self,
        TitlePlaybackPrefs.self,
        LearnedSource.self,
        LibraryMigrationRecord.self,
        LibraryPage.self,
        LibraryPageEntry.self,
        GalleryBoard.self,
        GalleryStill.self,
        GalleryBoardEntry.self,
        TitleFacts.self,
        TitleSignal.self,
    ]

    nonisolated static let defaultStoreName = "CloudStreamMac"

    private func configuration(named name: String, schema: Schema) throws -> ModelConfiguration {
        guard !inMemory, let storeDirectory else {
            return ModelConfiguration(name, schema: schema, isStoredInMemoryOnly: inMemory)
        }
        // Profile names are generated identifiers, never arbitrary paths.
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\\"), !name.contains("\0") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        return ModelConfiguration(name, schema: schema,
            url: storeDirectory.appendingPathComponent(name + ".store"), cloudKitDatabase: .none)
    }

    /// Models that live in a profile's own store.
    static let profileModelTypes: [any PersistentModel.Type] = [
        StoredMediaItem.self,
        EpisodeProgress.self,
        TitlePlaybackPrefs.self,
        LearnedSource.self,
        LibraryMigrationRecord.self,
        LibraryPage.self,
        LibraryPageEntry.self,
        GalleryBoard.self,
        GalleryStill.self,
        GalleryBoardEntry.self,
        TitleFacts.self,
        TitleSignal.self,
    ]

    /// Library, history and playback memory of the active profile.
    private var context: ModelContext? {
        libraryContext
    }

    /// Download records are per-Mac, not per-profile.
    private var sharedContext: ModelContext? {
        downloadsContext
    }

    /// Switches the library to a profile's store (nil = default profile).
    /// Every view re-reads through `version`.
    func activateProfileStore(named storeName: String?, identityProviders: [LibraryIdentityMigration.Provider] = []) throws {
        guard !isImporting else { throw ImportError.restoreInProgress }
        try flushOwnedProgress(notifyObservers: true)
        guard context?.hasChanges != true else { throw ImportError.pendingChanges }
        let previousContainer = profileContainer
        let previousContext = libraryContext
        let previousIdentityFailure = identityMigrationFailure
        profileStoreHealth = .opening
        do {
            if let storeName, storeName != Self.defaultStoreName {
                let schema = Schema(Self.profileModelTypes)
                let configuration = try configuration(named: storeName, schema: schema)
                profileContainer = try containerFactory(schema, [configuration])
            } else {
                guard container != nil else { throw ImportError.storeUnavailable }
                profileContainer = nil
            }
            libraryContext = (profileContainer ?? container).map(ModelContext.init)
            libraryContext?.autosaveEnabled = false
            // A store that can't be read doesn't open. Titles that couldn't be
            // tidied up are no reason to keep the library shut: the banner says
            // so, and two titles with one identity need the user's choice,
            // which is made in the open library.
            _ = try withMutation(shared: false) { try $0.fetchCount(FetchDescriptor<StoredMediaItem>()) }
            do { try migrateProviderIdentities(providers: identityProviders) }
            catch ImportError.identityConflict(_) { DaemonLog.client("library.identity_conflict") }
            catch { DaemonLog.client("library.identity_migration_failed", fields: ["error": error.localizedDescription]) }
            profileStoreHealth = .available
            activeProfileStoreName = storeName ?? Self.defaultStoreName
            intendedProfileStoreName = activeProfileStoreName
            readFailure = nil
            cancelProfileOperations()
            profileGeneration &+= 1
            version += 1
            galleryVersion &+= 1
            adoptUnownedProgress()
            movePageEntriesToTitlesLogged()
            removeDownloadOrphansLogged()
            clearLegacyLearnedSourcesLogged()
            addRowsOfPageTitlesLogged()
            repairPageArtworkLogged()
            tidyCustomPosters()
            tidyGalleryFiles()
            do { try pruneVisits() }
            catch { DaemonLog.client("library.visits_failed", fields: ["error": error.localizedDescription]) }
        } catch {
            // Retain the previous store/context until a replacement opens.
            profileContainer = previousContainer
            libraryContext = previousContext
            identityMigrationFailure = previousIdentityFailure
            profileStoreHealth = previousContext == nil ? .failed(error.localizedDescription) : .available
            throw error
        }
    }

    /// A failed startup must never display the default profile under the
    /// selected profile's identity. Downloads keep their independent store.
    /// - Parameter storeName: the store that failed to open (nil = default),
    ///   so progress played meanwhile can wait for it.
    func suspendProfileAfterStartupFailure(_ error: Error, storeName: String? = nil) {
        cancelProfileOperations()
        profileGeneration &+= 1
        intendedProfileStoreName = storeName ?? Self.defaultStoreName
        libraryContext = nil
        profileStoreHealth = .failed(error.localizedDescription)
        readFailure = error.localizedDescription
        version += 1
        galleryVersion &+= 1
    }

    func retryOpeningStores(profileStoreName: String?) throws {
        if container == nil {
            let schema = Schema(Self.modelTypes)
            do {
                let configuration = try configuration(named: Self.defaultStoreName, schema: schema)
                let reopened = try containerFactory(schema, [configuration])
                container = reopened
                downloadsContext = ModelContext(reopened)
                downloadsContext?.autosaveEnabled = false
                downloadsVersion &+= 1
                sharedStoreHealth = .available
            } catch {
                sharedStoreHealth = .failed(error.localizedDescription)
                throw error
            }
        }
        do {
            try activateProfileStore(named: profileStoreName)
            // Verify both domains before dismissing the recovery state.
            _ = try downloadRecords()
            _ = try counts()
            readFailure = nil
        } catch {
            readFailure = error.localizedDescription
            throw error
        }
    }

    /// The banner's "Retry": what didn't open is opened first, since only then
    /// can a position that waits for it be saved.
    func retryLibrary(profileStoreName: String?) throws {
        if readFailure != nil || context == nil || container == nil { try retryOpeningStores(profileStoreName: profileStoreName) }
        try flushPendingProgress()
    }

    /// Whether the library on disk did not open, so that starting again with
    /// an empty one, to be filled from a backup, is a way out.
    var canSetLibraryAside: Bool {
        if case .failed = profileStoreHealth { return !inMemory }
        return !inMemory && container == nil
    }

    /// Moves a library that can't be opened, with its stills and chosen
    /// posters, to a folder of its own, and opens an empty one in its place.
    /// Nothing is deleted.
    /// - Returns: that folder.
    @discardableResult
    func setDamagedLibraryAside(profileStoreName: String?) throws -> URL {
        guard canSetLibraryAside else { throw ImportError.storeUnavailable }
        let name = container == nil ? Self.defaultStoreName : profileStoreName ?? Self.defaultStoreName
        let store = try configuration(named: name, schema: Schema(Self.modelTypes)).url
        libraryContext = nil
        profileContainer = nil
        if name == Self.defaultStoreName {
            downloadsContext = nil
            container = nil
        }
        let folder = galleryFiles.root.deletingLastPathComponent()
            .appendingPathComponent("Damaged Library \(Date().formatted(.iso8601).replacing(":", with: "-"))", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The database first: when it can't be moved, all stays as it was.
        for suffix in Self.databaseSuffixes where manager.fileExists(atPath: store.path + suffix) {
            try manager.moveItem(atPath: store.path + suffix, toPath: folder.path + "/" + store.lastPathComponent + suffix)
        }
        // Left there, they would be cleared away as belonging to no title.
        for pictures in [galleryFiles.folder(storeName: name), customPosterFiles.folder(storeName: name)] {
            try? manager.moveItem(at: pictures, to: folder.appendingPathComponent(pictures.deletingLastPathComponent().lastPathComponent))
        }
        DaemonLog.client("store.set_aside")
        try retryLibrary(profileStoreName: profileStoreName)
        return folder
    }

    /// SwiftUI rendering cannot throw. This named presentation policy reports
    /// failure after the render pass, avoiding observable mutation in body.
    /// The fallback is unavailable display data; readFailure keeps it distinct
    /// from a successful empty database and offers explicit retry.
    func readForDisplay<T>(or fallback: T, _ action: () throws -> T) -> T {
        do { return try action() }
        catch {
            let message = error.localizedDescription
            if readFailure != message, scheduledReadFailure != message || scheduledReadGeneration != version {
                scheduledReadFailure = message
                let generation = version
                scheduledReadGeneration = generation
                Task { @MainActor [weak self] in
                    guard let self, self.scheduledReadFailure == message, self.scheduledReadGeneration == generation else { return }
                    self.scheduledReadFailure = nil
                    self.scheduledReadGeneration = nil
                    guard self.version == generation else { return }
                    self.readFailure = message
                }
            }
            return fallback
        }
    }

    /// Deletes a (non-active, non-default) profile's store, and what is kept
    /// for it: its stills (ADR-0024), its chosen posters (ADR-0025), its
    /// subtitles and the copies of its library.
    func deleteProfileStore(named storeName: String) {
        guard storeName != Self.defaultStoreName, !inMemory,
              let url = try? configuration(named: storeName, schema: Schema(Self.profileModelTypes)).url else { return }
        for suffix in Self.databaseSuffixes { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        galleryFiles.removeFolder(storeName: storeName)
        customPosterFiles.removeFolder(storeName: storeName)
        removeSubtitles(storeName: storeName)
        Self.removeRecoveryCopies(ofStoreAt: url)
    }

    /// A SQLite database and the two files beside it that belong to it.
    private static let databaseSuffixes = ["", "-wal", "-shm"]

    /// The names of a profile's subtitle files say what was watched.
    private func removeSubtitles(storeName: String) {
        guard !inMemory, storeDirectory == nil else { return }
        SubtitleFiles.removeFolder(storeName: storeName)
    }

    /// The whole-library copies made before upgrades and AI-client changes go
    /// with a deleted profile too.
    private static func removeRecoveryCopies(ofStoreAt url: URL) {
        SQLiteRecoverySnapshot.prune(directory: url.deletingLastPathComponent().appendingPathComponent("IdentityRecovery", isDirectory: true),
                                     sourceStore: url.lastPathComponent, reasonPrefix: "", keep: 0)
    }

    /// Whether a profile has a library on this Mac. A profile that was made
    /// but never opened has none yet.
    func hasProfileStore(named storeName: String?) -> Bool {
        guard let storeName, storeName != Self.defaultStoreName, !inMemory else { return true }
        do {
            let configuration = try configuration(named: storeName, schema: Schema(Self.profileModelTypes))
            return FileManager.default.fileExists(atPath: configuration.url.path)
        } catch {
            // Can't tell: opening it reports what is wrong.
            return true
        }
    }

    /// The library of a profile that isn't selected. The store must already
    /// exist: a deleted or never-opened profile is unavailable, not silently
    /// recreated.
    private func ownedContainer(storeName: String) throws -> ModelContainer {
        guard !inMemory else { throw ImportError.storeUnavailable }
        if storeName == Self.defaultStoreName {
            guard let container else { throw ImportError.storeUnavailable }
            return container
        }
        let schema = Schema(Self.profileModelTypes)
        let configuration = try configuration(named: storeName, schema: schema)
        guard FileManager.default.fileExists(atPath: configuration.url.path) else { throw ImportError.storeUnavailable }
        return try containerFactory(schema, [configuration])
    }

    /// Runs `body` in a context owned by `storeName`'s profile library (nil =
    /// the selected one) without switching the visible profile.
    private func withOwnedProfileContext<T>(storeName: String?, _ body: (ModelContext) throws -> T) throws -> T {
        guard let storeName, storeName != activeProfileStoreName else { return try withMutation(shared: false, body) }
        let owner = try ownedContainer(storeName: storeName)
        let context = ModelContext(owner)
        context.autosaveEnabled = false
        do {
            try persistenceFault?(.mutationRead)
            return try body(context)
        } catch {
            context.rollback()
            throw error
        }
    }

    /// Files a finished download ("Recently Added") into the library of the
    /// profile that queued it, whichever is selected now, or into the selected
    /// one. It gets no watch status unless an entry already exists.
    func markDownloaded(downloadID: UUID, provider: String, url: String, title: String, inProfileStore storeName: String? = nil) throws {
        let id = LibraryIdentity.localDownload(downloadID)
        guard try downloadRecords().contains(where: { $0.id == downloadID && $0.destinationPath == url && $0.statusRaw == 4 }) else {
            throw ImportError.identityConflict("The completed download record does not match this file.")
        }
        try withOwnedProfileContext(storeName: storeName) { context in
            if let existing = try mutationItem(id: id, in: context) {
                guard existing.mediaType == "Download" else { throw ImportError.identityConflict("The local title identity is already in use.") }
                existing.providerURL = url
                existing.providerName = provider
            } else {
                context.insert(StoredMediaItem(id: id, title: title, providerName: provider, providerURL: url, mediaType: "Download"))
            }
            try save(context: context)
        }
    }

    /// Removes a download's library entry, so a deleted file leaves no dead
    /// item behind, from the selected profile or from the one that owns it. A
    /// missing profile store has nothing to remove.
    func removeDownloadedEntry(downloadID: UUID, inProfileStore storeName: String? = nil) throws {
        let id = LibraryIdentity.localDownload(downloadID)
        do {
            try withOwnedProfileContext(storeName: storeName) { context in
                let item = try mutationItem(id: id, in: context)
                let removed = try Self.deleteLocalDownloadRows(itemID: id, in: context)
                guard item != nil || removed > 0 else { return }
                if let item { context.delete(item) }
                try save(context: context)
            }
        } catch ImportError.storeUnavailable where storeName != nil { return }
    }

    /// All download records, newest first (Downloads view).
    func downloadRecords() throws -> [DownloadRecord] {
        let context = sharedContext
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let descriptor = FetchDescriptor<DownloadRecord>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)],
        )
        return (try context.fetch(descriptor))
    }

    /// UUID lookup keeps local playback authorization tied to the shared
    /// completed record without materializing the entire download queue.
    func downloadRecord(id: UUID) throws -> DownloadRecord? {
        guard let context = sharedContext else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        var descriptor = FetchDescriptor<DownloadRecord>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    // MARK: - Download Record Mutations

    /// Files several new downloads as queued, in one save.
    func insertDownloadRecords(_ records: [NewDownloadRecord]) throws {
        guard !records.isEmpty else { return }
        try withMutation(shared: true) { context in
            for record in records {
                context.insert(DownloadRecord(
                    id: record.id,
                    title: record.title,
                    episodeLabel: record.episodeLabel,
                    provider: record.provider,
                    episodeData: record.episodeData,
                    destinationPath: record.destinationPath,
                    durationSeconds: record.durationSeconds,
                    createdAt: record.createdAt,
                    providerID: record.providerID,
                    preferredSource: record.preferredSource,
                    originProfileID: record.originProfileID,
                ))
            }
            try save(context: context)
        }
    }

    func upsertDownloadRecord(
        id: UUID,
        title: String,
        episodeLabel: String,
        provider: String,
        episodeData: String,
        destinationPath: String,
        statusRaw: Int,
        bytesWritten: Int64 = 0,
        durationSeconds: Double? = nil,
        failureReason: String? = nil,
        completedAt: Date? = nil,
        createdAt: Date = Date(),
        providerID: String? = nil,
        preferredSource: String? = nil,
        originProfileID: UUID? = nil
    ) throws {
        try withMutation(shared: true) { context in
            let descriptor = FetchDescriptor<DownloadRecord>(predicate: #Predicate { $0.id == id })
            if let existing = (try context.fetch(descriptor)).first {
                if existing.originProfileID == nil { existing.originProfileID = originProfileID }
                existing.statusRaw = statusRaw
                existing.bytesWritten = bytesWritten
                existing.failureReason = failureReason
                // The final extension is only known on completion (direct .mkv,
                // Matroska fallback, collision rename).
                existing.destinationPath = destinationPath
                existing.createdAt = createdAt
                if existing.providerID == nil { existing.providerID = providerID }
                if let completedAt {
                    existing.completedAt = completedAt
                }
            } else {
                context.insert(
                    DownloadRecord(
                        id: id,
                        title: title,
                        episodeLabel: episodeLabel,
                        provider: provider,
                        episodeData: episodeData,
                        destinationPath: destinationPath,
                        statusRaw: statusRaw,
                        bytesWritten: bytesWritten,
                        durationSeconds: durationSeconds,
                        failureReason: failureReason,
                        createdAt: createdAt,
                        completedAt: completedAt,
                        providerID: providerID,
                        preferredSource: preferredSource,
                        originProfileID: originProfileID,
                    )
                )
            }
            try save(context: context)
        }
    }

    /// Records (or withdraws) the intent to delete a download's file. Saved
    /// before the file is touched, so an interrupted deletion can be finished.
    func setDownloadDeletionIntent(id: UUID, at date: Date?) throws {
        try withMutation(shared: true) { context in
            guard let record = try context.fetch(FetchDescriptor<DownloadRecord>(predicate: #Predicate { $0.id == id })).first else {
                throw ImportError.identityConflict("The download record no longer exists.")
            }
            record.deletionRequestedAt = date
            try save(context: context)
        }
    }

    /// Deletes a local download's history, playback settings and page
    /// entries: they belong to the file and go with it. Left behind, they
    /// made every backup fail validation.
    private static func deleteLocalDownloadRows(itemID: String, in context: ModelContext) throws -> Int {
        var removed = 0
        for row in try context.fetch(FetchDescriptor<EpisodeProgress>(predicate: #Predicate { $0.itemID == itemID })) {
            context.delete(row)
            removed += 1
        }
        for row in try context.fetch(FetchDescriptor<TitlePlaybackPrefs>(predicate: #Predicate { $0.itemID == itemID })) {
            context.delete(row)
            removed += 1
        }
        for row in try context.fetch(FetchDescriptor<LearnedSource>(predicate: #Predicate { $0.itemID == itemID })) {
            context.delete(row)
            removed += 1
        }
        for row in try context.fetch(FetchDescriptor<LibraryPageEntry>(predicate: #Predicate { $0.itemID == itemID })) {
            context.delete(row)
            removed += 1
        }
        for row in try context.fetch(FetchDescriptor<TitleSignal>(predicate: #Predicate { $0.itemID == itemID })) {
            context.delete(row)
            removed += 1
        }
        return removed
    }

    func deleteDownloadRecord(id: UUID) throws {
        try withMutation(shared: true) { context in
            let descriptor = FetchDescriptor<DownloadRecord>(predicate: #Predicate { $0.id == id })
            for record in (try context.fetch(descriptor)) {
                context.delete(record)
            }
            try save(context: context)
        }
    }

    func deleteDownloadRecords(ids: [UUID]) throws {
        try withMutation(shared: true) { context in
            guard !ids.isEmpty else { return }
            let idSet = Set(ids)
            let descriptor = FetchDescriptor<DownloadRecord>()
            let records = (try context.fetch(descriptor))
            for record in records where idSet.contains(record.id) {
                context.delete(record)
            }
            try save(context: context)
        }
    }

    /// - Parameter notify: false for high-frequency, non-structural writes
    ///   (playback progress) that must not re-render every library view.
    ///   The next notifying save publishes them.
    private func save(context: ModelContext, notify: Bool = true) throws {
        try persistenceFault?(.mutationCommit)
        let changes = context === libraryContext ? Self.changes(in: context) : (gallery: false, other: false)
        let titles = savedTitles == nil || context !== libraryContext ? nil : TitleChanges(context)
        try context.save()
        if let titles, !titles.isEmpty { apply(titles) }
        if notify, context === downloadsContext { downloadsVersion &+= 1 }
        if notify, context === libraryContext, changes.other || !changes.gallery { version += 1 }
        if changes.gallery { galleryVersion &+= 1 }
    }

    /// The titles a context is about to save.
    private struct TitleChanges {
        let inserted: [StoredMediaItem]
        let changed: [ObjectIdentifier: StoredMediaItem]
        let deleted: Set<ObjectIdentifier>
        var isEmpty: Bool { inserted.isEmpty && changed.isEmpty && deleted.isEmpty }

        init(_ context: ModelContext) {
            func titles(_ models: [any PersistentModel]) -> [StoredMediaItem] { models.compactMap { $0 as? StoredMediaItem } }
            let new = titles(context.insertedModelsArray)
            let gone = Set(titles(context.deletedModelsArray).map(ObjectIdentifier.init))
            let settled = gone.union(new.map(ObjectIdentifier.init))
            inserted = new.filter { !gone.contains(ObjectIdentifier($0)) }
            changed = Dictionary(titles(context.changedModelsArray).map { (ObjectIdentifier($0), $0) }, uniquingKeysWith: { first, _ in first })
                .filter { !settled.contains($0.key) }
            deleted = gone
        }
    }

    /// Brings `savedTitles` up to what was just saved. Anything that doesn't
    /// match them exactly (an insert that replaced a row with its ID) has them
    /// read again instead.
    private func apply(_ changes: TitleChanges) {
        guard var titles = savedTitles else { return }
        savedTitles = nil
        var updated = 0
        for index in titles.indices {
            guard let item = changes.changed[ObjectIdentifier(titles[index].item)] else { continue }
            titles[index] = SavedTitle(item)
            updated += 1
        }
        let before = titles.count
        if !changes.deleted.isEmpty { titles.removeAll { changes.deleted.contains(ObjectIdentifier($0.item)) } }
        guard updated == changes.changed.count, before - titles.count == changes.deleted.count else { return }
        if !changes.inserted.isEmpty {
            let new = Set(changes.inserted.map(\.id))
            guard new.count == changes.inserted.count, !titles.contains(where: { new.contains($0.id) }) else { return }
            titles += changes.inserted.map(SavedTitle.init)
        }
        savedTitles = titles
    }

    /// Every title in `context`. For the open library they are read once and
    /// then kept: SwiftData builds each title anew on every read, which held
    /// the window up whenever a list was opened or changed. A context with
    /// unsaved changes is always read.
    private func titles(in context: ModelContext) throws -> [SavedTitle] {
        guard context === libraryContext, !context.hasChanges else {
            return try context.fetch(FetchDescriptor<StoredMediaItem>()).map(SavedTitle.init)
        }
        if let savedTitles { return savedTitles }
        let titles = try context.fetch(FetchDescriptor<StoredMediaItem>()).map(SavedTitle.init)
        savedTitles = titles
        return titles
    }

    /// The open library's titles, merged sources included.
    func titles() throws -> [SavedTitle] {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return try titles(in: context)
    }

    /// Whether a context's unsaved changes include gallery rows, and others.
    private static func changes(in context: ModelContext) -> (gallery: Bool, other: Bool) {
        var changes = (gallery: false, other: false)
        for model in context.insertedModelsArray + context.changedModelsArray + context.deletedModelsArray {
            if model is GalleryStill || model is GalleryBoard || model is GalleryBoardEntry { changes.gallery = true } else { changes.other = true }
        }
        return changes
    }

    /// Private cached contexts belong exclusively to this facade. Reusing
    /// them preserves playback batching; each synchronous mutation begins
    /// clean and rolls back only its own changes if a read or save fails.
    private func withMutation<T>(shared: Bool, _ body: (ModelContext) throws -> T) throws -> T {
        guard let context = shared ? sharedContext : context else { throw ImportError.storeUnavailable }
        return try withMutation(in: context, body)
    }

    private func withMutation<T>(in context: ModelContext, _ body: (ModelContext) throws -> T) throws -> T {
        // The restore replaces what this context has loaded; a write through
        // it now could resurrect or lose rows.
        guard !(isImporting && context === libraryContext) else { throw ImportError.restoreInProgress }
        guard !context.hasChanges else { throw ImportError.pendingChanges }
        do {
            try persistenceFault?(.mutationRead)
            let result = try body(context)
            // What a body leaves unsaved is dropped here: kept, it would make
            // every later write fail with `pendingChanges`.
            if context.hasChanges {
                context.rollback()
                savedTitles = nil
                DaemonLog.client("library.unsaved_rolled_back")
            }
            return result
        } catch {
            context.rollback()
            savedTitles = nil
            throw error
        }
    }

    /// Provider facts a saved title may have been filed without: the year,
    /// runtime, IMDb and TMDB IDs, and a series' first air date from its
    /// first listed episode. Returns whether anything changed.
    @discardableResult
    private func absorbMetadata(_ item: StoredMediaItem, from details: DetailsDto) -> Bool {
        var changed = false
        var identityChanged = false
        // A title saved before its provider showed a poster gets one now
        // (ADR-0025). A poster already kept is never replaced here.
        var artworkChanged = false
        if (item.posterURL ?? "").isEmpty, let poster = details.posterUrl, !poster.trimmingCharacters(in: .whitespaces).isEmpty {
            item.posterURL = poster
            artworkChanged = true
        }
        if (item.bannerURL ?? "").isEmpty, let banner = details.backgroundPosterUrl ?? details.posterUrl,
           !banner.trimmingCharacters(in: .whitespaces).isEmpty {
            item.bannerURL = banner
            artworkChanged = true
        }
        if artworkChanged {
            fillPageArtwork(of: item)
            changed = true
        }
        if let year = details.year, year > 0, TitleMetadata.plausible(year: year), item.releaseYear != year {
            item.releaseYear = year
            changed = true
            identityChanged = true
        }
        if item.runtimeMinutes == nil, let minutes = details.durationMinutes, (1..<1000).contains(minutes) {
            item.runtimeMinutes = minutes
            changed = true
        }
        let ids = TitleMetadata.externalIDs(from: details.syncIds)
        if item.imdbID == nil, let imdb = ids.imdb {
            item.imdbID = imdb
            changed = true
            identityChanged = true
        }
        if item.tmdbID == nil, let tmdb = ids.tmdb {
            item.tmdbID = tmdb
            changed = true
            identityChanged = true
        }
        if item.releaseDate == nil, details.isSeries,
           let aired = TitleMetadata.firstAired(details.episodes, year: item.releaseYear) {
            item.releaseDate = aired
            changed = true
        }
        // For recommendations only (ADR-0027): no screen shows them, so they
        // are saved without counting as a change.
        if let context = item.modelContext, recordFacts(details, itemID: item.id, in: context) != nil, item.factsAt == nil {
            item.factsAt = mutationClock()
        }
        // New facts can turn an earlier "no match" on TMDB into a match.
        if identityChanged, let context = item.modelContext, let row = try? facts(itemID: item.id, in: context),
           row.tmdbLogoPath == TitleLogos.noLogo { row.tmdbLogoPath = nil }
        if identityChanged, item.tmdbCheckedAt != nil, item.releaseDate == nil || item.runtimeMinutes == nil {
            item.tmdbCheckedAt = nil
        }
        return changed
    }

    /// Page cards keep their own copy of a title's artwork (ADR-0021). A
    /// poster or banner found after the title was put on a page fills the
    /// copies that have none, its merged sources' included. Runs in the item's own context, saved with it.
    private func fillPageArtwork(of item: StoredMediaItem) {
        guard let context = item.modelContext else { return }
        let id: String? = item.id
        var ids = [item.id]
        if let sources = try? context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.mergedIntoID == id })) {
            ids += sources.map(\.id)
        }
        let allIDs = ids
        guard let entries = try? context.fetch(FetchDescriptor<LibraryPageEntry>(predicate: #Predicate { allIDs.contains($0.itemID) }))
        else { return }
        for entry in entries {
            Self.fillMissingArtwork(of: entry, poster: item.posterURL, banner: item.bannerURL)
        }
    }

    /// Fills a page entry's empty poster or banner; true when one changed.
    @discardableResult
    static func fillMissingArtwork(of entry: LibraryPageEntry, poster: String?, banner: String?) -> Bool {
        var changed = false
        if (entry.posterURL ?? "").isEmpty, let poster, !poster.isEmpty {
            entry.posterURL = poster
            changed = true
        }
        if (entry.bannerURL ?? "").isEmpty, let banner, !banner.isEmpty {
            entry.bannerURL = banner
            changed = true
        }
        return changed
    }

    /// Page entries left blank before their titles' posters were found
    /// get them once, when the profile opens.
    private func repairPageArtworkLogged() {
        do {
            try withMutation(shared: false) { context in
                let blank = try context.fetch(FetchDescriptor<LibraryPageEntry>()).filter {
                    ($0.posterURL ?? "").isEmpty || ($0.bannerURL ?? "").isEmpty
                }
                guard !blank.isEmpty else { return }
                let ids = Array(Set(blank.map(\.itemID)))
                let rows = try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { ids.contains($0.id) }))
                let primaryIDs = Array(Set(rows.compactMap(\.mergedIntoID)))
                let primaries = try primaryIDs.isEmpty ? [] : context.fetch(FetchDescriptor<StoredMediaItem>(
                    predicate: #Predicate { primaryIDs.contains($0.id) }))
                let byID = Dictionary((rows + primaries).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                var filled = 0
                for entry in blank {
                    guard let row = byID[entry.itemID] else { continue }
                    let primary = row.mergedIntoID.flatMap { byID[$0] }
                    let poster = (row.posterURL ?? "").isEmpty ? primary?.posterURL : row.posterURL
                    let banner = (row.bannerURL ?? "").isEmpty ? primary?.bannerURL : row.bannerURL
                    if Self.fillMissingArtwork(of: entry, poster: poster, banner: banner) { filled += 1 }
                }
                guard filled > 0 else { return }
                try save(context: context)
                DaemonLog.client("store.page_artwork_filled", fields: ["count": String(filled)])
            }
        } catch {
            DaemonLog.client("store.page_artwork_failed", fields: ["error": error.localizedDescription])
        }
    }

    /// A full provider load reached this row: it has the provider's facts
    /// and leaves the background queue's provider step.
    private func markProviderMetadata(_ item: StoredMediaItem) {
        item.providerMetadataAt = mutationClock()
        item.factsAt = item.providerMetadataAt
        item.metadataFailures = 0
        item.metadataRetryAt = nil
    }

    /// A new library row for `details`, inserted, for the caller to finish and save.
    private func newItem(id: String, from details: DetailsDto, watchType: WatchType? = nil, isFavorite: Bool = false,
                         in context: ModelContext) -> StoredMediaItem {
        let item = StoredMediaItem(
            id: id,
            title: details.name,
            posterURL: details.posterUrl,
            bannerURL: details.backgroundPosterUrl ?? details.posterUrl,
            providerName: details.provider,
            providerID: details.providerId,
            providerURL: details.url,
            mediaType: details.type,
            watchType: watchType,
            isFavorite: isFavorite
        )
        context.insert(item)
        absorbMetadata(item, from: details)
        return item
    }

    private func mutationItem(id: String, in context: ModelContext) throws -> StoredMediaItem? {
        try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.id == id })).first
    }

    // MARK: Card actions (context menus on Home and Library)

    func setWatchType(_ type: WatchType, on item: StoredMediaItem) {
        perform { try upsertLibraryEntry(details: detailsPreview(for: item), watchType: type) }
    }

    func toggleFavorite(_ item: StoredMediaItem) {
        perform { try toggleFavorite(details: detailsPreview(for: item)) }
    }

    func removeFromLibrary(_ item: StoredMediaItem) {
        perform { try removeFromLibrary(details: detailsPreview(for: item)) }
    }

    /// UI actions have no throwing event-handler signature. Keep their
    /// failure visible and return whether the action actually committed.
    @discardableResult
    func perform(_ action: () throws -> Void) -> Bool {
        do {
            try action()
            return true
        } catch {
            AppState.shared.presentError("Couldn't save your changes: \(error.localizedDescription)")
            return false
        }
    }

    private func stamp(_ item: StoredMediaItem, _ field: ReferenceWritableKeyPath<StoredMediaItem, Date?>, at date: Date? = nil) {
        let now = date ?? mutationClock()
        // Millisecond backup precision must still distinguish consecutive edits
        // to one field, including when the wall clock moves backwards.
        let changed = min(Date.distantFuture, item[keyPath: field].map { max(now, $0.addingTimeInterval(0.001)) } ?? now)
        item[keyPath: field] = changed
        item.lastUpdated = max(item.lastUpdated, changed)
    }

    // MARK: - Library mutations

    func upsertLibraryEntry(details: DetailsDto, watchType: WatchType) throws {
        try withMutation(shared: false) { context in
            let id = try resolvedItemID(for: details, in: context)

            let descriptor = FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.id == id })
            let existing = (try context.fetch(descriptor)).first

            if let existing {
                bindLegacyOwner(existing, to: details)
                absorbMetadata(existing, from: details)
                let title = try titleEntry(existing, in: context)
                title.watchType = watchType
                stamp(title, \.watchTypeUpdatedAt)
                try autoMerge(title, in: context)
            } else {
                let item = newItem(id: id, from: details, watchType: watchType, in: context)
                stamp(item, \.watchTypeUpdatedAt)
                try autoMerge(item, in: context)
            }
            try save(context: context)
        }
    }

    func removeFromLibrary(details: DetailsDto) throws {
        try setWatchType(details: details, watchType: nil)
    }

    func setWatchType(details: DetailsDto, watchType: WatchType?) throws {
        try withMutation(shared: false) { context in
            let id = try resolvedItemID(for: details, in: context)
            let descriptor = FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.id == id })
            guard let existing = (try context.fetch(descriptor)).first else { return }
            bindLegacyOwner(existing, to: details)
            let title = try titleEntry(existing, in: context)
            title.watchType = watchType
            stamp(title, \.watchTypeUpdatedAt)
            // Keep the clear tombstone and independent notes/history/settings.
            try save(context: context)
        }
    }

    /// Context-menu "Mark as Watched": a film is over and moves to Completed;
    /// of a series only the episode in progress is, and its list stays (V-23).
    /// The pointer stays on that episode: Play goes on after it, in its edition.
    func markWatched(itemID: String) throws {
        try withMutation(shared: false) { context in
            guard let existing = try mutationItem(id: itemID, in: context) else { return }
            var row: EpisodeProgress?
            if let data = existing.lastEpisodeData, !data.isEmpty {
                let episode = EpisodeDto(data: data, name: nil, season: existing.lastSeason, episode: existing.lastEpisode, posterUrl: nil,
                                         description: nil, score: nil, date: nil, runTimeMinutes: nil, audio: existing.lastAudio)
                row = try episodeRow(itemID: existing.id, episode: episode, listed: [], in: context)
            } else {
                let title = try titleEntry(existing, in: context)
                title.watchType = .completed
                stamp(title, \.watchTypeUpdatedAt)
                if !Self.seriesMediaTypes.contains(existing.mediaType.lowercased()) { row = try movieRow(itemID: existing.id, in: context) }
            }
            row?.watched = true
            row?.updatedAt = mutationClock()
            existing.progressSeconds = 0
            stamp(existing, \.progressUpdatedAt)
            try save(context: context)
        }
    }

    func watchType(details: DetailsDto) throws -> WatchType? {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let id = try resolvedItemID(for: details, in: context)
        let descriptor = FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.id == id })
        guard let existing = (try context.fetch(descriptor)).first else { return nil }
        return try titleEntry(existing, in: context).watchType
    }

    /// Continue Watching + resume position bookkeeping during playback.
    /// Periodic in-playback writes pass `notifyObservers: false`; session
    /// boundaries (episode change, close) notify so Continue Watching refreshes.
    /// - Parameter finished: the episode or film is over although its position
    ///   may not say so (credits skipped): it is marked watched.
    func recordProgress(
        details: DetailsDto,
        episode: EpisodeDto?,
        progressSeconds: Double,
        totalDurationSeconds: Double,
        notifyObservers: Bool = true,
        finished: Bool = false,
    ) throws {
        guard let context else {
            // The owner cannot be written now. Keep the latest position for
            // it instead of dropping it, and report that it is not saved.
            let key = UnownedProgressKey(storeName: intendedProfileStoreName, item: Self.itemID(for: details), episode: episode?.data)
            unownedProgress[key] =
                UnownedProgress(details: details, episode: episode, position: progressSeconds, duration: totalDurationSeconds,
                                recordedAt: mutationClock(), order: .now,
                                finished: finished || (unownedProgress[key]?.finished ?? false))
            pendingProgressFailure = ImportError.storeUnavailable.localizedDescription
            persistProgressJournal()
            throw ImportError.storeUnavailable
        }
        let key = ProgressKey(owner: ObjectIdentifier(context), item: Self.itemID(for: details), episode: episode?.data)
        let pending = PendingProgress(context: context, details: details, episode: episode,
            position: progressSeconds, duration: totalDurationSeconds, recordedAt: mutationClock(), order: .now,
            notify: notifyObservers || (pendingProgress[key]?.notify ?? false),
            finished: finished || (pendingProgress[key]?.finished ?? false))
        pendingProgress[key] = pending
        // Kept, and saved as soon as the restore has finished.
        if isImporting { return }
        try flushOwnedProgress(notifyObservers: false)
    }

    /// Saves every retained playback position. Throws while any position is
    /// unsaved, including one waiting for the selected profile's store to
    /// open, so callers never treat the library as complete.
    func flushPendingProgress(notifyObservers: Bool = true) throws {
        try flushOwnedProgress(notifyObservers: notifyObservers)
        if context == nil, unownedProgress.keys.contains(where: { $0.storeName == intendedProfileStoreName }) {
            pendingProgressFailure = ImportError.storeUnavailable.localizedDescription
            throw ImportError.storeUnavailable
        }
    }

    /// The store that owns waiting positions has opened: they become ordinary
    /// retained writes for it, applied in the order they were played. A
    /// failure leaves them retained and visible like any other failed write.
    private func adoptUnownedProgress() {
        guard let context else { return }
        let owned = unownedProgress.filter { $0.key.storeName == activeProfileStoreName }
        guard !owned.isEmpty else { return }
        for (key, waiting) in owned {
            unownedProgress[key] = nil
            let pendingKey = ProgressKey(owner: ObjectIdentifier(context), item: key.item, episode: key.episode)
            pendingProgress[pendingKey] = PendingProgress(context: context, details: waiting.details, episode: waiting.episode,
                position: waiting.position, duration: waiting.duration, recordedAt: waiting.recordedAt, order: waiting.order, notify: true,
                finished: waiting.finished)
        }
        do { try flushOwnedProgress(notifyObservers: true) }
        catch { DaemonLog.client("store.progress_adoption_failed", fields: ["error": error.localizedDescription]) }
    }

    private func flushOwnedProgress(notifyObservers: Bool) throws {
        for (key, pending) in pendingProgress.sorted(by: { $0.value.order < $1.value.order }) {
            do {
                try commitProgress(pending, forceNotify: notifyObservers)
                pendingProgress[key] = nil
            } catch {
                pendingProgressFailure = error.localizedDescription
                persistProgressJournal()
                throw error
            }
        }
        pendingProgressFailure = nil
        if progressJournalOnDisk { persistProgressJournal() }
    }

    private typealias RetainedProgressKeys = (pending: [ProgressKey], unowned: [UnownedProgressKey])

    /// Unsaved positions of the open library that a clear covers. Asked for
    /// before the rows go, while an old title's own ID can still be found.
    private func retainedProgress(in context: ModelContext,
                                  where isCleared: (_ itemIDs: Set<String>, EpisodeDto?) -> Bool) -> RetainedProgressKeys {
        func itemIDs(_ key: String, _ details: DetailsDto) -> Set<String> {
            Set([key, try? resolvedItemID(for: details, in: context)].compactMap { $0 })
        }
        return (pendingProgress.filter { isCleared(itemIDs($0.key.item, $0.value.details), $0.value.episode) }.map(\.key),
                unownedProgress.filter { $0.key.storeName == activeProfileStoreName && isCleared(itemIDs($0.key.item, $0.value.details), $0.value.episode) }
                    .map(\.key))
    }

    /// Cleared history must not come back with a position that was still
    /// waiting to be saved. Only once the clear itself is saved.
    private func dropRetainedProgress(_ keys: RetainedProgressKeys) {
        guard !keys.pending.isEmpty || !keys.unowned.isEmpty else { return }
        for key in keys.pending { pendingProgress[key] = nil }
        for key in keys.unowned { unownedProgress[key] = nil }
        if pendingProgress.isEmpty { pendingProgressFailure = nil }
        persistProgressJournal()
    }

    // MARK: - Progress journal

    /// Positions left unsaved by a previous run wait for their own store,
    /// exactly like positions played while it could not be opened.
    private func loadProgressJournal() {
        guard let url = progressJournalURL, FileManager.default.fileExists(atPath: url.path) else { return }
        progressJournalOnDisk = true
        do {
            let entries = try JSONDecoder().decode([ProgressJournalEntry].self, from: Data(contentsOf: url))
            let base = ContinuousClock.now
            for (index, entry) in entries.sorted(by: { $0.recordedAt < $1.recordedAt }).enumerated() {
                unownedProgress[UnownedProgressKey(storeName: entry.storeName, item: Self.itemID(for: entry.details), episode: entry.episode?.data)] =
                    UnownedProgress(details: entry.details, episode: entry.episode, position: entry.position, duration: entry.duration,
                                    recordedAt: entry.recordedAt, order: base.advanced(by: .nanoseconds(index)),
                                    finished: entry.finished ?? false)
            }
            DaemonLog.client("store.progress_journal_loaded", fields: ["entries": "\(entries.count)"])
        } catch {
            // Never block launch on it; keep the file for inspection.
            DaemonLog.client("store.progress_journal_unreadable", fields: ["error": error.localizedDescription])
            progressJournalOnDisk = false
        }
    }

    /// Writes every unsaved position (or removes the journal when none is left).
    private func persistProgressJournal() {
        guard let url = progressJournalURL else { return }
        let waiting = unownedProgress.map { key, value in
            ProgressJournalEntry(storeName: key.storeName, details: value.details, episode: value.episode,
                                 position: value.position, duration: value.duration, recordedAt: value.recordedAt,
                                 finished: value.finished)
        }
        // Retained owned writes belong to the selected store: a profile switch
        // flushes them first and refuses to proceed while any fails.
        let retained = pendingProgress.values.map {
            ProgressJournalEntry(storeName: activeProfileStoreName, details: $0.details, episode: $0.episode,
                                 position: $0.position, duration: $0.duration, recordedAt: $0.recordedAt, finished: $0.finished)
        }
        let entries = waiting + retained
        do {
            if entries.isEmpty {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                progressJournalOnDisk = false
                return
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(entries).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            progressJournalOnDisk = true
        } catch {
            DaemonLog.client("store.progress_journal_failed", fields: ["error": error.localizedDescription])
        }
    }

    private func commitProgress(_ pending: PendingProgress, forceNotify: Bool) throws {
        let context = pending.context
        let details = pending.details
        let episode = pending.episode
        let progressSeconds = pending.position
        let totalDurationSeconds = pending.duration
        let notifyObservers = pending.notify || forceNotify
        let recordedAt = pending.recordedAt
        try withMutation(in: context) { context in
            let id = try resolvedItemID(for: details, in: context)

            let descriptor = FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.id == id })
            let existing = (try context.fetch(descriptor)).first

            if let existing {
                bindLegacyOwner(existing, to: details)
                absorbMetadata(existing, from: details)
                // 0 means the length is not yet known: keep what is stored for
                // the same episode, never another episode's length.
                let switched = episode.map { $0.data != existing.lastEpisodeData } ?? false
                if totalDurationSeconds > 0 || switched {
                    existing.totalDurationSeconds = totalDurationSeconds
                }
                // A finished play leaves Continue Watching wherever it
                // stopped; its history row keeps the real position.
                existing.progressSeconds = pending.finished ? existing.totalDurationSeconds : progressSeconds
                if let episode {
                    existing.lastEpisodeData = episode.data
                    existing.lastSeason = episode.season
                    existing.lastEpisode = episode.episode
                    existing.lastAudio = episode.audio
                }
                stamp(existing, \.progressUpdatedAt, at: recordedAt)
            } else {
                // Playback never files a title into the library: "Watching"
                // is a user-curated list, separate from Continue Watching
                // (matches Android's bookmarks vs. resume-watching split).
                let item = newItem(id: id, from: details, in: context)
                item.progressSeconds = pending.finished ? totalDurationSeconds : progressSeconds
                item.totalDurationSeconds = totalDurationSeconds
                item.lastUpdated = recordedAt
                item.progressUpdatedAt = recordedAt
                item.lastEpisodeData = episode?.data
                item.lastSeason = episode?.season
                item.lastEpisode = episode?.episode
                item.lastAudio = episode?.audio
            }
            var newlyWatched = Set<String>()
            if let episode, !episode.data.isEmpty {
                if try recordHistory(
                    row: try episodeRow(itemID: id, episode: episode, listed: details.episodes, in: context),
                    position: progressSeconds, duration: totalDurationSeconds, updatedAt: recordedAt, finished: pending.finished,
                ) { newlyWatched.insert(episode.data) }
            } else if episode == nil, !details.isSeries {
                if try recordHistory(
                    row: try movieRow(itemID: id, in: context),
                    position: progressSeconds, duration: totalDurationSeconds, updatedAt: recordedAt, finished: pending.finished,
                ) { newlyWatched.insert(EpisodeProgress.moviePlaybackData) }
            }
            var structural = existing == nil || !newlyWatched.isEmpty
            // The source last played fronts its title (ADR-0020).
            if let existing, existing.mergedIntoID != nil {
                try promote(existing, in: context)
                structural = true
            }
            if try applyLibraryAutoPromotion(item: existing, title: existing, details: details, episode: episode, position: progressSeconds, duration: totalDurationSeconds,
                                              newlyWatched: newlyWatched, in: context) {
                structural = true
            }
            // A new entry (or a watched/status transition) is structural — always notify.
            try save(context: context, notify: notifyObservers || structural)
        }
    }

    /// Lightweight DTO for context-menu operations on library entries
    /// (upsert/remove take DetailsDto).
    func detailsPreview(for item: StoredMediaItem) -> DetailsDto {
        var details = DetailsDto(
            provider: item.providerName,
            providerId: item.providerID,
            url: item.providerURL,
            name: item.title,
            type: item.mediaType,
            posterUrl: item.posterURL,
            backgroundPosterUrl: item.bannerURL
        )
        details.localDownloadID = item.downloadRecordID
        return details
    }

    /// The same from the values the library keeps, without reading the row.
    func detailsPreview(for title: SavedTitle) -> DetailsDto {
        var details = DetailsDto(
            provider: title.providerName,
            providerId: title.providerID,
            url: title.providerURL,
            name: title.title,
            type: title.mediaType,
            posterUrl: title.posterURL,
            backgroundPosterUrl: title.bannerURL
        )
        details.localDownloadID = title.mediaType == "Download" ? LibraryIdentity.downloadID(from: title.id) : nil
        return details
    }

    /// Minimal details for filing a search/browse result into the library
    /// without loading its page first.
    func detailsPreview(for result: SearchResultDto) -> DetailsDto {
        DetailsDto(
            provider: result.provider,
            providerId: result.providerId,
            url: result.url,
            name: result.name,
            type: result.type,
            posterUrl: result.posterUrl,
            year: result.year,
            score: result.score
        )
    }

    func resumeItem(for details: DetailsDto) throws -> StoredMediaItem? {
        if PlaybackKind.catalogue(details.type) == .live { return nil }
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let id = try resolvedItemID(for: details, in: context)
        let descriptor = FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.id == id })
        return (try context.fetch(descriptor)).first
    }

    // MARK: - Library queries

    /// All entries regardless of status, newest first ("Recently Added", "All").
    func allEntries() throws -> [StoredMediaItem] {
        try items(withWatchType: nil)
    }

    /// `watchType == nil` means "All": every entry with an explicit status.
    /// A source merged into another title (ADR-0020) is shown through its
    /// primary, never as a card of its own.
    func items(withWatchType watchType: WatchType?) throws -> [StoredMediaItem] {
        try titles(withWatchType: watchType).map(\.item)
    }

    func titles(withWatchType watchType: WatchType?) throws -> [SavedTitle] {
        try titles().filter { title in
            title.mergedIntoID == nil && (watchType.map { $0.rawValue == title.watchTypeRaw } ?? (title.watchTypeRaw != -1))
        }.latestFirst()
    }

    /// Tally for sidebar badges. Counted in the store (six COUNT queries):
    /// materializing every title to count it took ~0.4 s at 10,000 titles on
    /// every sidebar render, measured in LargeLibraryMeasurementTests.
    struct LibraryCounts {
        var watching = 0
        var planToWatch = 0
        var completed = 0
        var onHold = 0
        var dropped = 0
        var favorites = 0
    }

    func counts() throws -> LibraryCounts {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        func count(_ type: WatchType) throws -> Int {
            let raw = type.rawValue
            return try context.fetchCount(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.watchTypeRaw == raw && $0.mergedIntoID == nil }))
        }
        // Badges count distinct titles, as the lists show them.
        return LibraryCounts(
            watching: try count(.watching), planToWatch: try count(.planToWatch), completed: try count(.completed),
            onHold: try count(.onHold), dropped: try count(.dropped),
            favorites: try context.fetchCount(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.isFavorite && $0.mergedIntoID == nil })),
        )
    }

    var favorites: [StoredMediaItem] {
        get throws { try favoriteTitles.map(\.item) }
    }

    var favoriteTitles: [SavedTitle] {
        get throws { try titles().filter { $0.isFavorite && $0.mergedIntoID == nil }.latestFirst() }
    }

    func isFavorite(details: DetailsDto) throws -> Bool {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let id = try resolvedItemID(for: details, in: context)
        let descriptor = FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.id == id })
        guard let existing = (try context.fetch(descriptor)).first else { return false }
        return try titleEntry(existing, in: context).isFavorite
    }

    func toggleFavorite(details: DetailsDto) throws {
        try changeFavorite(details: details, to: nil)
    }

    /// Makes the title a favorite, or not. A title already so is left alone,
    /// and one that isn't here gets no row just to say it is no favorite.
    func setFavorite(details: DetailsDto, isFavorite: Bool) throws {
        try changeFavorite(details: details, to: isFavorite)
    }

    /// - Parameter wanted: the new state; nil switches it.
    private func changeFavorite(details: DetailsDto, to wanted: Bool?) throws {
        try withMutation(shared: false) { context in
            let id = try resolvedItemID(for: details, in: context)
            let descriptor = FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.id == id })
            let existing = (try context.fetch(descriptor)).first

            if let existing {
                let title = try titleEntry(existing, in: context)
                let isFavorite = wanted ?? !title.isFavorite
                guard isFavorite != title.isFavorite else { return }
                bindLegacyOwner(existing, to: details)
                absorbMetadata(existing, from: details)
                title.isFavorite = isFavorite
                stamp(title, \.favoriteUpdatedAt)
                try autoMerge(title, in: context)
            } else {
                guard wanted != false else { return }
                let item = newItem(id: id, from: details, isFavorite: true, in: context)
                stamp(item, \.favoriteUpdatedAt)
                try autoMerge(item, in: context)
            }
            try save(context: context)
        }
    }

    /// Titles with real resume positions. A title whose duration is unknown
    /// (total == 0) stays eligible — it can never reach a fraction threshold.
    var continueWatching: [StoredMediaItem] {
        get throws { try titles().filter(\.isInProgress).latestFirst().map(\.item) }
    }

    /// Whether Continue Watching lists the title.
    nonisolated static func isInProgress(_ item: StoredMediaItem) -> Bool {
        guard item.progressSeconds > 10, PlaybackKind.catalogue(item.mediaType) != .live else { return false }
        // A merged source's title is resumed through its primary (ADR-0020).
        guard item.mergedIntoID == nil else { return false }
        guard item.totalDurationSeconds > 0 else { return true }
        return !WatchProgressPolicy.isWatched(position: item.progressSeconds, duration: item.totalDurationSeconds)
    }

    func removeProgress(id: String) throws {
        try withMutation(shared: false) { context in
            let descriptor = FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.id == id })
            for item in (try context.fetch(descriptor)) {
                item.progressSeconds = 0
            }
            try save(context: context)
        }
    }

    /// Captured on the click's actor turn, before a task can be delayed by a
    /// profile switch. Never retain a SwiftData object across the request.
    struct ResumeRequest: Equatable {
        let owner: ProfileOperationContext
        let itemID: String
        let title: String
        let mediaType: String
        let provider: String
        let url: String
        let episodeData: String?
        let season: Int?
        let episode: Int?
        let audio: String?
        let position: Double
        let updatedAt: Date?
    }

    @ObservationIgnored private var resumeTasks: [UUID: Task<Void, Never>] = [:]

    func cancelProfileOperations() {
        resumeTasks.values.forEach { $0.cancel() }
    }

    func resumeRequest(for item: StoredMediaItem) throws -> ResumeRequest {
        let owner = try captureProfileOperation()
        guard item.modelContext === context else { throw CancellationError() }
        return ResumeRequest(owner: owner, itemID: item.id, title: item.title, mediaType: item.mediaType, provider: item.providerKey,
            url: item.providerURL, episodeData: item.lastEpisodeData, season: item.lastSeason,
            episode: item.lastEpisode, audio: item.lastAudio, position: item.progressSeconds, updatedAt: item.progressUpdatedAt)
    }

    /// Application-owned requests also cover Dock, menu-bar and Shortcut entry
    /// points. Locking/switching cancels them; ownership fences late responses.
    func startResume(item: StoredMediaItem, appState: AppState) {
        guard !AppLock.shared.isLocked else { return }
        let request: ResumeRequest
        do { request = try resumeRequest(for: item) }
        catch is CancellationError { return }
        catch { appState.presentError("Couldn't resume: \(error.localizedDescription)"); return }
        let local = request.mediaType == "Download"
        let page = DetailCoordinate.libraryItem(id: item.id, provider: item.providerName, providerID: item.providerID, url: item.providerURL)
        startPlay(request.title, needsEngine: !local, appState: appState) { [weak self] start in
            var data = request.episodeData
            // The library doesn't keep a film's data; the page it was opened on last does.
            if !local, data == nil { data = await appState.savedDetails(for: page)?.movieData }
            guard let self, start.isCurrent() else { return }
            let search = local ? nil : TitleWarmup.shared.startSearch(provider: request.provider, detailsURL: request.url, data: data)
            defer { TitleWarmup.shared.end(search) }
            await self.resume(request: request, isAuthorized: start.isCurrent,
                loadDetails: { provider, url in
                    let details = try await DaemonClient.shared.details(provider: provider, url: url)
                    TitleWarmup.shared.pageLoaded(search, details: details)
                    return details
                }, play: start.play, reportError: start.report)
        }
    }

    /// What a press that opened the player's window goes on with.
    private struct PlayStart {
        /// The window is still open, the app unlocked and the engine the same.
        let isCurrent: @MainActor () -> Bool
        let play: @MainActor (DetailsDto, EpisodeDto?, Double?) async -> Void
        let report: @MainActor (String) -> Void
    }

    /// Opens the player at once; `run` finds what to play behind its spinner,
    /// once the engine is ready. Locking, switching profile, an engine restart
    /// or closing the window ends it.
    private func startPlay(_ title: String, needsEngine: Bool, appState: AppState, _ run: @escaping @MainActor (PlayStart) async -> Void) {
        let lock = AppLock.shared.generation
        let id = UUID()
        let pending = appState.player.beginPending(title: title)
        resumeTasks[id] = Task { [weak self] in
            defer { self?.resumeTasks.removeValue(forKey: id) }
            // No-op once `play()` took over; otherwise the spinner would stay.
            defer { if let pending { appState.player.endPending(pending) } }
            let report: @MainActor (String) -> Void = {
                // Close first: the alert must not sit behind a spinner window.
                if let pending { appState.player.endPending(pending) }
                appState.presentError($0)
            }
            let isOpen: @MainActor () -> Bool = {
                !Task.isCancelled && !AppLock.shared.isLocked && AppLock.shared.generation == lock
                    && (pending.map { appState.player.isPending($0) } ?? true)
            }
            if needsEngine {
                do { try await appState.waitForUsableEngine() } catch {
                    if isOpen(), !(error is CancellationError) { report("Couldn't play \(title): \(error.localizedDescription)") }
                    return
                }
            }
            let engine = appState.connection.generation
            let isCurrent: @MainActor () -> Bool = {
                isOpen() && (!needsEngine || appState.isEngineBootstrapped && appState.connection.generation == engine)
            }
            guard isCurrent() else { return }
            await run(PlayStart(isCurrent: isCurrent, play: { details, episode, position in
                await appState.player.play(details: details, episode: episode, resumeAt: position, preferences: UserPreferences.shared,
                                           localMediaURL: details.type == "Download" ? URL(fileURLWithPath: details.url) : nil)
            }, report: report))
        }
    }

    func resume(request: ResumeRequest, isAuthorized: @escaping @MainActor () -> Bool,
                loadDetails: @MainActor (String, String) async throws -> DetailsDto,
                play: @MainActor (DetailsDto, EpisodeDto?, Double?) async -> Void,
                reportError: @MainActor (String) -> Void) async {
        let current = { !Task.isCancelled && self.owns(request.owner) && isAuthorized() }
        guard current() else { return }
        do {
            let details: DetailsDto
            if request.mediaType == "Download" {
                details = try localResumeDetails(for: request)
            } else {
                details = try await loadDetails(request.provider, request.url)
                // Provider output cannot acquire the application's local-file
                // privilege merely by claiming to be a downloaded title.
                guard details.type != "Download", details.localDownloadID == nil else {
                    throw ResumeError.invalidRemoteDetails
                }
            }
            guard current() else { return }
            // A privacy clear, deletion, or a newer playback intent while details
            // were loading cannot restore the old resume position.
            guard let item = try item(id: request.itemID), try resumeRequest(for: item) == request else { return }
            let episode: EpisodeDto?
            if request.mediaType == "Download" {
                episode = nil
            } else if !details.episodes.isEmpty || request.episodeData != nil
                || Self.seriesMediaTypes.contains(request.mediaType.lowercased()) {
                episode = try Self.resumeEpisode(in: details, data: request.episodeData,
                    season: request.season, episode: request.episode, audio: request.audio)
            } else { episode = nil }
            guard current() else { return }
            await play(details, episode, request.position > 5 ? request.position : nil)
        } catch {
            guard current(), !(error is CancellationError) else { return }
            reportError("Couldn't resume \(request.title): \(error.localizedDescription)")
        }
    }

    private func localResumeDetails(for request: ResumeRequest) throws -> DetailsDto {
        guard let id = LibraryIdentity.downloadID(from: request.itemID),
              request.url.hasPrefix("/"),
              let record = try downloadRecord(id: id), record.statusRaw == 4,
              record.destinationPath == request.url,
              let item = try item(id: request.itemID), try resumeRequest(for: item) == request else {
            throw ResumeError.downloadUnavailable
        }
        let url = URL(fileURLWithPath: record.destinationPath)
        guard FileManager.default.isReadableFile(atPath: url.path),
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ResumeError.downloadUnavailable
        }
        return detailsPreview(for: item)
    }

    enum ResumeError: LocalizedError {
        case episodeUnavailable, downloadUnavailable, invalidRemoteDetails
        var errorDescription: String? {
            switch self {
            case .episodeUnavailable:
                return "The saved episode is unavailable or ambiguous. Open the title to choose an episode."
            case .downloadUnavailable:
                return "The completed download is unavailable or no longer matches this title. Open Downloads to locate it."
            case .invalidRemoteDetails:
                return "The provider returned an unsupported title type. Reload the title to try again."
            }
        }
    }

    /// Exact stream identity wins over coordinates. The coordinate fallback
    /// requires both values, the saved edition when one is known, and one
    /// candidate; nils or sub/dub ambiguity cannot select an unrelated episode
    /// or enter movie playback.
    static func resumeEpisode(in details: DetailsDto, data: String?, season: Int?, episode: Int?, audio: String? = nil) throws -> EpisodeDto {
        if let data, !data.isEmpty, let exact = details.episodes.first(where: { $0.data == data }) { return exact }
        if let season, let episode {
            var candidates = details.episodes.filter { $0.season == season && $0.episode == episode }
            if let audio { candidates = candidates.filter { $0.audio == audio } }
            if candidates.count == 1, let candidate = candidates.first { return candidate }
        }
        throw ResumeError.episodeUnavailable
    }

    // MARK: - Per-episode history

    /// A live channel has a visit, not a resumable movie position. Reuse the
    /// existing title-backed history identity so portable backups and old
    /// stores need no new schema or history kind.
    func recordLiveVisit(details: DetailsDto, owner: ProfileOperationContext) throws {
        guard owns(owner), PlaybackKind.catalogue(details.type) == .live else { return }
        try withMutation(shared: false) { context in
            let item = try ensureItem(for: details, in: context)
            let now = mutationClock()
            item.lastUpdated = now
            Self.clearResumePointer(item)
            let row = try movieRow(itemID: item.id, in: context)
            row.positionSeconds = 0
            row.durationSeconds = 0
            row.watched = false
            row.updatedAt = now
            try save(context: context)
        }
    }

    /// Updates a history row. Returns true when this write made it watched (a
    /// structural change views must see).
    private func recordHistory(row: EpisodeProgress, position: Double, duration: Double, updatedAt: Date, finished: Bool) throws -> Bool {
        let wasWatched = row.watched
        row.positionSeconds = position
        if duration > 0 { row.durationSeconds = duration }
        // Watched is sticky during playback: scrubbing back to re-watch a
        // scene must not un-tick the episode. Only an explicit "Mark as
        // Unwatched" clears it.
        if !row.watched, finished || WatchProgressPolicy.isWatched(position: position, duration: row.durationSeconds) {
            row.watched = true
        }
        row.updatedAt = updatedAt
        return row.watched != wasWatched
    }

    /// - Parameter listed: the title's episodes as its provider lists them now.
    private func episodeRow(itemID: String, episode: EpisodeDto, listed: [EpisodeDto], in context: ModelContext) throws -> EpisodeProgress {
        let key = EpisodeProgress.key(itemID: itemID, episodeData: episode.data)
        var rows = try context.fetch(FetchDescriptor<EpisodeProgress>(predicate: #Predicate { $0.id == key }))
        let (season, number) = (episode.season, episode.episode)
        if season != nil, number != nil {
            let index = EpisodeHistory.Index(listed)
            rows += try context.fetch(FetchDescriptor<EpisodeProgress>(predicate: #Predicate {
                $0.itemID == itemID && $0.season == season && $0.episode == number
            })).filter { $0.id != key && index.data(of: $0) == episode.data }
        }
        if let existing = unify(rows, as: episode, in: context) { return existing }
        let row = EpisodeProgress(itemID: itemID, episodeData: episode.data, season: episode.season, episode: episode.episode, audio: episode.audio)
        context.insert(row)
        return row
    }

    /// One row for the episode out of those its provider's older data left
    /// behind, kept under the data it has now. Nil when there is none.
    private func unify(_ rows: [EpisodeProgress], as episode: EpisodeDto, in context: ModelContext) -> EpisodeProgress? {
        guard let kept = rows.first(where: { $0.episodeData == episode.data }) ?? rows.max(by: { $0.updatedAt < $1.updatedAt }) else { return nil }
        for row in rows where row !== kept {
            Self.foldProgress(row, into: kept)
            context.delete(row)
        }
        if kept.episodeData != episode.data {
            kept.episodeData = episode.data
            kept.id = EpisodeProgress.key(itemID: kept.itemID, episodeData: episode.data)
        }
        kept.audio = kept.audio ?? episode.audio
        return kept
    }

    private func movieRow(itemID: String, in context: ModelContext) throws -> EpisodeProgress {
        let key = EpisodeProgress.key(itemID: itemID, episodeData: EpisodeProgress.moviePlaybackData)
        if let existing = try context.fetch(FetchDescriptor<EpisodeProgress>(predicate: #Predicate { $0.id == key })).first {
            return existing
        }
        let row = EpisodeProgress(movieItemID: itemID)
        context.insert(row)
        return row
    }

    /// Library bookkeeping Android users expect: starting a Plan-to-Watch
    /// title moves it to Watching; finishing the last unwatched episode (or a
    /// movie) moves a library entry to Completed. Specials don't count, a
    /// rewatch of a finished show changes nothing, and a show its provider
    /// says goes on stays where it is, so it is still checked for new
    /// episodes. Only titles the user filed into the library are touched.
    /// Returns true when the status changed.
    /// - Parameters:
    ///   - item: the source that was watched, which holds the history.
    ///   - title: the row that holds its status: the same one, or the title it
    ///     was merged into.
    ///   - newlyWatched: `episodeData` of the history rows this write turned
    ///     from unwatched to watched.
    private func applyLibraryAutoPromotion(
        item: StoredMediaItem?,
        title: StoredMediaItem?,
        details: DetailsDto,
        episode: EpisodeDto?,
        position: Double,
        duration: Double,
        newlyWatched: Set<String>,
        in context: ModelContext,
    ) throws -> Bool {
        guard let item, let title, let current = title.watchType, autoUpdateLibraryStatus else { return false }

        let finished: Bool
        if details.isSeries {
            let regular = PlaybackSequence.regularEpisodes(details.episodes.filter { $0.audio == episode?.audio })
            let goesOn = details.showStatus?.lowercased() == "ongoing" || details.nextAiring != nil
            if !goesOn, regular.contains(where: { newlyWatched.contains($0.data) }) {
                let progress = try episodeProgress(itemID: item.id, episodes: details.episodes, in: context)
                finished = regular.allSatisfy { progress[$0.data]?.watched == true }
            } else {
                finished = false
            }
        } else {
            finished = WatchProgressPolicy.isWatched(position: position, duration: duration)
                || newlyWatched.contains(EpisodeProgress.moviePlaybackData)
        }

        if finished, current != .completed {
            title.watchType = .completed
            stamp(title, \.watchTypeUpdatedAt)
            return true
        }
        if current == .planToWatch, position >= WatchProgressPolicy.minimumResumeSeconds {
            title.watchType = .watching
            stamp(title, \.watchTypeUpdatedAt)
            return true
        }
        return false
    }

    /// Settings ▸ Library "Update status automatically". Read through the
    /// shared preferences; tests flip it on the store directly.
    var autoUpdateLibraryStatusOverride: Bool?
    private var autoUpdateLibraryStatus: Bool {
        autoUpdateLibraryStatusOverride ?? UserPreferences.shared.autoUpdateLibraryStatus
    }

    /// One fetch per detail page, keyed by `EpisodeDto.data`.
    /// - Parameter episodes: the episodes the provider lists now. Those saved
    ///   under older data, or played at another source of the title, are then
    ///   found by season and number (`EpisodeHistory`).
    func episodeProgress(itemID: String, episodes: [EpisodeDto] = []) throws -> [String: EpisodeProgressSnapshot] {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return try episodeProgress(itemID: itemID, episodes: episodes, in: context)
    }

    private func episodeProgress(itemID: String, episodes: [EpisodeDto], in context: ModelContext) throws -> [String: EpisodeProgressSnapshot] {
        let index = EpisodeHistory.Index(episodes)
        var rows: [String: [EpisodeProgress]] = [:]
        for row in try context.fetch(FetchDescriptor<EpisodeProgress>(predicate: #Predicate { $0.itemID == itemID })) {
            rows[index.data(of: row) ?? row.episodeData, default: []].append(row)
        }
        if !episodes.isEmpty {
            for row in try otherSourceRows(itemID: itemID, in: context) {
                if let data = index.data(of: row) { rows[data, default: []].append(row) }
            }
        }
        var progress: [String: EpisodeProgressSnapshot] = [:]
        for (data, found) in rows { progress[data] = EpisodeHistory.combined(found, as: data) }
        return progress
    }

    /// The history of the title's other sources (ADR-0020).
    private func otherSourceRows(itemID: String, in context: ModelContext) throws -> [EpisodeProgress] {
        let others = try sourceIDs(itemID: itemID, in: context).filter { $0 != itemID }
        guard !others.isEmpty else { return [] }
        return try context.fetch(FetchDescriptor<EpisodeProgress>(predicate: #Predicate { others.contains($0.itemID) }))
    }

    func episodeProgress(details: DetailsDto) throws -> [String: EpisodeProgressSnapshot] {
        try episodeProgress(itemID: persistedItemID(for: details), episodes: details.episodes)
    }

    /// Explicit watched/unwatched marking (episode context menu, season menu,
    /// "Mark All Previous"). Unwatching also clears the position so the
    /// episode starts from the beginning next time.
    func setEpisodesWatched(details: DetailsDto, episodes: [EpisodeDto], watched: Bool) throws {
        try withMutation(shared: false) { context in
            guard !episodes.isEmpty else { return }
            let item = try ensureItem(for: details, in: context)
            // One fetch for the title's rows, not one per episode
            // ("mark season watched" on 1 000-episode shows).
            let itemID = item.id
            let existing = (try context.fetch(FetchDescriptor<EpisodeProgress>(predicate: #Predicate { $0.itemID == itemID })))
            let index = EpisodeHistory.Index(details.episodes.isEmpty ? episodes : details.episodes)
            var rows = Dictionary(grouping: existing) { index.data(of: $0) ?? $0.episodeData }
            var newlyWatched = Set<String>()
            for episode in episodes where !episode.data.isEmpty {
                let row = unify(rows[episode.data] ?? [], as: episode, in: context) ?? {
                    let created = EpisodeProgress(itemID: itemID, episodeData: episode.data, season: episode.season, episode: episode.episode, audio: episode.audio)
                    context.insert(created)
                    return created
                }()
                rows[episode.data] = [row]
                if watched, !row.watched { newlyWatched.insert(episode.data) }
                row.watched = watched
                if !watched { row.positionSeconds = 0 }
                row.updatedAt = Date()
            }
            // The page shows what was watched at any source, so the mark goes
            // everywhere it shows.
            if !watched {
                let unwatched = Set(episodes.map(\.data))
                for row in try otherSourceRows(itemID: itemID, in: context) where index.data(of: row).map(unwatched.contains) == true {
                    row.watched = false
                    row.positionSeconds = 0
                    row.updatedAt = Date()
                }
            }
            // The title-level resume pointer must not keep offering a position in
            // an episode the user just declared watched.
            let pointer = index.data(of: item.lastEpisodeData, season: item.lastSeason, episode: item.lastEpisode, audio: item.lastAudio)
                ?? item.lastEpisodeData
            if watched, let pointer, episodes.contains(where: { $0.data == pointer }) {
                item.progressSeconds = 0
                stamp(item, \.progressUpdatedAt)
            }
            _ = try applyLibraryAutoPromotion(item: item, title: try titleEntry(item, in: context), details: details, episode: episodes.last, position: 0, duration: 0,
                                               newlyWatched: newlyWatched, in: context)
            item.lastUpdated = max(item.lastUpdated, mutationClock())
            try save(context: context)
        }
    }

    /// Marks every episode before `episode` (in the given playback order) watched.
    func markPreviousWatched(details: DetailsDto, orderedEpisodes: [EpisodeDto], upTo episode: EpisodeDto, inclusive: Bool = false) throws {
        guard let index = orderedEpisodes.firstIndex(of: episode) else { return }
        let end = inclusive ? index + 1 : index
        guard end > 0 else { return }
        try setEpisodesWatched(details: details, episodes: Array(orderedEpisodes[..<end]), watched: true)
    }

    /// Whether a title holds anything besides its history, so clearing the
    /// history must leave its row: the user's own data, a chosen poster, the
    /// link to its other sources, or a place on a page.
    private func retainsIndependentUserData(_ item: StoredMediaItem, in context: ModelContext) throws -> Bool {
        if try hasIndependentUserData(item, in: context) { return true }
        let id = item.id
        return try context.fetchCount(FetchDescriptor<LibraryPageEntry>(predicate: #Predicate { $0.itemID == id })) > 0
    }

    /// The same without the pages.
    private func hasIndependentUserData(_ item: StoredMediaItem, in context: ModelContext) throws -> Bool {
        if item.watchType != nil || item.isFavorite || item.userNote != nil || item.userRating > 0 || item.mediaType == "Download"
            || !item.sceneNotesData.isEmpty || item.customPosterRef != nil || item.mergedIntoID != nil
            || item.noteUpdatedAt != nil || item.ratingUpdatedAt != nil || item.favoriteUpdatedAt != nil || item.watchTypeUpdatedAt != nil { return true }
        let id = item.id
        if try context.fetchCount(FetchDescriptor<TitlePlaybackPrefs>(predicate: #Predicate { $0.itemID == id })) > 0 { return true }
        return try context.fetchCount(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.mergedIntoID == id })) > 0
    }

    private static func clearResumePointer(_ item: StoredMediaItem) {
        item.lastEpisodeData = nil
        item.lastSeason = nil
        item.lastEpisode = nil
        item.lastAudio = nil
        item.progressSeconds = 0
        item.totalDurationSeconds = 0
    }

    /// Clears every episode's history and the title's resume position, at
    /// each of its sources: its page shows them together.
    func clearWatchHistory(itemID: String) throws {
        let waiting = try withMutation(shared: false) { context -> RetainedProgressKeys in
            let ids = try sourceIDs(itemID: itemID, in: context)
            let waiting = retainedProgress(in: context) { itemIDs, _ in !itemIDs.isDisjoint(with: ids) }
            for row in try context.fetch(FetchDescriptor<EpisodeProgress>(predicate: #Predicate { ids.contains($0.itemID) })) {
                context.delete(row)
            }
            for item in try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { ids.contains($0.id) })) {
                Self.clearResumePointer(item)
                if try !retainsIndependentUserData(item, in: context) { context.delete(item) }
                else { stamp(item, \.progressUpdatedAt) }
            }
            for id in ids { try forgetVisits(itemID: id, in: context) }
            try save(context: context)
            return waiting
        }
        dropRetainedProgress(waiting)
    }

    /// Chronological history (most recent first) for the History view, each
    /// episode of a title once.
    func watchHistory(limit: Int = 500) throws -> [EpisodeProgress] {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let liveIDs = try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate {
            $0.mediaType == "Live" || $0.mediaType == "LiveStream" || $0.mediaType == "live" || $0.mediaType == "livestream"
        })).map(\.id)
        var descriptor = FetchDescriptor<EpisodeProgress>(
            predicate: #Predicate { $0.positionSeconds > 0 || $0.watched || liveIDs.contains($0.itemID) },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)],
        )
        descriptor.fetchLimit = limit
        return EpisodeHistory.withoutTwins(try context.fetch(descriptor))
    }

    func item(id: String) throws -> StoredMediaItem? {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        if let current = try mutationItem(id: id, in: context) { return current }
        let migrationName = "provider-identity-v2"
        if let marker = try context.fetch(FetchDescriptor<LibraryMigrationRecord>(predicate: #Predicate { $0.name == migrationName })).first,
           !marker.keyMappingData.isEmpty,
           let target = try JSONDecoder().decode([String: String].self, from: marker.keyMappingData)[id],
           let current = try mutationItem(id: target, in: context) { return current }
        let matches = try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.legacyItemID == id }))
        guard matches.count <= 1 else { throw ImportError.identityConflict("This legacy link has more than one owner.") }
        return matches.first
    }

    /// Removes one history row. When it is the title's current resume pointer,
    /// the pointer moves to the latest remaining row or clears in the same
    /// transaction; a newer different episode's pointer is left alone.
    func deleteHistoryEntry(id: String) throws {
        let waiting = try withMutation(shared: false) { context -> RetainedProgressKeys in
            guard let row = try context.fetch(FetchDescriptor<EpisodeProgress>(predicate: #Predicate { $0.id == id })).first else { return ([], []) }
            let itemID = row.itemID
            let wasMovie = row.isMovie
            let data = row.episodeData
            let (season, number, audio) = (row.season, row.episode, row.audio)
            // The same episode under its provider's older data goes too: the
            // list shows both as this one entry.
            func isSameEpisode(_ other: String?, _ otherSeason: Int?, _ otherNumber: Int?, _ otherAudio: String?) -> Bool {
                other == data || season != nil && number != nil && otherSeason == season && otherNumber == number
                    && EpisodeHistory.isSameEdition(otherAudio, audio)
            }
            let waiting = retainedProgress(in: context) { itemIDs, episode in
                itemIDs.contains(itemID) && (wasMovie ? episode == nil
                    : episode.map { isSameEpisode($0.data, $0.season, $0.episode, $0.audio) } == true)
            }
            var deleted: Set<String> = [id]
            if !wasMovie, season != nil, number != nil {
                for twin in try context.fetch(FetchDescriptor<EpisodeProgress>(predicate: #Predicate {
                    $0.itemID == itemID && $0.season == season && $0.episode == number
                })) where twin.id != id && !twin.isMovie && EpisodeHistory.isSameEdition(twin.audio, audio) {
                    deleted.insert(twin.id)
                    context.delete(twin)
                }
            }
            context.delete(row)
            if let item = try mutationItem(id: itemID, in: context),
               wasMovie ? (item.lastEpisodeData ?? "").isEmpty
                   : isSameEpisode(item.lastEpisodeData, item.lastSeason, item.lastEpisode, item.lastAudio) {
                let remaining = try context.fetch(FetchDescriptor<EpisodeProgress>(
                    predicate: #Predicate { $0.itemID == itemID },
                    sortBy: [SortDescriptor(\.updatedAt, order: .reverse)],
                )).first { !deleted.contains($0.id) && ($0.positionSeconds > 0 || $0.watched) }
                item.lastEpisodeData = remaining.flatMap { $0.isMovie ? nil : $0.episodeData }
                item.lastSeason = remaining?.season
                item.lastEpisode = remaining?.episode
                item.lastAudio = remaining?.audio
                item.progressSeconds = remaining.map { $0.watched ? 0 : $0.positionSeconds } ?? 0
                item.totalDurationSeconds = remaining?.durationSeconds ?? 0
                if remaining == nil, try !retainsIndependentUserData(item, in: context) {
                    context.delete(item)
                    // Taken out of the history, it must not come back as a suggestion.
                    try forgetVisits(itemID: itemID, in: context)
                } else { stamp(item, \.progressUpdatedAt) }
            }
            try save(context: context)
            return waiting
        }
        dropRetainedProgress(waiting)
    }

    /// Wipes all episode history and every resume position (Settings ▸ Privacy),
    /// with the record of which title pages were opened and the subtitles fetched.
    func clearAllWatchHistory() throws {
        let waiting = try withMutation(shared: false) { context -> RetainedProgressKeys in
            let waiting = retainedProgress(in: context) { _, _ in true }
            for row in try context.fetch(FetchDescriptor<EpisodeProgress>()) { context.delete(row) }
            for item in (try context.fetch(FetchDescriptor<StoredMediaItem>())) {
                Self.clearResumePointer(item)
                if try !retainsIndependentUserData(item, in: context) { context.delete(item) }
                else { stamp(item, \.progressUpdatedAt) }
            }
            try forgetVisits(itemID: nil, in: context)
            try save(context: context)
            return waiting
        }
        dropRetainedProgress(waiting)
        removeSubtitles(storeName: activeProfileStoreName)
    }

    struct WatchStats: Equatable {
        var titles = 0
        var episodesWatched = 0
        var moviesWatched = 0
        var secondsWatched: Double = 0
        /// Played rows whose title record is missing (legacy or imported).
        var unownedEntries = 0
    }

    /// Counts the same rows History shows: played or watched, with a title.
    func watchStats() throws -> WatchStats {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        var stats = WatchStats()
        let played = try context.fetch(FetchDescriptor<EpisodeProgress>(predicate: #Predicate { $0.positionSeconds > 0 || $0.watched }))
        let titles = Set(try self.titles(in: context).map(\.id))
        let owned = played.filter { titles.contains($0.itemID) }
        stats.unownedEntries = played.count - owned.count
        // An episode saved twice counts once, as watched when either row is.
        let rows = EpisodeHistory.withoutTwins(owned.sorted { $0.watched && !$1.watched })
        stats.episodesWatched = rows.filter { $0.watched && !$0.isMovie }.count
        stats.moviesWatched = rows.filter { $0.watched && $0.isMovie }.count
        stats.secondsWatched = rows.reduce(0) { total, row in
            total + (row.watched && row.durationSeconds > 0 ? row.durationSeconds : row.positionSeconds)
        }
        stats.titles = Set(rows.map(\.itemID)).count
        return stats
    }

    /// Identifies the currently open durable owner without exposing a live model.
    var identityOwnerToken: ObjectIdentifier? { (profileContainer ?? container).map(ObjectIdentifier.init) }

    private func identityPlan(in context: ModelContext, providers: [LibraryIdentityMigration.Provider], assignments: [String: LibraryIdentityMigration.Provider] = [:]) throws -> LibraryIdentityMigration.Report {
        var report = LibraryIdentityMigration.plan(items: try titles(in: context).filter { $0.mediaType != "Download" }.map {
            .init(id: $0.id, providerID: $0.providerID, providerName: $0.providerName, url: $0.providerURL, lastUpdated: $0.lastUpdated)
        }, providers: providers, assignments: assignments)
        guard report.hasWork else { return report }
        // An explicit choice merges history and settings that meet (#66);
        // an automatic pass never combines durable rows.
        guard assignments.isEmpty else { return report }
        let mapping = Dictionary(uniqueKeysWithValues: report.changes.map { ($0.oldID, $0.newID) })
        var episodeKeys = Set<String>()
        for row in try context.fetch(FetchDescriptor<EpisodeProgress>()) {
            let key = EpisodeProgress.key(itemID: mapping[row.itemID] ?? row.itemID, episodeData: row.episodeData)
            if !episodeKeys.insert(key).inserted { report.conflicts.append("History records resolve to the same episode identity.") }
        }
        var preferenceKeys = Set<String>()
        for row in try context.fetch(FetchDescriptor<TitlePlaybackPrefs>()) {
            if !preferenceKeys.insert(mapping[row.itemID] ?? row.itemID).inserted {
                report.conflicts.append("Playback settings resolve to the same title identity.")
            }
        }
        return report
    }

    /// The installed provider catalog from the last identity reconcile; the
    /// evidence for binding a legacy title when it is used.
    @ObservationIgnored var installedProviders: [LibraryIdentityMigration.Provider] = []

    /// A verified physical store copy precedes the one atomic rekey commit.
    /// Unresolved legacy rows are retained and can be retried with a new catalog.
    @discardableResult
    func migrateProviderIdentities(providers: [LibraryIdentityMigration.Provider]) throws -> LibraryIdentityMigration.Report {
        installedProviders = providers
        do {
            let report = try performIdentityMigration(providers: providers)
            identityMigrationFailure = nil
            joinSourcesLogged()
            return report
        } catch {
            identityMigrationFailure = error.localizedDescription
            // A conflict in one title doesn't hold up the others.
            if case ImportError.identityConflict = error { joinSourcesLogged() }
            throw error
        }
    }

    /// Which source leads a title depends on the installed extensions, so
    /// nothing is merged until the engine has listed them.
    private func joinSourcesLogged() {
        foldMirroredTitlesLogged()
        guard !installedProviders.isEmpty else { return }
        mergeStrongMatchesLogged()
        leadWithInstalledSourcesLogged()
    }

    /// Entries of one title saved from different mirrors of its provider
    /// become one entry, after a recovery copy like any rekey. Not one the
    /// user took apart, nor two that belong to different merged titles.
    private func mirrorPlan(in context: ModelContext) throws -> LibraryIdentityMigration.Report {
        func activity(_ title: SavedTitle) -> Date { max(title.lastUpdated, title.item.progressUpdatedAt ?? .distantPast) }
        var report = LibraryIdentityMigration.Report()
        let rows = try titles(in: context).filter { !$0.keptSeparate }
        let places = Dictionary(grouping: rows.compactMap { row in TitleAddress(row).map { (row: row, address: $0) } }) { $0.address.key }
        for (_, entries) in places.filter({ $0.value.count > 1 }).sorted(by: { $0.key < $1.key }) {
            let latestFirst = entries.sorted { activity($0.row) != activity($1.row) ? activity($0.row) > activity($1.row) : $0.row.id < $1.row.id }
            var titles: [[(row: SavedTitle, address: TitleAddress)]] = []
            for entry in latestFirst {
                if let index = titles.firstIndex(where: { $0[0].address.isSameTitle(as: entry.address) }) { titles[index].append(entry) }
                else { titles.append([entry]) }
            }
            for twins in titles.map({ $0.map { $0.row } }) where twins.count > 1 {
                let ids = Set(twins.map(\.id))
                let primaries = Set(twins.compactMap(\.mergedIntoID)).subtracting(ids)
                guard primaries.count <= 1, let survivor = twins.first(where: { $0.mergedIntoID.map(primaries.contains) == true }) ?? twins.first
                else { continue }
                for twin in twins where twin.id != survivor.id {
                    report.merges.append(.init(oldID: twin.id, intoID: survivor.id, providerID: survivor.providerID ?? ""))
                }
            }
        }
        return report
    }

    /// Housekeeping: a failure is logged, tried again at the next pass, and
    /// never blocks opening or restoring a library.
    private func foldMirroredTitlesLogged() {
        do {
            guard let context, try !mirrorPlan(in: context).merges.isEmpty else { return }
            let report = try performIdentityMigration(providers: [], mirrors: true)
            DaemonLog.client("library.mirrored_titles_joined", fields: ["count": String(report.merges.count)])
        } catch { DaemonLog.client("library.mirrored_titles_failed", fields: ["error": error.localizedDescription]) }
    }

    /// Explicit consent resolves only these rows: each one's installation was
    /// never recorded, or is no longer in the catalog (removed, or reinstalled
    /// under a new identity). The catalog must contain the selected
    /// installation; names are never used as authority.
    /// One row that does not qualify fails the whole request and nothing is changed.
    @discardableResult
    func reassignProvider(itemIDs: [String], providerID: String,
                          providers: [LibraryIdentityMigration.Provider]) throws -> LibraryIdentityMigration.Report {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let unavailable = ImportError.identityConflict("This title or selected provider is no longer available for reassignment.")
        guard !itemIDs.isEmpty, Set(itemIDs).count == itemIDs.count,
              let selected = providers.first(where: { $0.id == providerID && !$0.id.isEmpty }) else { throw unavailable }
        for itemID in itemIDs {
            guard let row = try mutationItem(id: itemID, in: context),
                  Self.isReassignable(row, providers: providers) else { throw unavailable }
        }
        do {
            let report = try performIdentityMigration(providers: providers,
                assignments: Dictionary(uniqueKeysWithValues: itemIDs.map { ($0, selected) }))
            identityMigrationFailure = nil
            return report
        } catch {
            identityMigrationFailure = error.localizedDescription
            throw error
        }
    }

    private static func isReassignable(_ row: StoredMediaItem, providers: [LibraryIdentityMigration.Provider]) -> Bool {
        isReassignable(mediaType: row.mediaType, providerID: row.providerID, installed: Set(providers.map(\.id)))
    }

    private static func isReassignable(mediaType: String, providerID: String?, installed: Set<String>) -> Bool {
        guard mediaType != "Download" else { return false }
        guard let providerID, !providerID.isEmpty else { return true }
        return !installed.contains(providerID)
    }

    /// What an explicit choice for one title may also cover: the other
    /// reassignable titles saved under the same provider name whose address
    /// is on the same host. Two installations can share a name and serve
    /// different hosts, so the host is part of the group. A title whose
    /// identity under the chosen provider the library already holds is
    /// merged into that title when the choice is applied (#66).
    struct ReassignmentGroup: Sendable, Equatable {
        var providerName: String
        var host: String?
        var url: String
        var siblings: [String]
    }

    func reassignmentGroup(itemID: String, providers: [LibraryIdentityMigration.Provider]) throws -> ReassignmentGroup {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        guard let row = try mutationItem(id: itemID, in: context) else {
            throw ImportError.identityConflict("This title is no longer available for reassignment.")
        }
        let host = URLComponents(string: row.providerURL)?.host?.lowercased()
        let installed = Set(providers.map(\.id))
        let (rowID, providerName) = (row.id, row.providerName)
        let siblings = try titles(in: context).filter {
            $0.id != rowID && $0.providerName == providerName
                && Self.isReassignable(mediaType: $0.mediaType, providerID: $0.providerID, installed: installed)
                && URLComponents(string: $0.providerURL)?.host?.lowercased() == host
        }.map(\.id).sorted()
        return ReassignmentGroup(providerName: row.providerName, host: host, url: row.providerURL, siblings: siblings)
    }

    /// `itemID` first, then its siblings that are still in the library. A
    /// title already saved under its identity for `providerID` is merged
    /// into that title rather than left behind or failing the others (#66).
    func reassignableBatch(itemID: String, siblings: [String], providerID: String) throws -> [String] {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let known = try Set(titles(in: context).map(\.id))
        var batch: [String] = []
        for id in [itemID] + siblings where known.contains(id) && !batch.contains(id) {
            batch.append(id)
        }
        return batch
    }

    /// Library titles that need a source: titles in a collection
    /// or Favorites whose provider is unknown or no longer installed,
    /// grouped like `reassignmentGroup` by the provider name and host they
    /// were saved from. A title one of whose merged sources still works is
    /// left out. Largest groups first.
    struct UnresolvedGroup: Sendable, Equatable, Identifiable {
        struct Title: Sendable, Equatable, Identifiable {
            var id: String
            var name: String
        }
        var providerName: String
        var host: String?
        var titles: [Title]
        var id: String { "\(providerName)\u{1F}\(host ?? "")" }
    }

    func unresolvedGroups(providers: [LibraryIdentityMigration.Provider]) throws -> [UnresolvedGroup] {
        let rows = try titles()
        let installed = Set(providers.map(\.id))
        func isReassignable(_ row: SavedTitle) -> Bool {
            Self.isReassignable(mediaType: row.mediaType, providerID: row.providerID, installed: installed)
        }
        let served = Set(rows.compactMap { $0.mergedIntoID == nil || isReassignable($0) ? nil : $0.mergedIntoID })
        var groups: [String: UnresolvedGroup] = [:]
        for row in rows where row.isListed && isReassignable(row) && !served.contains(row.id) {
            let host = URLComponents(string: row.providerURL)?.host?.lowercased()
            var group = UnresolvedGroup(providerName: row.providerName, host: host, titles: [])
            group = groups[group.id] ?? group
            group.titles.append(.init(id: row.id, name: row.title))
            groups[group.id] = group
        }
        return groups.values.map { group in
            var group = group
            group.titles.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            return group
        }.sorted { $0.titles.count != $1.titles.count ? $0.titles.count > $1.titles.count : $0.id < $1.id }
    }

    /// Takes these titles out of every collection and Favorites in one
    /// save; history, notes and settings stay.
    func removeFromLibrary(itemIDs: [String]) throws {
        try withMutation(shared: false) { context in
            var changed = false
            for itemID in itemIDs {
                guard let row = try mutationItem(id: itemID, in: context) else { continue }
                let title = try titleEntry(row, in: context)
                if title.watchType != nil {
                    title.watchType = nil
                    stamp(title, \.watchTypeUpdatedAt)
                    changed = true
                }
                if title.isFavorite {
                    title.isFavorite = false
                    stamp(title, \.favoriteUpdatedAt)
                    changed = true
                }
            }
            if changed { try save(context: context) }
        }
    }

    /// - Parameter mirrors: folds the entries of `mirrorPlan` instead of giving titles their identity.
    private func performIdentityMigration(providers: [LibraryIdentityMigration.Provider], assignments: [String: LibraryIdentityMigration.Provider] = [:],
                                          mirrors: Bool = false) throws -> LibraryIdentityMigration.Report {
        guard !isImporting else { throw ImportError.restoreInProgress }
        try flushPendingProgress()
        guard let owner = profileContainer ?? container, let facade = context else { throw ImportError.storeUnavailable }
        guard !facade.hasChanges, sharedContext?.hasChanges != true else { throw ImportError.pendingChanges }
        // Nearly every pass finds nothing to do, and the open library already
        // knows; only a real change is planned again in its own transaction.
        // (`foldMirroredTitlesLogged` has looked before it asks.)
        if !mirrors {
            let preview = try identityPlan(in: facade, providers: providers, assignments: assignments)
            guard preview.canApply else { throw ImportError.identityConflict(preview.conflicts.joined(separator: " ")) }
            guard preview.hasWork else { return preview }
        }
        let transaction = ModelContext(owner)
        transaction.autosaveEnabled = false
        defer { if transaction.hasChanges { transaction.rollback() } }
        var report = mirrors ? try mirrorPlan(in: transaction) : try identityPlan(in: transaction, providers: providers, assignments: assignments)
        guard report.canApply else { throw ImportError.identityConflict(report.conflicts.joined(separator: " ")) }
        guard report.hasWork else { return report }
        if !inMemory {
            try persistenceFault?(.identitySnapshot)
            guard let configuration = owner.configurations.first else { throw ImportError.storeUnavailable }
            report.recoverySnapshot = try recoveryCopy(of: configuration.url, kind: mirrors ? "title-mirrors" : "provider-identity-v2", keep: 5)
        }
        var renames: [(String, String)] = report.changes.map { ($0.oldID, $0.newID) }
        renames += report.merges.map { ($0.oldID, $0.intoID) }
        let mapping = Dictionary(uniqueKeysWithValues: renames)
        let rows = try transaction.fetch(FetchDescriptor<StoredMediaItem>())
        let changes = Dictionary(uniqueKeysWithValues: report.changes.map { ($0.oldID, $0) })
        for row in rows {
            if let merge = row.mergedIntoID, let remapped = mapping[merge] {
                row.mergedIntoID = remapped
            }
            guard let change = changes[row.id] else { continue }
            row.legacyItemID = row.legacyItemID ?? row.id
            row.id = change.newID
            row.providerID = change.providerID
            if let selected = assignments[change.oldID] { row.providerName = selected.name }
            row.identityVersion = LibraryIdentity.version
            row.identityResolution = "resolved"
        }
        // A title chosen for a provider that already holds its identity folds
        // into that title (#66). Its history, settings, pages and sources
        // follow below like any rekeyed title's, merging where they meet.
        var folded = Set<ObjectIdentifier>()
        var foldedAliases: [String: String] = [:]
        if !report.merges.isEmpty {
            let current = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for merge in report.merges {
                guard let source = current[merge.oldID], let survivor = current[merge.intoID], source.id != survivor.id else {
                    throw ImportError.identityConflict("A title changed while it was being merged. Try again.")
                }
                fold(source, into: survivor, rows: current, keepingDates: mirrors)
                if let legacy = source.legacyItemID { foldedAliases[legacy] = survivor.id }
                folded.insert(ObjectIdentifier(source))
                transaction.delete(source)
            }
            // Sources point at a primary, never at another source or at
            // themselves: a survivor that was merged into the folded row is
            // that title's primary now.
            for row in rows where !folded.contains(ObjectIdentifier(row)) {
                if let target = row.mergedIntoID, let primary = current[target]?.mergedIntoID, primary != target {
                    row.mergedIntoID = primary
                }
                if row.mergedIntoID == row.id { row.mergedIntoID = nil }
            }
        }
        // Rows that keep their identity hold their keys first; a moved row
        // that meets one merges into it and is removed.
        let episodes = try transaction.fetch(FetchDescriptor<EpisodeProgress>())
        var episodeOwners = Dictionary(episodes.filter { mapping[$0.itemID] == nil }.map { ($0.id, $0) },
                                       uniquingKeysWith: { first, _ in first })
        for row in episodes {
            guard let itemID = mapping[row.itemID] else { continue }
            let key = EpisodeProgress.key(itemID: itemID, episodeData: row.episodeData)
            if let kept = episodeOwners[key] {
                Self.foldProgress(row, into: kept)
                transaction.delete(row)
                continue
            }
            row.itemID = itemID
            row.id = key
            episodeOwners[key] = row
        }
        let preferences = try transaction.fetch(FetchDescriptor<TitlePlaybackPrefs>())
        var preferenceOwners = Dictionary(preferences.filter { mapping[$0.itemID] == nil }.map { ($0.itemID, $0) },
                                          uniquingKeysWith: { first, _ in first })
        for row in preferences {
            guard let itemID = mapping[row.itemID] else { continue }
            if let kept = preferenceOwners[itemID] {
                // The settings changed last are the ones the user wants.
                if row.updatedAt > kept.updatedAt { Self.copyPlaybackPrefs(from: row, to: kept) }
                transaction.delete(row)
                continue
            }
            row.itemID = itemID
            preferenceOwners[itemID] = row
        }
        // Learned sources follow their title; one that would collide is
        // dropped, as use relearns it.
        let learned = try transaction.fetch(FetchDescriptor<LearnedSource>())
        var learnedKeys = Set(learned.filter { mapping[$0.itemID] == nil }.map { "\($0.itemID)|\($0.sourceKey)" })
        for row in learned {
            guard let itemID = mapping[row.itemID] else { continue }
            guard learnedKeys.insert("\(itemID)|\(row.sourceKey)").inserted else {
                transaction.delete(row)
                continue
            }
            row.itemID = itemID
            row.id = "\(itemID)|\(row.sourceKey)"
        }
        // What titles are about, and what was done around them, follow too (ADR-0027).
        let facts = try transaction.fetch(FetchDescriptor<TitleFacts>())
        var factOwners = Set(facts.filter { mapping[$0.itemID] == nil }.map(\.itemID))
        for row in facts {
            guard let itemID = mapping[row.itemID] else { continue }
            guard factOwners.insert(itemID).inserted else { transaction.delete(row); continue }
            row.itemID = itemID
        }
        let signals = try transaction.fetch(FetchDescriptor<TitleSignal>())
        var signalOwners = Dictionary(signals.filter { mapping[$0.itemID] == nil }.map { ($0.itemID, $0) },
                                      uniquingKeysWith: { first, _ in first })
        for row in signals {
            guard let itemID = mapping[row.itemID] else { continue }
            if let kept = signalOwners[itemID] {
                kept.opens += row.opens
                kept.lastOpened = [kept.lastOpened, row.lastOpened].compactMap { $0 }.max()
                kept.dismissedAt = kept.dismissedAt ?? row.dismissedAt
                transaction.delete(row)
                continue
            }
            row.itemID = itemID
            signalOwners[itemID] = row
        }
        let renamed = Dictionary(rows.filter { !folded.contains(ObjectIdentifier($0)) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pageEntries = try transaction.fetch(FetchDescriptor<LibraryPageEntry>())
        var pageEntryOwners = Dictionary(pageEntries.filter { mapping[$0.itemID] == nil }.map { ($0.id, $0) },
                                         uniquingKeysWith: { first, _ in first })
        for entry in pageEntries {
            guard let itemID = mapping[entry.itemID] else { continue }
            let targetKey = LibraryPageEntry.key(pageID: entry.pageID, itemID: itemID, episodeData: entry.episodeData)
            if let kept = pageEntryOwners[targetKey] {
                // A page lists the title once, where it was first added.
                kept.addedAt = min(kept.addedAt, entry.addedAt)
                transaction.delete(entry)
                continue
            }
            entry.itemID = itemID
            entry.id = targetKey
            if let row = renamed[itemID] { entry.providerID = row.providerID; entry.providerName = row.providerName }
            pageEntryOwners[targetKey] = entry
        }
        let migrationName = "provider-identity-v2"
        let marker = try transaction.fetch(FetchDescriptor<LibraryMigrationRecord>(predicate: #Predicate { $0.name == migrationName })).first
            ?? LibraryMigrationRecord(name: migrationName)
        if marker.modelContext == nil { transaction.insert(marker) }
        var aliases = marker.keyMappingData.isEmpty ? [:] : try JSONDecoder().decode([String: String].self, from: marker.keyMappingData)
        for (old, current) in aliases { if let replacement = mapping[current] { aliases[old] = replacement } }
        aliases.merge(mapping) { _, latest in latest }
        aliases.merge(foldedAliases) { _, latest in latest }
        marker.keyMappingData = try JSONEncoder().encode(aliases)
        marker.completedAt = Date()
        marker.recoverySnapshotPath = report.recoverySnapshot?.path
        if !mirrors { marker.unresolvedCount = report.unresolved.count }
        try persistenceFault?(.identityCommit)
        try transaction.save()
        libraryContext = ModelContext(owner)
        libraryContext?.autosaveEnabled = false
        version += 1
        galleryVersion &+= 1
        return report
    }

    /// Folds `source` into `survivor`, the row that already holds its
    /// identity (#66). Title state goes to the survivor's title entry by
    /// ADR-0020's rules (the most active status, favourite if either is, a
    /// positive rating changed last, both notes); the resume point furthest
    /// along on the same episode, or else the newer one, is kept; and the
    /// survivor fills metadata it lacks.
    /// - Parameter keepingDates: nobody chose this now, so the title keeps the
    ///   later date of each field and doesn't move to the front of any list.
    private func fold(_ source: StoredMediaItem, into survivor: StoredMediaItem, rows: [String: StoredMediaItem], keepingDates: Bool = false) {
        func activity(_ item: StoredMediaItem) -> Date { item.progressUpdatedAt ?? item.lastUpdated }
        let sourceHasProgress = source.progressSeconds > 0 || source.lastEpisodeData != nil
        let survivorHasProgress = survivor.progressSeconds > 0 || survivor.lastEpisodeData != nil
        let takeSource: Bool
        if !survivorHasProgress { takeSource = sourceHasProgress }
        else if source.lastEpisodeData == survivor.lastEpisodeData { takeSource = source.progressSeconds > survivor.progressSeconds }
        else { takeSource = sourceHasProgress && activity(source) > activity(survivor) }
        if takeSource {
            Self.copyResumePointer(from: source, to: survivor)
            survivor.progressUpdatedAt = source.progressUpdatedAt ?? survivor.progressUpdatedAt
        }
        survivor.lastUpdated = max(survivor.lastUpdated, source.lastUpdated)
        survivor.createdAt = min(survivor.createdAt, source.createdAt)
        survivor.posterURL = survivor.posterURL ?? source.posterURL
        survivor.bannerURL = survivor.bannerURL ?? source.bannerURL
        survivor.releaseYear = survivor.releaseYear ?? source.releaseYear
        survivor.knownEpisodeCount = max(survivor.knownEpisodeCount, source.knownEpisodeCount)
        Self.absorbFacts(of: source, into: survivor)
        let title = survivor.mergedIntoID.flatMap { $0 == survivor.id ? nil : rows[$0] } ?? survivor
        Self.absorbTitleState(of: source, into: title)
        for field: ReferenceWritableKeyPath<StoredMediaItem, Date?> in [\.watchTypeUpdatedAt, \.favoriteUpdatedAt, \.ratingUpdatedAt, \.noteUpdatedAt] {
            if keepingDates { title[keyPath: field] = [title[keyPath: field], source[keyPath: field]].compactMap { $0 }.max() }
            else { stamp(title, field) }
        }
    }

    private static func copyResumePointer(from source: StoredMediaItem, to kept: StoredMediaItem) {
        kept.lastEpisodeData = source.lastEpisodeData
        kept.lastSeason = source.lastSeason
        kept.lastEpisode = source.lastEpisode
        kept.lastAudio = source.lastAudio
        kept.progressSeconds = source.progressSeconds
        kept.totalDurationSeconds = source.totalDurationSeconds
    }

    /// Two history rows for one episode: the furthest position, watched if
    /// either was, and the latest time.
    static func foldProgress(_ source: EpisodeProgress, into kept: EpisodeProgress) {
        if source.positionSeconds > kept.positionSeconds {
            kept.positionSeconds = source.positionSeconds
            kept.durationSeconds = max(kept.durationSeconds, source.durationSeconds)
            kept.audio = source.audio ?? kept.audio
        }
        kept.watched = kept.watched || source.watched
        kept.updatedAt = max(kept.updatedAt, source.updatedAt)
        kept.season = kept.season ?? source.season
        kept.episode = kept.episode ?? source.episode
    }

    static func copyPlaybackPrefs(from source: TitlePlaybackPrefs, to kept: TitlePlaybackPrefs) {
        kept.audioLanguage = source.audioLanguage
        kept.audioTrackKey = source.audioTrackKey
        kept.subtitleLanguage = source.subtitleLanguage
        kept.subtitlesOff = source.subtitlesOff
        kept.subtitleDelay = source.subtitleDelay
        kept.speed = source.speed
        kept.introStart = source.introStart
        kept.introEnd = source.introEnd
        kept.source = source.source
        kept.sourceQuality = source.sourceQuality
        kept.updatedAt = source.updatedAt
    }

    static func itemID(for details: DetailsDto) -> String {
        details.id
    }

    /// Lookup without durable rekey or display-name inference. Existing known
    /// stable IDs retain their old dependent keys until the migration gate.
    /// Changes nothing: reads use it too, and they never save.
    private func resolvedItemID(for details: DetailsDto, in context: ModelContext) throws -> String {
        let desired = Self.itemID(for: details)
        if try mutationItem(id: desired, in: context) != nil { return desired }
        if details.type == "Download" { return desired }
        guard let providerID = details.providerId, !providerID.isEmpty else { return desired }
        let url = details.url
        let matches = try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate {
            $0.providerID == providerID && $0.providerURL == url
        }))
        guard matches.count <= 1 else { throw ImportError.identityConflict("Multiple stored titles have the same provider identity.") }
        if let existing = matches.first { return existing.id }
        if let twin = try mirroredItem(of: details, in: context) { return twin.id }
        // A name alone never assigns a legacy owner: two installations can
        // share a name and serve the same address. The legacy row for this
        // exact address is found only with the evidence the identity migration
        // accepts: exactly one installed provider has its name, and it is the
        // one in use; the next write to it binds it
        // (`bindLegacyOwner`). Otherwise a separate record is created; a title
        // with a known year is folded into one by the strong-match merge
        // (ADR-0020), and an explicit choice binds the row.
        let name = details.provider
        let candidates = Set(installedProviders.filter { $0.name == name && !$0.id.isEmpty }.map(\.id))
        guard candidates == [providerID] else { return desired }
        let legacy = try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate {
            $0.providerURL == url && $0.providerName == name && $0.mediaType != "Download"
        })).filter { $0.providerID?.isEmpty != false }
        guard legacy.count == 1, let twin = legacy.first else { return desired }
        return twin.id
    }

    /// The title's row saved from another of its provider's mirrors
    /// (`TitleAddress`); when there are two, the one used last.
    private func mirroredItem(of details: DetailsDto, in context: ModelContext) throws -> StoredMediaItem? {
        guard let address = TitleAddress(details) else { return nil }
        let (providerID, place) = (address.providerID, address.place)
        return try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate {
            $0.providerID == providerID && $0.providerURL.contains(place)
        })).filter { TitleAddress($0)?.isSameTitle(as: address) == true }
            .max { $0.lastUpdated != $1.lastUpdated ? $0.lastUpdated < $1.lastUpdated : $0.id < $1.id }
    }

    /// Records the provider a legacy row belongs to, once `resolvedItemID` has
    /// found the row for `details`. Only inside a mutation that then saves.
    /// Returns whether the row changed.
    @discardableResult
    private func bindLegacyOwner(_ item: StoredMediaItem, to details: DetailsDto) -> Bool {
        guard item.providerID?.isEmpty != false, let providerID = details.providerId, !providerID.isEmpty else { return false }
        item.providerID = providerID
        item.identityResolution = "resolved_by_use"
        DaemonLog.client("library.legacy_title_bound")
        return true
    }

    func persistedItemID(for details: DetailsDto) throws -> String {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return try resolvedItemID(for: details, in: context)
    }

    func playbackPrefs(details: DetailsDto) throws -> TitlePlaybackSnapshot? {
        try playbackPrefs(itemID: persistedItemID(for: details))
    }

    func updatePlaybackPrefs(details: DetailsDto, _ mutate: (inout TitlePlaybackSnapshot) -> Void) throws {
        try updatePlaybackPrefs(itemID: persistedItemID(for: details), mutate)
    }

    func clearWatchHistory(details: DetailsDto) throws {
        try clearWatchHistory(itemID: persistedItemID(for: details))
    }

    private func ensureItem(for details: DetailsDto, in context: ModelContext) throws -> StoredMediaItem {
        let id = try resolvedItemID(for: details, in: context)
        let descriptor = FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.id == id })
        if let existing = (try context.fetch(descriptor)).first {
            bindLegacyOwner(existing, to: details)
            absorbMetadata(existing, from: details)
            return existing
        }
        return newItem(id: id, from: details, in: context)
    }

    static let downloadOrphansMigrationName = "download-orphans-v1"
    static let learnedSourcesMigrationName = "learned-sources-v2"
    private static let seriesMediaTypes: Set<String> = ["tvseries", "anime", "cartoon", "asiandrama", "ova"]

    /// One-time cleanup per profile store: history, playback
    /// settings and page entries of downloads that no longer exist, left
    /// behind before deleting a download deleted them too. Housekeeping: a
    /// failure is logged, retried at the next opening, and never blocks
    /// opening a library.
    private func removeDownloadOrphansLogged() {
        do {
            let downloads = Set(try downloadRecords().map(\.id))
            try withMutation(shared: false) { context in
                let name = Self.downloadOrphansMigrationName
                guard try context.fetchCount(FetchDescriptor<LibraryMigrationRecord>(predicate: #Predicate { $0.name == name })) == 0 else { return }
                func orphaned(_ itemID: String) -> Bool {
                    guard LibraryIdentity.isLocalDownload(itemID) else { return false }
                    guard let download = LibraryIdentity.downloadID(from: itemID) else { return true }
                    return !downloads.contains(download)
                }
                var removed = 0
                for row in try context.fetch(FetchDescriptor<EpisodeProgress>()) where orphaned(row.itemID) {
                    context.delete(row)
                    removed += 1
                }
                for row in try context.fetch(FetchDescriptor<TitlePlaybackPrefs>()) where orphaned(row.itemID) {
                    context.delete(row)
                    removed += 1
                }
                for row in try context.fetch(FetchDescriptor<LibraryPageEntry>()) where orphaned(row.itemID) {
                    context.delete(row)
                    removed += 1
                }
                context.insert(LibraryMigrationRecord(name: name))
                try save(context: context, notify: removed > 0)
                if removed > 0 { DaemonLog.client("store.download_orphans_removed", fields: ["count": String(removed)]) }
            }
        } catch {
            DaemonLog.client("store.download_orphans_failed", fields: ["error": error.localizedDescription])
        }
    }

    /// One-time cleanup per profile store: learned sources from before
    /// learning was kept per source and quality. Those scores were gathered
    /// while the app's own bursts and refusals counted against sources, so
    /// they are dropped rather than carried over. Housekeeping: a failure is
    /// logged and retried at the next opening.
    private func clearLegacyLearnedSourcesLogged() {
        do { try clearLegacyLearnedSources() } catch {
            DaemonLog.client("store.learned_sources_clear_failed", fields: ["error": error.localizedDescription])
        }
    }

    /// `again` runs it even after its marker (tests).
    func clearLegacyLearnedSources(again: Bool = false) throws {
        try withMutation(shared: false) { context in
            let name = Self.learnedSourcesMigrationName
            let done = try context.fetchCount(FetchDescriptor<LibraryMigrationRecord>(predicate: #Predicate { $0.name == name })) > 0
            guard again || !done else { return }
            var removed = 0
            for row in try context.fetch(FetchDescriptor<LearnedSource>()) where !SourceLearning.isLearningKey(row.sourceKey) {
                context.delete(row)
                removed += 1
            }
            if !done { context.insert(LibraryMigrationRecord(name: name)) }
            try save(context: context, notify: false)
            if removed > 0 { DaemonLog.client("store.learned_sources_cleared", fields: ["count": String(removed)]) }
        }
    }

    // MARK: - Learned source ranking

    /// A title's learned sources.
    func learnedSources(details: DetailsDto) throws -> [SourceLearning.Record] {
        try learnedSources(itemID: persistedItemID(for: details))
    }

    func learnedSources(itemID: String) throws -> [SourceLearning.Record] {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return try context.fetch(FetchDescriptor<LearnedSource>(predicate: #Predicate { $0.itemID == itemID })).map(\.record)
    }

    /// A title's learned sources and, for the head start, the same
    /// extension's other titles'.
    func learnedSourceContext(details: DetailsDto) throws -> (show: [SourceLearning.Record], others: [SourceLearning.Record]) {
        let itemID = try persistedItemID(for: details)
        return (try learnedSources(itemID: itemID), try learnedSources(providerKey: details.providerKey, excludingItemID: itemID))
    }

    /// The same extension's learned sources in its other titles: the head
    /// start a source gets in a show it has not played in yet.
    func learnedSources(providerKey: String, excludingItemID itemID: String) throws -> [SourceLearning.Record] {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let rows = try context.fetch(FetchDescriptor<LearnedSource>(
            predicate: #Predicate { $0.providerKey == providerKey && $0.itemID != itemID }))
        return rows.map(\.record)
    }

    /// Counts one play event for a title's source. Silent: nothing a
    /// library view shows changes.
    func recordSourceSignal(_ signal: SourceLearning.Signal, details: DetailsDto, sourceKey: String, host: String?,
                            quality: Int?, now: Date = Date()) throws {
        try recordSourceSignal(signal, itemID: persistedItemID(for: details), providerKey: details.providerKey,
                               sourceKey: sourceKey, host: host, quality: quality, now: now)
    }

    func recordSourceSignal(_ signal: SourceLearning.Signal, itemID: String, providerKey: String, sourceKey: String,
                            host: String?, quality: Int?, now: Date = Date()) throws {
        let id = "\(itemID)|\(sourceKey)"
        try withMutation(shared: false) { context in
            let existing = try context.fetch(FetchDescriptor<LearnedSource>(predicate: #Predicate { $0.id == id })).first
            let row = existing ?? LearnedSource(itemID: itemID, providerKey: providerKey, sourceKey: sourceKey)
            if existing == nil { context.insert(row) }
            let next = SourceLearning.recording(signal, into: existing?.record, sourceKey: sourceKey, host: host,
                                                quality: quality, now: now)
            row.host = next.host
            row.quality = next.quality
            row.score = next.score
            row.events = next.events
            row.updatedAt = next.updatedAt
            try save(context: context, notify: false)
        }
    }

    /// "Reset learned sources" for one title. Returns how many it had.
    @discardableResult
    func resetLearnedSources(details: DetailsDto) throws -> Int {
        let itemID = try persistedItemID(for: details)
        return try withMutation(shared: false) { context in
            let rows = try context.fetch(FetchDescriptor<LearnedSource>(predicate: #Predicate { $0.itemID == itemID }))
            rows.forEach(context.delete)
            if !rows.isEmpty { try save(context: context, notify: false) }
            return rows.count
        }
    }

    // MARK: - Per-title playback memory

    func playbackPrefs(itemID: String) throws -> TitlePlaybackSnapshot? {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let descriptor = FetchDescriptor<TitlePlaybackPrefs>(predicate: #Predicate { $0.itemID == itemID })
        return (try context.fetch(descriptor)).first?.snapshot
    }

    /// Read-modify-write of a title's playback memory. Silent: it changes
    /// nothing any library view displays.
    func updatePlaybackPrefs(itemID: String, _ mutate: (inout TitlePlaybackSnapshot) -> Void) throws {
        try withMutation(shared: false) { context in
            let descriptor = FetchDescriptor<TitlePlaybackPrefs>(predicate: #Predicate { $0.itemID == itemID })
            let row: TitlePlaybackPrefs
            if let existing = (try context.fetch(descriptor)).first {
                row = existing
            } else {
                row = TitlePlaybackPrefs(itemID: itemID)
                row.updatedAt = .distantPast
                context.insert(row)
            }
            var snapshot = row.snapshot
            mutate(&snapshot)
            row.audioLanguage = snapshot.audioLanguage
            row.audioTrackKey = snapshot.audioTrackKey
            row.subtitleLanguage = snapshot.subtitleLanguage
            row.subtitlesOff = snapshot.subtitlesOff
            row.subtitleDelay = snapshot.subtitleDelay
            row.speed = snapshot.speed
            row.introStart = snapshot.introStart
            row.introEnd = snapshot.introEnd
            row.source = snapshot.source
            row.sourceQuality = snapshot.sourceQuality
            row.updatedAt = min(.distantFuture, max(mutationClock(), row.updatedAt.addingTimeInterval(0.001)))
            try save(context: context, notify: false)
        }
    }

    /// Forgets the mirror remembered for every title of this profile; the
    /// source order in Settings applies again. Audio, subtitles
    /// and speed stay. Returns how many titles had one.
    @discardableResult
    func forgetRememberedSources() throws -> Int {
        try withMutation(shared: false) { context in
            let now = mutationClock()
            var cleared = 0
            for row in try context.fetch(FetchDescriptor<TitlePlaybackPrefs>()) where row.source != nil || row.sourceQuality != nil {
                row.source = nil
                row.sourceQuality = nil
                row.updatedAt = min(.distantFuture, max(now, row.updatedAt.addingTimeInterval(0.001)))
                cleared += 1
            }
            if cleared > 0 { try save(context: context, notify: false) }
            return cleared
        }
    }

    // MARK: - New-episode tracking

    /// Distinct episodes a provider lists (sub and dub of one episode count once).
    static func episodeCount(_ details: DetailsDto) -> Int {
        struct Key: Hashable { let season: Int?; let episode: Int?; let data: String? }
        let keys = details.episodes.map { episode in
            episode.episode == nil
                ? Key(season: nil, episode: nil, data: episode.data)
                : Key(season: episode.season, episode: episode.episode, data: nil)
        }
        return Set(keys).count
    }

    /// The user opened the title: record what the provider lists now and
    /// clear its "new" badge. Movies only pick up missing provider facts.
    func acknowledgeEpisodes(details: DetailsDto) throws {
        try withMutation(shared: false) { context in
            guard let item = try mutationItem(id: try resolvedItemID(for: details, in: context), in: context) else { return }
            let bound = bindLegacyOwner(item, to: details)
            let learned = recordFacts(details, itemID: item.id, in: context) == true
            var changed = absorbMetadata(item, from: details) || bound
            let firstLoad = item.providerMetadataAt == nil || item.factsAt == nil
            if firstLoad { markProviderMetadata(item) }
            guard details.isSeries || changed || firstLoad || learned else { return }
            if details.isSeries {
                let count = Self.episodeCount(details)
                changed = changed || item.knownEpisodeCount != count || item.newEpisodeCount != 0
                item.knownEpisodeCount = count
                item.newEpisodeCount = 0
                item.lastEpisodeCheck = mutationClock()
            }
            try save(context: context, notify: changed)
        }
    }

    /// Background check result. Returns how many episodes are new since the
    /// previous check (0 for a first baseline).
    @discardableResult
    func recordEpisodeCheck(details: DetailsDto, itemID: String? = nil) throws -> Int {
        return try withMutation(shared: false) { context in
            guard let item = try mutationItem(id: try itemID ?? resolvedItemID(for: details, in: context), in: context) else { return 0 }
            if itemID == nil { bindLegacyOwner(item, to: details) }
            let count = Self.episodeCount(details)
            let previous = item.knownEpisodeCount
            item.lastEpisodeCheck = mutationClock()
            let learned = absorbMetadata(item, from: details)
            markProviderMetadata(item)
            guard previous > 0 else {
                item.knownEpisodeCount = count
                try save(context: context, notify: learned)
                return 0
            }
            let added = max(0, count - previous)
            // A provider that lists too few once must not make the rest look
            // new again; opening the title takes its count as it is.
            item.knownEpisodeCount = max(previous, count)
            if added > 0 || learned {
                item.newEpisodeCount += added
                try save(context: context)
            } else {
                try save(context: context, notify: false)
            }
            return added
        }
    }

    // MARK: - Background metadata (LibraryMetadataHydrator)

    /// What the background fill needs to know about one title, copied out of
    /// SwiftData so the hydrator never holds a model across a suspension.
    struct MetadataCandidate: Equatable, Sendable {
        let id: String
        let title: String
        let mediaType: String
        let provider: String
        let url: String
        let needsProvider: Bool
        let needsTMDb: Bool
        /// Failed attempts in a row (`StoredMediaItem.metadataFailures`).
        let failures: Int
    }

    /// Titles whose provider facts or TMDB lookup are still to come and whose
    /// retry time has passed: everything in the library or favorites, titles
    /// on a page, and, for `TitleFacts` alone, titles that were played. `priority` IDs come first in that order, then the
    /// most recently used.
    func titlesNeedingMetadata(includeTMDb: Bool, priority: [String] = [], now: Date? = nil) throws -> [MetadataCandidate] {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let now = now ?? mutationClock()
        let onPages = Set(try context.fetch(FetchDescriptor<LibraryPageEntry>()).map(\.itemID))
        // Titles still without a poster ask their provider again once a week
        // (ADR-0025). An empty address counts as none, as `absorbMetadata`
        // treats it.
        let posterRecheck = now.addingTimeInterval(-Self.missingPosterRecheckInterval)
        let fetched = try titles(in: context)
            .filter { $0.mergedIntoID == nil && ($0.mayNeedProvider || (includeTMDb && $0.mayNeedTMDb)) }
            .latestFirst()
            .map(\.item)
            .filter { row in
                // Titles filed before their facts were kept (ADR-0027) load once more.
                guard let checked = row.providerMetadataAt, row.factsAt != nil else { return true }
                return ((row.posterURL ?? "").isEmpty && checked < posterRecheck) || (includeTMDb && row.tmdbCheckedAt == nil)
            }
        func isKept(_ row: StoredMediaItem) -> Bool { row.watchTypeRaw != -1 || row.isFavorite || onPages.contains(row.id) }
        let rows = fetched.filter { row in
            // What was watched without being saved says as much about taste.
            (isKept(row) || (row.factsAt == nil && row.progressUpdatedAt != nil))
                && row.mediaType != "Download" && LibraryIdentity.downloadID(from: row.id) == nil
                && (row.metadataRetryAt.map { $0 <= now } ?? true)
        }
        let rank = Dictionary(priority.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = rows.enumerated().sorted { lhs, rhs in
            let left = rank[lhs.element.id] ?? Int.max
            let right = rank[rhs.element.id] ?? Int.max
            return left != right ? left < right : lhs.offset < rhs.offset
        }
        return ordered
            .map { _, row in
                MetadataCandidate(
                    id: row.id, title: row.title, mediaType: row.mediaType, provider: row.providerKey,
                    url: row.providerURL,
                    needsProvider: row.providerMetadataAt == nil || row.factsAt == nil
                        || ((row.posterURL ?? "").isEmpty && (row.providerMetadataAt ?? .distantPast) < posterRecheck),
                    needsTMDb: includeTMDb && row.tmdbCheckedAt == nil && isKept(row), failures: row.metadataFailures
                )
            }
    }

    /// The TMDB question for the captured row as it stands now (after any
    /// provider facts just absorbed); nil when the row is gone or TMDB does
    /// not catalogue its kind of media.
    /// - Parameter hasEpisodes: what the title's page said, when it was just
    ///   loaded; otherwise what the library knows, if anything.
    func tmdbQuery(itemID: String, hasEpisodes: Bool? = nil) throws -> TMDbTitleQuery? {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        guard let item = try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.id == itemID })).first else {
            return nil
        }
        var hasEpisodes = hasEpisodes
        if hasEpisodes == nil {
            let film = EpisodeProgress.key(itemID: itemID, episodeData: EpisodeProgress.moviePlaybackData)
            if item.knownEpisodeCount > 0 || item.lastEpisodeData?.isEmpty == false { hasEpisodes = true }
            else if try context.fetchCount(FetchDescriptor<EpisodeProgress>(predicate: #Predicate { $0.id == film })) > 0 { hasEpisodes = false }
        }
        return TMDbTitleQuery(title: item.title, mediaType: item.mediaType, year: item.releaseYear,
                              tmdbID: item.tmdbID, imdbID: item.imdbID, hasEpisodes: hasEpisodes)
    }

    /// Fills provider facts into the captured row from a background details
    /// load and takes it off the provider step. Returns whether any fact
    /// changed.
    /// - Parameter notify: false when the caller shows its changes later,
    ///   together, with `publishBackgroundChanges()` (the background fill).
    @discardableResult
    func absorbMetadata(details: DetailsDto, itemID: String, notify: Bool = true) throws -> Bool {
        try withMutation(shared: false) { context in
            guard let item = try mutationItem(id: itemID, in: context) else { return false }
            let learned = absorbMetadata(item, from: details)
            let newFacts = context.hasChanges
            markProviderMetadata(item)
            try save(context: context, notify: notify && learned)
            hasNewFacts = hasNewFacts || newFacts
            return learned
        }
    }

    /// Shows changes saved without notifying (`notify: false`) to every view
    /// at once.
    func publishBackgroundChanges() {
        version += 1
    }

    /// The same for facts only suggestions use.
    func publishBackgroundFacts() {
        guard hasNewFacts else { return }
        hasNewFacts = false
        factsVersion += 1
    }

    /// Records a TMDB answer for the captured row: its release date, runtime
    /// and IDs when matched, and either way that TMDB was asked, so the title
    /// leaves the queue. The provider's year is never changed: auto-merge
    /// (ADR-0020) keys on it. Returns whether any fact changed.
    /// - Parameter notify: as for `absorbMetadata(details:itemID:notify:)`.
    @discardableResult
    func absorbTMDb(_ facts: TMDbFacts?, itemID: String, notify: Bool = true) throws -> Bool {
        try withMutation(shared: false) { context in
            guard let item = try mutationItem(id: itemID, in: context) else { return false }
            item.tmdbCheckedAt = mutationClock()
            item.metadataFailures = 0
            item.metadataRetryAt = nil
            var changed = false
            if let facts {
                if item.tmdbID != facts.tmdbID { item.tmdbID = facts.tmdbID; changed = true }
                if item.imdbID == nil, let imdb = facts.imdbID { item.imdbID = imdb; changed = true }
                if let date = facts.releaseDate, item.releaseDate != date { item.releaseDate = date; changed = true }
                if let minutes = facts.runtimeMinutes, item.runtimeMinutes != minutes { item.runtimeMinutes = minutes; changed = true }
                // TMDB's poster for a title the provider gave none (ADR-0025).
                if (item.posterURL ?? "").isEmpty, let path = facts.posterPath, TMDbPosterOption.isPlainPath(path) {
                    item.posterURL = "https://image.tmdb.org/t/p/w780" + path
                    fillPageArtwork(of: item)
                    changed = true
                }
            }
            try save(context: context, notify: notify && changed)
            return changed
        }
    }

    /// A failed background attempt: the title waits longer after each one
    /// (`TitleMetadata.retryDelay`), across launches.
    func recordMetadataFailure(itemID: String) throws {
        try withMutation(shared: false) { context in
            guard let item = try mutationItem(id: itemID, in: context) else { return }
            item.metadataFailures += 1
            item.metadataRetryAt = mutationClock().addingTimeInterval(TitleMetadata.retryDelay(afterFailures: item.metadataFailures))
            try save(context: context, notify: false)
        }
    }

    /// Release Date sort keys (`TitleMetadata.releaseKey`) for page entries'
    /// titles, following a merged source to its primary. Titles with no
    /// saved row or no known date are absent.
    func releaseKeys(itemIDs: Set<String>) throws -> [String: Date] {
        guard let context, !itemIDs.isEmpty else { return [:] }
        try persistenceFault?(.queryRead)
        let ids = Array(itemIDs)
        let rows = try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { ids.contains($0.id) }))
        let primaries = Array(Set(rows.compactMap(\.mergedIntoID)))
        let primaryRows = try primaries.isEmpty ? [] : context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { primaries.contains($0.id) }))
        let byID = Dictionary((rows + primaryRows).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var keys: [String: Date] = [:]
        for row in rows {
            let title = row.mergedIntoID.flatMap { byID[$0] } ?? row
            if let key = TitleMetadata.releaseKey(date: title.releaseDate, year: title.releaseYear) { keys[row.id] = key }
        }
        return keys
    }

    /// Records that an episode check was attempted for `itemID`, updating `lastEpisodeCheck`
    /// so provider failures or dead titles don't starve the background check queue.
    func recordEpisodeCheckAttempt(itemID: String) throws {
        try withMutation(shared: false) { context in
            guard let item = try mutationItem(id: itemID, in: context) else { return }
            item.lastEpisodeCheck = mutationClock()
            try save(context: context, notify: false)
        }
    }

    /// Series the user is watching, least recently checked first.
    func titlesDueForEpisodeCheck(olderThan interval: TimeInterval, limit: Int) throws -> [StoredMediaItem] {
        let cutoff = Date().addingTimeInterval(-interval)
        return try items(withWatchType: .watching)
            .filter { ["tvseries", "anime", "cartoon", "asiandrama", "ova", "documentary"].contains($0.mediaType.lowercased()) }
            .filter { ($0.lastEpisodeCheck ?? .distantPast) < cutoff }
            .sorted { ($0.lastEpisodeCheck ?? .distantPast) < ($1.lastEpisodeCheck ?? .distantPast) }
            .prefix(limit)
            .map { $0 }
    }

    // MARK: - Notes & rating

    func setUserNote(details: DetailsDto, note: String?) throws {
        try withMutation(shared: false) { context in
            let item = try titleEntry(ensureItem(for: details, in: context), in: context)
            let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines)
            item.userNote = (trimmed?.isEmpty ?? true) ? nil : trimmed
            stamp(item, \.noteUpdatedAt)
            try save(context: context)
        }
    }

    /// Adds `note` under the title's own note. Text the note already holds is
    /// not added again.
    func appendUserNote(details: DetailsDto, note: String) throws {
        let added = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !added.isEmpty else { return }
        try withMutation(shared: false) { context in
            let item = try titleEntry(ensureItem(for: details, in: context), in: context)
            let current = item.userNote ?? ""
            if !current.contains(added) {
                item.userNote = current.isEmpty ? added : current + "\n\n" + added
                stamp(item, \.noteUpdatedAt)
            }
            // A title just added, or facts it lacked, are kept either way.
            if context.hasChanges { try save(context: context) }
        }
    }

    /// Sets or clears (empty `note`) the note on one episode or moment of the title.
    func setSceneNote(details: DetailsDto, season: Int?, episode: Int?, timestampSeconds: Double?, note: String?) throws {
        try withMutation(shared: false) { context in
            let item = try titleEntry(ensureItem(for: details, in: context), in: context)
            let notes = SceneNotes.setting(SceneNotes.decode(item.sceneNotesData), season: season, episode: episode,
                                           timestampSeconds: timestampSeconds, text: note)
            let data = SceneNotes.encode(notes)
            guard data != item.sceneNotesData else { return }
            item.sceneNotesData = data
            try save(context: context)
        }
    }

    /// Files a provider title in the library and returns its item ID: with
    /// `watchType`, in that collection; with nil, as a title that can sit on
    /// pages and hold notes without being in a collection. A title already
    /// here keeps its status when `watchType` is nil.
    @discardableResult
    func addTitle(details: DetailsDto, watchType: WatchType?) throws -> String {
        guard details.type != "Download", details.localDownloadID == nil else { throw PageError.localTitle }
        if let watchType {
            try upsertLibraryEntry(details: details, watchType: watchType)
            let id = try persistedItemID(for: details)
            // A strong match may have folded it into a title already here.
            return try item(id: id)?.mergedIntoID ?? id
        }
        return try withMutation(shared: false) { context in
            let item = try ensureItem(for: details, in: context)
            if context.hasChanges { try save(context: context) }
            return try titleEntry(item, in: context).id
        }
    }

    func setUserRating(details: DetailsDto, rating: Int) throws {
        try withMutation(shared: false) { context in
            let item = try titleEntry(ensureItem(for: details, in: context), in: context)
            item.userRating = min(5, max(0, rating))
            stamp(item, \.ratingUpdatedAt)
            try save(context: context)
        }
    }

    // MARK: - Bulk library edits

    func setWatchType(itemIDs: Set<String>, watchType: WatchType?) throws {
        try withMutation(shared: false) { context in
            // Two sources of one title are one title, changed once.
            var changed = Set<String>()
            for id in itemIDs {
                guard let item = try mutationItem(id: id, in: context) else { continue }
                let title = try titleEntry(item, in: context)
                guard changed.insert(title.id).inserted else { continue }
                title.watchType = watchType
                stamp(title, \.watchTypeUpdatedAt)
            }
            guard !changed.isEmpty else { return }
            try save(context: context)
        }
    }

    /// Puts titles in Favorites or takes them out, in one save. Their watch
    /// status stays, and a title already so is left alone.
    func setFavorite(itemIDs: Set<String>, isFavorite: Bool) throws {
        try withMutation(shared: false) { context in
            var changed = false
            for id in itemIDs {
                guard let item = try mutationItem(id: id, in: context) else { continue }
                let title = try titleEntry(item, in: context)
                guard title.isFavorite != isFavorite else { continue }
                title.isFavorite = isFavorite
                stamp(title, \.favoriteUpdatedAt)
                if isFavorite { try autoMerge(title, in: context) }
                changed = true
            }
            if changed { try save(context: context) }
        }
    }

    private static func customPosition(favorites: Bool) -> ReferenceWritableKeyPath<StoredMediaItem, Double?> {
        favorites ? \.favoriteSortPosition : \.sortPosition
    }

    /// The hand-made places of the titles that have one, for undoing a new
    /// arrangement (`restoreCustomPositions`).
    func customPositions(favorites: Bool) throws -> [String: Double] {
        let placed = try titles().compactMap { title in
            (favorites ? title.favoriteSortPosition : title.sortPosition).map { (title.id, $0) }
        }
        return Dictionary(placed, uniquingKeysWith: { first, _ in first })
    }

    /// Gives `itemIDs` the places they had in `positions`; one without a
    /// place there has none again.
    func restoreCustomPositions(_ positions: [String: Double], for itemIDs: [String], favorites: Bool) throws {
        let places = itemIDs.map { id -> (String, Double?) in (id, positions[id]) }
        try setCustomPositions(Dictionary(places, uniquingKeysWith: { first, _ in first }), favorites: favorites)
    }

    /// Saves a hand-arranged order: `itemIDs` front to back, for Favorites
    /// or for the titles' watch-status collection. An arrangement is not
    /// activity, so "Recent Activity" does not move.
    func setCustomOrder(itemIDs: [String], favorites: Bool) throws {
        let places = itemIDs.enumerated().map { place, id -> (String, Double?) in (id, Double(place)) }
        try setCustomPositions(Dictionary(places, uniquingKeysWith: { first, _ in first }), favorites: favorites)
    }

    private func setCustomPositions(_ positions: [String: Double?], favorites: Bool) throws {
        try withMutation(shared: false) { context in
            let keyPath = Self.customPosition(favorites: favorites)
            var changed = false
            for title in try titles(in: context) {
                guard let position = positions[title.id] else { continue }
                let item = title.item
                if item[keyPath: keyPath] != position {
                    item[keyPath: keyPath] = position
                    changed = true
                }
            }
            if changed { try save(context: context) }
        }
    }

    // MARK: - Backup & restore

    struct LibrarySnapshot: Sendable {
        var items: [BackupDocument.Item]
        var episodes: [BackupDocument.Episode]
        var playback: [BackupDocument.Playback]
        var formatVersion: Int = BackupDocument.currentVersion
        /// nil: the source predates pages, so a restore leaves local pages alone.
        var pages: [BackupDocument.Page]? = nil
    }

    /// Everything the library holds, as plain values. Download placeholder
    /// entries ("Download" type, local paths) are machine-specific and skipped.
    func exportSnapshot() throws -> LibrarySnapshot {
        try Self.exportSnapshot(of: exportableContainer(), files: customPosterFiles, storeName: activeProfileStoreName)
    }

    /// The same for the automatic backups, off the main thread: of the
    /// selected profile (nil), or of another one, which is not switched to.
    func exportSnapshotInBackground(profileStoreName: String? = nil) async throws -> LibrarySnapshot {
        guard !isImporting else { throw ImportError.restoreInProgress }
        let storeName = profileStoreName ?? activeProfileStoreName
        let isSelected = storeName == activeProfileStoreName
        let owner: ModelContainer
        if isSelected { owner = try exportableContainer() } else {
            owner = try ownedContainer(storeName: storeName)
            try persistenceFault?(.snapshotRead)
        }
        let (files, before) = (customPosterFiles, libraryContext)
        let snapshot = try await Task.detached(priority: .utility) {
            try Self.exportSnapshot(of: owner, files: files, storeName: storeName)
        }.value
        // A restore meanwhile replaced what was being read.
        guard !isSelected || libraryContext === before else { throw ImportError.restoreInProgress }
        return snapshot
    }

    private func exportableContainer() throws -> ModelContainer {
        guard let context else { throw ImportError.storeUnavailable }
        // An earlier failed save must not be exported as committed state.
        guard !context.hasChanges, pendingProgress.isEmpty else { throw ImportError.pendingChanges }
        try persistenceFault?(.snapshotRead)
        return context.container
    }

    nonisolated private static func exportSnapshot(of owner: ModelContainer, files: CustomPosterFiles, storeName: String) throws -> LibrarySnapshot {
        let context = ModelContext(owner)
        context.autosaveEnabled = false
        return attachingCustomPosterImages(to: try snapshot(in: context), files: files, storeName: storeName)
    }

    /// History and settings of local downloads stay on this Mac with them,
    /// including rows a deleted download left behind: not exported,
    /// and not removed by a restore.
    /// - Parameter stored: IDs of the library's "Download" rows.
    nonisolated private static func isLocalDownload(_ itemID: String, stored: Set<String>) -> Bool {
        stored.contains(itemID) || LibraryIdentity.isLocalDownload(itemID)
    }

    nonisolated private static func snapshot(in context: ModelContext) throws -> LibrarySnapshot {
        let stored = try context.fetch(FetchDescriptor<StoredMediaItem>())
        let local = Set(stored.filter { $0.mediaType == "Download" }.map(\.id))
        let items = stored
            .filter { $0.mediaType != "Download" && !LibraryIdentity.isLocalDownload($0.id) }
            .map { item in
                BackupDocument.Item(
                    id: item.id, title: item.title, posterURL: item.posterURL, bannerURL: item.bannerURL,
                    providerName: item.providerName, providerURL: item.providerURL, mediaType: item.mediaType,
                    watchTypeRaw: item.watchTypeRaw, isFavorite: item.isFavorite, lastEpisodeData: item.lastEpisodeData,
                    lastSeason: item.lastSeason, lastEpisode: item.lastEpisode, progressSeconds: item.progressSeconds,
                    totalDurationSeconds: item.totalDurationSeconds, lastUpdated: item.lastUpdated, createdAt: item.createdAt,
                    knownEpisodeCount: item.knownEpisodeCount, userNote: item.userNote, userRating: item.userRating,
                    providerID: item.providerID, identityVersion: item.identityVersion,
                    legacyItemID: item.legacyItemID, identityResolution: item.identityResolution,
                    noteUpdatedAt: item.noteUpdatedAt, ratingUpdatedAt: item.ratingUpdatedAt,
                    favoriteUpdatedAt: item.favoriteUpdatedAt, watchTypeUpdatedAt: item.watchTypeUpdatedAt,
                    progressUpdatedAt: item.progressUpdatedAt, lastAudio: item.lastAudio,
                    releaseYear: item.releaseYear, releaseDate: item.releaseDate,
                    runtimeMinutes: item.runtimeMinutes, imdbID: item.imdbID, tmdbID: item.tmdbID,
                    sortPosition: item.sortPosition, favoriteSortPosition: item.favoriteSortPosition,
                    mergedIntoID: item.mergedIntoID,
                    customPoster: CustomPosterReference.id(from: item.customPosterRef).map(CustomPosterReference.make),
                    customPosterSourceURL: item.customPosterSourceURL,
                    customPosterUpdatedAt: item.customPosterRef == nil ? nil : item.customPosterUpdatedAt,
                    sceneNotes: item.sceneNotesData.isEmpty ? nil : SceneNotes.decode(item.sceneNotesData),
                    keptSeparate: item.keptSeparate ? true : nil,
                )
            }
        let episodes = (try context.fetch(FetchDescriptor<EpisodeProgress>())).filter { !isLocalDownload($0.itemID, stored: local) }.map { row in
            BackupDocument.Episode(
                itemID: row.itemID, episodeData: row.episodeData, season: row.season, episode: row.episode,
                positionSeconds: row.positionSeconds, durationSeconds: row.durationSeconds, watched: row.watched,
                updatedAt: row.updatedAt, kind: row.kind, audio: row.audio,
            )
        }
        let playback = (try context.fetch(FetchDescriptor<TitlePlaybackPrefs>())).filter { !isLocalDownload($0.itemID, stored: local) }.map { row in
            BackupDocument.Playback(
                itemID: row.itemID, audioLanguage: row.audioLanguage, subtitleLanguage: row.subtitleLanguage,
                subtitlesOff: row.subtitlesOff, subtitleDelay: row.subtitleDelay, speed: row.speed,
                introStart: row.introStart, introEnd: row.introEnd, updatedAt: row.updatedAt == .distantPast ? nil : row.updatedAt,
                source: row.source, sourceQuality: row.sourceQuality, audioTrackKey: row.audioTrackKey,
            )
        }
        return LibrarySnapshot(items: items, episodes: episodes, playback: playback, pages: try pageSnapshot(in: context))
    }

    /// Pages with their portable entries; downloaded files stay on this Mac.
    nonisolated private static func pageSnapshot(in context: ModelContext) throws -> [BackupDocument.Page] {
        let entries = Dictionary(grouping: try context.fetch(FetchDescriptor<LibraryPageEntry>(sortBy: [SortDescriptor(\.addedAt), SortDescriptor(\.id)]))
            .filter { $0.mediaType != "Download" && !LibraryIdentity.isLocalDownload($0.itemID) }, by: \.pageID)
        return try context.fetch(pageOrder).map { page in
            BackupDocument.Page(id: page.id, name: page.name, createdAt: page.createdAt, sortPosition: page.sortPosition,
                entries: (entries[page.id] ?? []).map { entry in
                    BackupDocument.PageEntry(
                        itemID: entry.itemID, title: entry.title, posterURL: entry.posterURL, bannerURL: entry.bannerURL,
                        providerName: entry.providerName, providerID: entry.providerID, providerURL: entry.providerURL,
                        mediaType: entry.mediaType, episodeData: entry.episodeData, season: entry.season, episode: entry.episode,
                        episodeName: entry.episodeName, episodeThumbnailURL: entry.episodeThumbnailURL, audio: entry.audio,
                        addedAt: entry.addedAt, sortPosition: entry.sortPosition)
                }, pageDescription: page.pageDescription.isEmpty ? nil : page.pageDescription)
        }
    }

    enum ImportMode: Sendable {
        /// Keep existing data; for conflicts the more recently changed side wins.
        case merge
        /// Replace library, history and playback memory with the backup.
        case replace
    }

    enum ImportError: LocalizedError {
        case storeUnavailable
        case pendingChanges
        case restoreInProgress
        case saveFailed(String)
        case identityConflict(String)

        var errorDescription: String? {
            switch self {
            case .storeUnavailable: return "The library database isn't available."
            case .pendingChanges: return "The library has changes that could not be saved. Retry saving before creating a backup."
            case .restoreInProgress: return "A restore is still being applied. Try again when it finishes."
            case .saveFailed(let detail): return "Nothing was changed — saving failed: \(detail)"
            case .identityConflict(let detail): return "The library has conflicting provider identities. \(detail)"
            }
        }
    }

    struct ImportReport: Sendable {
        var equalTimestampConflicts = 0
        var unversionedFieldsPreserved = 0
        /// History/settings entries whose title is in neither the backup nor the library.
        var unownedEntries = 0
        var warnings: [String] {
            var result: [String] = []
            if unownedEntries > 0 { result.append("Kept \(unownedEntries) history or playback entries whose title is missing. They stay hidden until that title is added again.") }
            if equalTimestampConflicts > 0 { result.append("Kept local values for \(equalTimestampConflicts) conflicting fields with equal edit times.") }
            if unversionedFieldsPreserved > 0 { result.append("Kept local values for \(unversionedFieldsPreserved) fields whose edit order could not be established. Replace can apply the complete backup instead.") }
            return result
        }
    }

    nonisolated private static func shouldMerge<T: Equatable>(_ incoming: T, over local: T, updatedAt: Date?, localUpdatedAt: Date?,
                                                              report: inout ImportReport) -> Bool {
        guard let updatedAt, let localUpdatedAt else {
            // Legacy title recency cannot establish a note/rating/progress or
            // playback edit time. Unknown is not an invented oldest timestamp.
            if incoming != local { report.unversionedFieldsPreserved += 1 }
            return false
        }
        if updatedAt > localUpdatedAt { return true }
        if updatedAt == localUpdatedAt, incoming != local { report.equalTimestampConflicts += 1 }
        return false
    }

    /// Applies a snapshot in one transaction: on any failure nothing changes.
    @discardableResult
    func importSnapshot(_ snapshot: LibrarySnapshot, mode: ImportMode) throws -> ImportReport {
        let container = try prepareImport(snapshot)
        let snapshot = materializingCustomPosters(snapshot)
        let report = try Self.applySnapshot(snapshot, mode: mode, container: container, fault: persistenceFault)
        finishImport(container)
        return report
    }

    /// The same transaction as `importSnapshot`, run off the main thread so a
    /// large restore does not freeze the app (10,000 titles with 50,000
    /// history rows take about twelve seconds). Until it returns, this
    /// profile's library refuses other writes and profile changes; playback
    /// positions recorded meanwhile are kept and saved afterwards.
    @discardableResult
    func importSnapshotInBackground(_ snapshot: LibrarySnapshot, mode: ImportMode) async throws -> ImportReport {
        let container = try prepareImport(snapshot)
        let snapshot = materializingCustomPosters(snapshot)
        isImporting = true
        defer { isImporting = false }
        // The fault seam is nil outside tests, which set it before an import
        // starts and never change it while one runs.
        struct FaultSeam: @unchecked Sendable {
            let call: ((PersistenceBoundary) throws -> Void)?
        }
        let fault = FaultSeam(call: persistenceFault)
        let outcome = await Task.detached(priority: .userInitiated) {
            Result { try Self.applySnapshot(snapshot, mode: mode, container: container, fault: fault.call) }
        }.value
        isImporting = false
        if case .success = outcome { finishImport(container) }
        // Positions played meanwhile are saved whether or not the restore
        // succeeded; a failure stays retained and visible like any other.
        do { try flushOwnedProgress(notifyObservers: true) }
        catch { DaemonLog.client("store.progress_after_restore_failed", fields: ["error": error.localizedDescription]) }
        return try outcome.get()
    }

    private func prepareImport(_ snapshot: LibrarySnapshot) throws -> ModelContainer {
        guard !isImporting else { throw ImportError.restoreInProgress }
        guard libraryContext != nil, let container = profileContainer ?? container else { throw ImportError.storeUnavailable }
        try BackupDocument(version: snapshot.formatVersion, createdAt: Date(), appVersion: "restore", items: snapshot.items,
            episodes: snapshot.episodes, playback: snapshot.playback, preferences: [:],
            repositories: [], disabledProviders: [], pages: snapshot.pages).validate()
        try flushPendingProgress()
        return container
    }

    /// The committed restore becomes visible through a fresh context.
    /// Positions retained during a background restore move to it.
    private func finishImport(_ container: ModelContainer) {
        let fresh = ModelContext(container)
        fresh.autosaveEnabled = false
        libraryContext = fresh
        let retained = pendingProgress.values.sorted { $0.order < $1.order }
        pendingProgress.removeAll()
        for pending in retained {
            let key = ProgressKey(owner: ObjectIdentifier(fresh), item: Self.itemID(for: pending.details), episode: pending.episode?.data)
            pendingProgress[key] = PendingProgress(context: fresh, details: pending.details, episode: pending.episode,
                position: pending.position, duration: pending.duration, recordedAt: pending.recordedAt, order: pending.order, notify: true,
                finished: pending.finished)
        }
        version += 1
        galleryVersion &+= 1
        foldMirroredTitlesLogged()
        // A restored backup or an Android import follows the same rule as the library (ADR-0020).
        mergeStrongMatchesLogged()
        movePageEntriesToTitlesLogged()
        addRowsOfPageTitlesLogged()
        tidyCustomPosters()
    }

    /// Merges what a backup says about a title (status, favourite, rating,
    /// notes, places, poster) into the row that holds it here: each field by
    /// its own date.
    nonisolated private static func mergeTitleState(of entry: BackupDocument.Item, into title: StoredMediaItem, versioned: Bool,
                                                    report: inout ImportReport) {
        let noteDate = versioned ? entry.noteUpdatedAt : nil
        let ratingDate = versioned ? entry.ratingUpdatedAt : nil
        let favoriteDate = versioned ? entry.favoriteUpdatedAt : nil
        let watchDate = versioned ? entry.watchTypeUpdatedAt : nil
        if shouldMerge(entry.userNote, over: title.userNote, updatedAt: noteDate, localUpdatedAt: title.noteUpdatedAt, report: &report) {
            title.userNote = entry.userNote
            title.noteUpdatedAt = noteDate
        }
        if let incoming = entry.sceneNotes, !incoming.isEmpty {
            title.sceneNotesData = SceneNotes.encode(SceneNotes.merged(SceneNotes.decode(title.sceneNotesData), incoming))
        }
        if shouldMerge(entry.userRating ?? 0, over: title.userRating, updatedAt: ratingDate, localUpdatedAt: title.ratingUpdatedAt, report: &report) {
            title.userRating = entry.userRating ?? 0
            title.ratingUpdatedAt = ratingDate
        }
        if shouldMerge(entry.isFavorite, over: title.isFavorite, updatedAt: favoriteDate, localUpdatedAt: title.favoriteUpdatedAt, report: &report) {
            title.isFavorite = entry.isFavorite
            title.favoriteUpdatedAt = favoriteDate
        }
        if shouldMerge(entry.watchTypeRaw, over: title.watchTypeRaw, updatedAt: watchDate, localUpdatedAt: title.watchTypeUpdatedAt, report: &report) {
            title.watchTypeRaw = entry.watchTypeRaw
            title.watchTypeUpdatedAt = watchDate
        }
        title.lastUpdated = max(title.lastUpdated, [title.noteUpdatedAt, title.ratingUpdatedAt, title.favoriteUpdatedAt,
            title.watchTypeUpdatedAt].compactMap { $0 }.max() ?? title.lastUpdated)
        if title.watchTypeRaw == entry.watchTypeRaw { title.sortPosition = title.sortPosition ?? entry.sortPosition }
        title.favoriteSortPosition = title.favoriteSortPosition ?? entry.favoriteSortPosition
        // The poster chosen last wins, a later return to the provider's one
        // included; a backup never clears one.
        if let poster = entry.customPoster, CustomPosterReference.id(from: poster) != nil,
           title.customPosterRef == nil && title.customPosterUpdatedAt == nil
            || (entry.customPosterUpdatedAt ?? .distantPast) > (title.customPosterUpdatedAt ?? .distantFuture) {
            title.customPosterRef = poster
            title.customPosterSourceURL = CustomPosterPolicy.portableSource(entry.customPosterSourceURL)
            title.customPosterUpdatedAt = entry.customPosterUpdatedAt
        }
    }

    /// Runs on whichever thread calls it, with a context of its own: every
    /// read and change belongs to this restore alone, so rollback can never
    /// discard another context's progress, preferences or downloads.
    nonisolated private static func applySnapshot(_ snapshot: LibrarySnapshot, mode: ImportMode, container: ModelContainer,
                                                  fault: ((PersistenceBoundary) throws -> Void)?) throws -> ImportReport {
        var report = ImportReport()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        // All reads and mutations belong to this restore alone; rollback may
        // never discard another context's progress, preferences or downloads.
        defer { if context.hasChanges { context.rollback() } }
        try fault?(.restoreRead)
        var existingRows: [String: EpisodeProgress] = [:]
        var existingPrefs: [String: TitlePlaybackPrefs] = [:]
        if mode == .replace {
            // Local downloads stay, with their history and settings: no
            // backup holds those (`isLocalDownload`).
            let local = Set(try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.mediaType == "Download" })).map(\.id))
            // Per-object deletes (not batch deletes) so a failed save can
            // roll the whole restore back.
            for row in try context.fetch(FetchDescriptor<EpisodeProgress>()) {
                if isLocalDownload(row.itemID, stored: local) { existingRows[row.id] = row } else { context.delete(row) }
            }
            for row in try context.fetch(FetchDescriptor<TitlePlaybackPrefs>()) {
                if isLocalDownload(row.itemID, stored: local) { existingPrefs[row.itemID] = row } else { context.delete(row) }
            }
            // Not in backups: what was learned about the replaced library goes with it.
            for row in try context.fetch(FetchDescriptor<LearnedSource>()) { context.delete(row) }
            for row in try context.fetch(FetchDescriptor<TitleSignal>()) { context.delete(row) }
            let restored = Set(snapshot.items.map(\.id))
            for row in try context.fetch(FetchDescriptor<TitleFacts>()) where !restored.contains(row.itemID) { context.delete(row) }
            for item in try context.fetch(FetchDescriptor<StoredMediaItem>()) where item.mediaType != "Download" {
                context.delete(item)
            }
            if snapshot.pages != nil {
                for row in try context.fetch(FetchDescriptor<LibraryPageEntry>()) { context.delete(row) }
                for row in try context.fetch(FetchDescriptor<LibraryPage>()) { context.delete(row) }
            }
        }

        var existingItems: [String: StoredMediaItem] = [:]
        var existingStableItems: [String: StoredMediaItem] = [:]
        var existingByProviderAndURL: [String: [StoredMediaItem]] = [:]
        var existingAddresses: [String: [(id: String, address: TitleAddress)]] = [:]
        if mode == .merge {
            for item in try context.fetch(FetchDescriptor<StoredMediaItem>()) {
                existingItems[item.id] = item
                if item.id.hasPrefix("remote-v2:") {
                    existingByProviderAndURL["\(item.providerName)|\(item.providerURL)", default: []].append(item)
                }
                if let providerID = item.providerID, !providerID.isEmpty, item.mediaType != "Download" {
                    let stable = LibraryIdentity.remote(providerID: providerID, url: item.providerURL)
                    guard existingStableItems[stable] == nil else {
                        throw ImportError.identityConflict("Multiple stored titles have the same provider identity.")
                    }
                    existingStableItems[stable] = item
                }
                if !item.keptSeparate, let address = TitleAddress(item) { existingAddresses[address.key, default: []].append((item.id, address)) }
            }
        }
        var importedItemIDs: [String: String] = [:]
        var insertedFromBackup = Set<String>()
        // Titles here that the backup knows as another title's source.
        var adoptedLinks: [String: String] = [:]
        for entry in snapshot.items where !entry.id.isEmpty {
            // A legacy entry names its provider only by display name: it joins
            // an identified title only when exactly one has that name and URL.
            // Otherwise it stays unresolved under its own key.
            let candidates = entry.providerID == nil ? existingByProviderAndURL["\(entry.providerName)|\(entry.providerURL)"] ?? [] : []
            let legacyMatch = candidates.count == 1 ? candidates.first : nil
            let stableMatch = entry.providerID.flatMap {
                existingStableItems[LibraryIdentity.remote(providerID: $0, url: entry.providerURL)]
            } ?? legacyMatch
            // Saved from another mirror of its provider than the row here.
            let mirrorID: String? = if stableMatch == nil, existingItems[entry.id] == nil, entry.keptSeparate != true,
                let address = TitleAddress(providerID: entry.providerID, url: entry.providerURL, title: entry.title,
                                           year: entry.releaseYear, mediaType: entry.mediaType) {
                existingAddresses[address.key]?.first { $0.address.isSameTitle(as: address) }?.id
            } else { nil }
            // A backup's known installation cannot claim an unknown legacy
            // owner merely because their old display-name key is the same.
            var targetID = stableMatch?.id ?? mirrorID ?? entry.id
            if stableMatch == nil, let providerID = entry.providerID,
               let existing = existingItems[entry.id], existing.providerID == nil {
                targetID = LibraryIdentity.remote(providerID: providerID, url: entry.providerURL)
            }
            importedItemIDs[entry.id] = targetID
            if let item = existingItems[targetID] {
                guard entry.providerID != nil || item.providerID == nil || item.id == legacyMatch?.id else {
                    throw ImportError.identityConflict("This legacy backup does not identify the provider owning an existing title. Its data cannot be merged into that identified title.")
                }
                guard item.providerURL == entry.providerURL || item.id == mirrorID,
                      item.providerID == nil || entry.providerID == nil || item.providerID == entry.providerID else {
                    throw ImportError.identityConflict("The backup key belongs to a different title or provider.")
                }
                // A v1 import cannot erase a stable identity already known locally.
                item.providerID = item.providerID ?? entry.providerID
                let versioned = snapshot.formatVersion >= 2
                if let link = entry.mergedIntoID {
                    // A merged source's own status and notes are blank in the
                    // backup because its title holds them.
                    if item.mergedIntoID == nil, !item.keptSeparate { adoptedLinks[item.id] = link }
                } else {
                    // What belongs to the title goes to the one shown here.
                    let title = item.mergedIntoID.flatMap { existingItems[$0] } ?? item
                    Self.mergeTitleState(of: entry, into: title, versioned: versioned, report: &report)
                }
                let progressDate = versioned ? entry.progressUpdatedAt : nil
                let differs = item.progressSeconds != entry.progressSeconds || item.totalDurationSeconds != entry.totalDurationSeconds
                    || item.lastEpisodeData != entry.lastEpisodeData || item.lastSeason != entry.lastSeason || item.lastEpisode != entry.lastEpisode
                if let progressDate, let localDate = item.progressUpdatedAt {
                    if progressDate > localDate {
                        item.progressSeconds = entry.progressSeconds
                        item.totalDurationSeconds = entry.totalDurationSeconds
                        item.lastEpisodeData = entry.lastEpisodeData
                        item.lastSeason = entry.lastSeason
                        item.lastEpisode = entry.lastEpisode
                        item.lastAudio = entry.lastAudio
                        item.progressUpdatedAt = progressDate
                    } else if progressDate == localDate, differs { report.equalTimestampConflicts += 1 }
                } else if differs { report.unversionedFieldsPreserved += 1 }
                if targetID == entry.id {
                    item.identityVersion = entry.identityVersion ?? item.identityVersion
                    item.legacyItemID = entry.legacyItemID ?? item.legacyItemID
                    item.identityResolution = entry.identityResolution ?? item.identityResolution
                }
                item.lastUpdated = max(item.lastUpdated, item.progressUpdatedAt ?? item.lastUpdated)
                item.createdAt = min(item.createdAt, entry.createdAt)
                item.posterURL = item.posterURL ?? entry.posterURL
                item.bannerURL = item.bannerURL ?? entry.bannerURL
                item.releaseYear = item.releaseYear ?? entry.releaseYear
                item.releaseDate = item.releaseDate ?? entry.releaseDate
                item.runtimeMinutes = item.runtimeMinutes ?? entry.runtimeMinutes
                item.imdbID = item.imdbID ?? entry.imdbID.flatMap(TitleMetadata.imdbID)
                item.tmdbID = item.tmdbID ?? entry.tmdbID.flatMap { $0 > 0 ? $0 : nil }
                if entry.keptSeparate == true, item.mergedIntoID == nil { item.keptSeparate = true }
            } else {
                let item = StoredMediaItem(
                    id: targetID, title: entry.title, posterURL: entry.posterURL, bannerURL: entry.bannerURL,
                    providerName: entry.providerName, providerID: entry.providerID, providerURL: entry.providerURL, mediaType: entry.mediaType,
                    watchType: WatchType(rawValue: entry.watchTypeRaw), isFavorite: entry.isFavorite,
                )
                if targetID == entry.id {
                    item.identityVersion = entry.identityVersion ?? item.identityVersion
                    item.identityResolution = entry.identityResolution ?? item.identityResolution
                }
                item.legacyItemID = entry.legacyItemID ?? (targetID != entry.id ? entry.id : nil)
                item.lastEpisodeData = entry.lastEpisodeData
                item.lastSeason = entry.lastSeason
                item.lastEpisode = entry.lastEpisode
                item.lastAudio = entry.lastAudio
                item.progressSeconds = max(0, entry.progressSeconds)
                item.totalDurationSeconds = max(0, entry.totalDurationSeconds)
                item.lastUpdated = entry.lastUpdated
                item.createdAt = entry.createdAt
                item.releaseYear = entry.releaseYear
                item.releaseDate = entry.releaseDate
                item.runtimeMinutes = entry.runtimeMinutes
                item.imdbID = entry.imdbID.flatMap(TitleMetadata.imdbID)
                item.tmdbID = entry.tmdbID.flatMap { $0 > 0 ? $0 : nil }
                item.sortPosition = entry.sortPosition
                item.favoriteSortPosition = entry.favoriteSortPosition
                // Resolved below, once every imported title has its local ID.
                item.mergedIntoID = entry.mergedIntoID
                item.keptSeparate = entry.keptSeparate == true && entry.mergedIntoID == nil
                item.knownEpisodeCount = max(0, entry.knownEpisodeCount ?? 0)
                if let poster = entry.customPoster, CustomPosterReference.id(from: poster) != nil {
                    item.customPosterRef = poster
                    item.customPosterSourceURL = CustomPosterPolicy.portableSource(entry.customPosterSourceURL)
                    item.customPosterUpdatedAt = entry.customPosterUpdatedAt
                }
                item.userNote = entry.userNote
                item.sceneNotesData = SceneNotes.encode(SceneNotes.merged([], entry.sceneNotes ?? []))
                item.userRating = min(5, max(0, entry.userRating ?? 0))
                if snapshot.formatVersion >= 2 {
                    item.noteUpdatedAt = entry.noteUpdatedAt
                    item.ratingUpdatedAt = entry.ratingUpdatedAt
                    item.favoriteUpdatedAt = entry.favoriteUpdatedAt
                    item.watchTypeUpdatedAt = entry.watchTypeUpdatedAt
                    item.progressUpdatedAt = entry.progressUpdatedAt
                }
                context.insert(item)
                existingItems[targetID] = item
                insertedFromBackup.insert(targetID)
            }
        }

        // A merged source points at its title's local ID.
        for id in insertedFromBackup {
            guard let item = existingItems[id], let link = item.mergedIntoID else { continue }
            item.mergedIntoID = importedItemIDs[link] ?? link
        }
        // A title that is separate here, and in the backup a source of another
        // title, joins the one shown for that title and brings its status along.
        // Not one the user took apart, and not one that is its own source here.
        for (id, link) in adoptedLinks.sorted(by: { $0.key < $1.key }) {
            guard let item = existingItems[id], var title = existingItems[importedItemIDs[link] ?? link] else { continue }
            for _ in 0..<16 {
                guard let next = title.mergedIntoID.flatMap({ existingItems[$0] }), title.id != id else { break }
                title = next
            }
            guard title.id != id, title.mergedIntoID == nil, !title.keptSeparate else { continue }
            Self.absorbTitleState(of: item, into: title)
            for field: ReferenceWritableKeyPath<StoredMediaItem, Date?> in [\.watchTypeUpdatedAt, \.favoriteUpdatedAt, \.ratingUpdatedAt, \.noteUpdatedAt] {
                title[keyPath: field] = [title[keyPath: field], item[keyPath: field]].compactMap { $0 }.max()
            }
            item.mergedIntoID = title.id
        }
        // That title may itself be a source here, merged into another one: each
        // link is followed to the title that is shown. A dangling link (the
        // title is not in this library) or a loop leaves the source standalone.
        let links = existingItems.compactMapValues { item in
            item.mergedIntoID.flatMap { $0 != item.id && existingItems[$0] != nil ? $0 : nil }
        }
        for (id, item) in existingItems where item.mergedIntoID != nil {
            var title = links[id]
            for _ in 0..<16 {
                guard let current = title, let next = links[current] else { break }
                title = next
            }
            if let current = title, links[current] != nil { title = nil }
            if item.mergedIntoID != title { item.mergedIntoID = title }
        }

        // Dependent rows are kept even without a title: they may be legacy
        // data the user can recover, so they are reported instead of pruned.
        var owners = Set(existingItems.keys)
        if mode == .replace {
            for item in try context.fetch(FetchDescriptor<StoredMediaItem>()) where item.mediaType == "Download" { owners.insert(item.id) }
        }
        if mode == .merge {
            for row in try context.fetch(FetchDescriptor<EpisodeProgress>()) { existingRows[row.id] = row }
        }
        for entry in snapshot.episodes where !entry.episodeData.isEmpty && !entry.itemID.isEmpty {
            let itemID = importedItemIDs[entry.itemID] ?? entry.itemID
            if !owners.contains(itemID) { report.unownedEntries += 1 }
            let key = EpisodeProgress.key(itemID: itemID, episodeData: entry.episodeData)
            let row: EpisodeProgress
            if let existing = existingRows[key] {
                guard entry.updatedAt > existing.updatedAt else {
                    if entry.updatedAt == existing.updatedAt,
                       entry.positionSeconds != existing.positionSeconds || entry.durationSeconds != existing.durationSeconds || entry.watched != existing.watched {
                        report.equalTimestampConflicts += 1
                    }
                    continue
                }
                row = existing
            } else {
                row = EpisodeProgress(itemID: itemID, episodeData: entry.episodeData, season: entry.season, episode: entry.episode)
                context.insert(row)
                existingRows[key] = row
            }
            row.kind = entry.kind ?? EpisodeProgress.episodeKind
            row.audio = entry.audio ?? row.audio
            row.positionSeconds = max(0, entry.positionSeconds)
            row.durationSeconds = max(0, entry.durationSeconds)
            row.watched = entry.watched
            row.updatedAt = entry.updatedAt
        }

        if mode == .merge {
            for row in try context.fetch(FetchDescriptor<TitlePlaybackPrefs>()) { existingPrefs[row.itemID] = row }
        }
        for entry in snapshot.playback where !entry.itemID.isEmpty {
            let itemID = importedItemIDs[entry.itemID] ?? entry.itemID
            if !owners.contains(itemID) { report.unownedEntries += 1 }
            let incomingDate = snapshot.formatVersion >= 2 ? entry.updatedAt : nil
            if let existing = existingPrefs[itemID] {
                let incoming = TitlePlaybackSnapshot(audioLanguage: entry.audioLanguage, audioTrackKey: entry.audioTrackKey, subtitleLanguage: entry.subtitleLanguage,
                    subtitlesOff: entry.subtitlesOff, subtitleDelay: entry.subtitleDelay, speed: entry.speed,
                    introStart: entry.introStart, introEnd: entry.introEnd,
                    source: entry.source, sourceQuality: entry.sourceQuality)
                guard Self.shouldMerge(incoming, over: existing.snapshot, updatedAt: incomingDate,
                    localUpdatedAt: existing.updatedAt == .distantPast ? nil : existing.updatedAt,
                    report: &report) else { continue }
            }
            let row = existingPrefs[itemID] ?? TitlePlaybackPrefs(itemID: itemID)
            if row.modelContext == nil { context.insert(row); existingPrefs[itemID] = row }
            row.audioLanguage = entry.audioLanguage
            row.audioTrackKey = entry.audioTrackKey
            row.subtitleLanguage = entry.subtitleLanguage
            row.subtitlesOff = entry.subtitlesOff
            row.subtitleDelay = entry.subtitleDelay
            row.speed = entry.speed
            row.introStart = entry.introStart
            row.introEnd = entry.introEnd
            row.source = entry.source.map(LinkRanker.sourceKey)
            row.sourceQuality = entry.sourceQuality
            row.updatedAt = incomingDate ?? .distantPast
        }

        try applyPages(snapshot.pages ?? [], itemIDs: importedItemIDs, replacing: mode == .replace, in: context)

        do {
            try fault?(.restoreCommit)
            try context.save()
        } catch {
            context.rollback()
            throw ImportError.saveFailed(error.localizedDescription)
        }
        return report
    }
}

// MARK: - Merged titles (ADR-0020)

extension LibraryStore {
    /// The entry a source's title-level state (status, favourite, rating,
    /// note, custom order) lives on: its primary when the source was merged.
    fileprivate func titleEntry(_ item: StoredMediaItem, in context: ModelContext) throws -> StoredMediaItem {
        guard let primaryID = item.mergedIntoID, primaryID != item.id else { return item }
        return try mutationItem(id: primaryID, in: context) ?? item
    }

    /// IDs of every source of the title [itemID] belongs to, that one included.
    fileprivate func sourceIDs(itemID: String, in context: ModelContext) throws -> [String] {
        guard let item = try mutationItem(id: itemID, in: context) else { return [itemID] }
        let primaryID = try titleEntry(item, in: context).id
        let merged = try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.mergedIntoID == primaryID }))
        return Array(Set([itemID, primaryID] + merged.map(\.id)))
    }

    /// Every source of the title [itemID] belongs to, its primary first.
    func titleSources(itemID: String) throws -> [StoredMediaItem] {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        guard let item = try mutationItem(id: itemID, in: context) else { return [] }
        let primary = try titleEntry(item, in: context)
        let primaryID = primary.id
        let merged = try context.fetch(FetchDescriptor<StoredMediaItem>(
            predicate: #Predicate { $0.mergedIntoID == primaryID },
            sortBy: [SortDescriptor(\.lastUpdated, order: .reverse)],
        ))
        return [primary] + merged.filter { $0.id != primaryID }
    }

    func titleSources(details: DetailsDto) throws -> [StoredMediaItem] {
        try titleSources(itemID: persistedItemID(for: details))
    }

    /// Merges the selected titles into one (Library ▸ Select ▸ Merge). The
    /// source last played becomes the primary; when none was, the one last
    /// changed. Returns the primary's ID, or nil when there was nothing to merge.
    @discardableResult
    func mergeTitles(itemIDs: [String]) throws -> String? {
        try withMutation(shared: false) { context in
            let titles = try mergeableTitles(itemIDs, in: context)
            guard titles.count > 1 else { return nil }
            for title in titles where title.keptSeparate { title.keptSeparate = false }
            let primary = try merge(titles, plays: try lastPlays(of: titles, in: context), in: context)
            try save(context: context)
            return primary?.id
        }
    }

    /// The title that `mergeTitles` would keep in front, without merging;
    /// nil when these are one title already.
    func mergePrimary(itemIDs: [String]) throws -> StoredMediaItem? {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let titles = try mergeableTitles(itemIDs, in: context)
        return titles.count > 1 ? primary(of: titles, plays: try lastPlays(of: titles, in: context)) : nil
    }

    private func mergeableTitles(_ itemIDs: [String], in context: ModelContext) throws -> [StoredMediaItem] {
        var titles: [StoredMediaItem] = []
        for id in Set(itemIDs).sorted() {
            guard let item = try mutationItem(id: id, in: context), item.mediaType != "Download" else { continue }
            let title = try titleEntry(item, in: context)
            if !titles.contains(where: { $0.id == title.id }) { titles.append(title) }
        }
        return titles
    }

    /// Takes one source out of its title again. It keeps a copy of the
    /// title's status so it reappears in the same collection, and is never
    /// merged again on its own.
    func separateSource(itemID: String) throws {
        try withMutation(shared: false) { context in
            guard let item = try mutationItem(id: itemID, in: context), let primaryID = item.mergedIntoID,
                  let primary = try mutationItem(id: primaryID, in: context) else { return }
            item.mergedIntoID = nil
            item.keptSeparate = true
            item.watchTypeRaw = primary.watchTypeRaw
            stamp(item, \.watchTypeUpdatedAt)
            try save(context: context)
        }
    }

    /// Merges every strong match already in the library (once the installed
    /// extensions are known, and after a restore): same normalised title, same type, same known year,
    /// except titles the user took apart. Returns the number of sources
    /// merged.
    @discardableResult
    func mergeStrongMatches() throws -> Int {
        var merged = 0
        try withMutation(shared: false) { context in
            let candidates = try titles(in: context)
                .filter { $0.mergedIntoID == nil && $0.releaseYear != nil && ($0.watchTypeRaw != -1 || $0.isFavorite) && !$0.keptSeparate }
                .map(\.item)
            let groups = Dictionary(grouping: candidates.compactMap { item in Self.strongMatchKey(item).map { ($0, item) } }, by: \.0)
                .values.filter { $0.count > 1 }.map { $0.map(\.1) }
            guard !groups.isEmpty else { return }
            let plays = try lastPlays(of: groups.flatMap { $0 }, in: context)
            for members in groups {
                try merge(members, plays: plays, in: context)
                merged += members.count - 1
            }
            if merged > 0 { try save(context: context) }
        }
        if merged > 0 { DaemonLog.client("library.titles_merged", fields: ["sources": String(merged)]) }
        return merged
    }

    /// Merging is housekeeping: a failure is logged and never blocks opening or restoring a library.
    fileprivate func mergeStrongMatchesLogged() {
        do { try mergeStrongMatches() }
        catch { DaemonLog.client("library.merge_failed", fields: ["error": error.localizedDescription]) }
    }

    /// A title whose extension was removed is led by a source that still works,
    /// if it has one, and goes on there where it was left.
    private func leadWithInstalledSourcesLogged() {
        do {
            try withMutation(shared: false) { context in
                let rows = try titles(in: context)
                let sources = Dictionary(grouping: rows.filter { $0.mergedIntoID != nil }, by: \.mergedIntoID)
                let stranded = rows.compactMap { title -> (title: StoredMediaItem, working: [StoredMediaItem])? in
                    guard title.mergedIntoID == nil, let merged = sources[title.id], !isInstalled(title.item) else { return nil }
                    let working = merged.map(\.item).filter { isInstalled($0) }
                    return working.isEmpty ? nil : (title.item, working)
                }
                guard !stranded.isEmpty else { return }
                let plays = try lastPlays(of: stranded.flatMap { [$0.title] + $0.working }, in: context)
                for (title, working) in stranded {
                    guard let chosen = primary(of: working, plays: plays) else { continue }
                    if let play = plays[title.id], play > plays[chosen.id] ?? .distantPast {
                        Self.copyResumePointer(from: title, to: chosen)
                        chosen.progressUpdatedAt = [chosen.progressUpdatedAt, title.progressUpdatedAt].compactMap { $0 }.max()
                        chosen.lastUpdated = max(chosen.lastUpdated, title.lastUpdated)
                    }
                    try promote(chosen, in: context)
                }
                try save(context: context)
                DaemonLog.client("library.sources_led", fields: ["count": String(stranded.count)])
            }
        } catch { DaemonLog.client("library.sources_lead_failed", fields: ["error": error.localizedDescription]) }
    }

    private func isInstalled(_ title: StoredMediaItem) -> Bool {
        installedProviders.contains { title.providerID?.isEmpty == false ? $0.id == title.providerID : $0.name == title.providerName }
    }

    /// Merges [item] with the library titles it strongly matches, if any.
    fileprivate func autoMerge(_ item: StoredMediaItem, in context: ModelContext) throws {
        guard item.mergedIntoID == nil, !item.keptSeparate, item.watchTypeRaw != -1 || item.isFavorite,
              let key = Self.strongMatchKey(item), let year = item.releaseYear else { return }
        let itemID = item.id
        let matches = try context.fetch(FetchDescriptor<StoredMediaItem>(
            predicate: #Predicate { $0.id != itemID && $0.mergedIntoID == nil && $0.releaseYear == year && ($0.watchTypeRaw != -1 || $0.isFavorite) },
        )).filter { !$0.keptSeparate && Self.strongMatchKey($0) == key }
        guard !matches.isEmpty else { return }
        let titles = [item] + matches
        try merge(titles, plays: try lastPlays(of: titles, in: context), in: context)
    }

    /// When each of [titles] was last played, by ID; one never played is
    /// left out. `progressUpdatedAt` alone doesn't say: clearing a position
    /// stamps it too.
    private func lastPlays(of titles: [StoredMediaItem], in context: ModelContext) throws -> [String: Date] {
        var plays: [String: Date] = [:]
        for title in titles where title.progressSeconds > 0 { plays[title.id] = title.progressUpdatedAt ?? title.lastUpdated }
        let ids = titles.map(\.id)
        let rows = try context.fetch(FetchDescriptor<EpisodeProgress>(
            predicate: #Predicate { ids.contains($0.itemID) && ($0.positionSeconds > 0 || $0.watched) },
        ))
        for row in rows { plays[row.itemID] = max(plays[row.itemID] ?? row.updatedAt, row.updatedAt) }
        return plays
    }

    /// The one of [titles] last played, so its position stays in sight; when
    /// none was played, the one last changed. A source whose extension is gone
    /// leads only when all are gone: the title's card opens the one in front.
    private func primary(of titles: [StoredMediaItem], plays: [String: Date]) -> StoredMediaItem? {
        func activity(_ item: StoredMediaItem) -> Date { max(item.lastUpdated, item.progressUpdatedAt ?? .distantPast) }
        // Empty until the engine has listed its providers.
        let usable = titles.filter { isInstalled($0) }
        let candidates = usable.isEmpty ? titles : usable
        let played = candidates.filter { plays[$0.id] != nil }.max { (plays[$0.id] ?? .distantPast) < (plays[$1.id] ?? .distantPast) }
        return played ?? candidates.max { activity($0) < activity($1) }
    }

    /// Folds [titles] (each a primary) into the `primary(of:plays:)` of them, and returns it.
    @discardableResult
    private func merge(_ titles: [StoredMediaItem], plays: [String: Date], in context: ModelContext) throws -> StoredMediaItem? {
        guard let primary = self.primary(of: titles, plays: plays) else { return nil }
        for source in titles where source.id != primary.id {
            Self.absorbTitleState(of: source, into: primary)
            for field: ReferenceWritableKeyPath<StoredMediaItem, Date?> in [\.watchTypeUpdatedAt, \.favoriteUpdatedAt, \.ratingUpdatedAt, \.noteUpdatedAt] {
                stamp(primary, field)
                stamp(source, field)
            }
            try repoint(from: source.id, to: primary, in: context)
            source.mergedIntoID = primary.id
        }
        return primary
    }

    /// Recording progress on a merged source makes it the title's primary.
    fileprivate func promote(_ source: StoredMediaItem, in context: ModelContext) throws {
        guard let oldID = source.mergedIntoID else { return }
        source.mergedIntoID = nil
        guard let old = try mutationItem(id: oldID, in: context), old.id != source.id else { return }
        source.watchTypeRaw = old.watchTypeRaw
        source.watchTypeUpdatedAt = old.watchTypeUpdatedAt
        source.isFavorite = old.isFavorite
        source.favoriteUpdatedAt = old.favoriteUpdatedAt
        source.userRating = old.userRating
        source.ratingUpdatedAt = old.ratingUpdatedAt
        source.userNote = old.userNote
        source.sceneNotesData = old.sceneNotesData
        source.noteUpdatedAt = old.noteUpdatedAt
        source.sortPosition = old.sortPosition
        source.favoriteSortPosition = old.favoriteSortPosition
        source.createdAt = min(source.createdAt, old.createdAt)
        source.releaseYear = source.releaseYear ?? old.releaseYear
        Self.absorbFacts(of: old, into: source)
        Self.handOverPoster(of: old, to: source)
        Self.clearTitleState(old)
        try repoint(from: old.id, to: source, in: context)
        old.mergedIntoID = source.id
    }

    /// The title's other sources, and its places on pages, follow its new primary.
    private func repoint(from oldID: String, to primary: StoredMediaItem, in context: ModelContext) throws {
        for sibling in try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.mergedIntoID == oldID })) {
            sibling.mergedIntoID = primary.id
        }
        for entry in try context.fetch(FetchDescriptor<LibraryPageEntry>(predicate: #Predicate { $0.itemID == oldID })) {
            try move(entry, to: primary, in: context)
        }
    }

    /// Puts a page entry under the title that is shown. A page lists a title
    /// once, where it was first added. An episode keeps the address it was
    /// saved from: only that source knows it.
    private func move(_ entry: LibraryPageEntry, to primary: StoredMediaItem, in context: ModelContext) throws {
        let key = LibraryPageEntry.key(pageID: entry.pageID, itemID: primary.id, episodeData: entry.episodeData)
        if let kept = try context.fetch(FetchDescriptor<LibraryPageEntry>(predicate: #Predicate { $0.id == key })).first {
            guard kept !== entry else { return }
            kept.addedAt = min(kept.addedAt, entry.addedAt)
            kept.sortPosition = kept.sortPosition ?? entry.sortPosition
            context.delete(entry)
            return
        }
        entry.itemID = primary.id
        entry.id = key
        if !entry.isEpisode {
            entry.providerName = primary.providerName
            entry.providerID = primary.providerID
            entry.providerURL = primary.providerURL
            entry.mediaType = primary.mediaType
        }
        Self.fillMissingArtwork(of: entry, poster: primary.posterURL, banner: primary.bannerURL)
    }

    /// Entries that an earlier version, or a backup, left at a source that
    /// was merged into another title. Housekeeping, like the merging itself.
    private func movePageEntriesToTitlesLogged() {
        do {
            try withMutation(shared: false) { context in
                let sources = try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { $0.mergedIntoID != nil }))
                let primaryIDs = Dictionary(sources.compactMap { item in item.mergedIntoID.map { (item.id, $0) } }, uniquingKeysWith: { first, _ in first })
                guard !primaryIDs.isEmpty else { return }
                let stray = try context.fetch(FetchDescriptor<LibraryPageEntry>()).filter { primaryIDs[$0.itemID] != nil }
                var moved = 0
                for entry in stray {
                    guard let id = primaryIDs[entry.itemID], id != entry.itemID, let primary = try mutationItem(id: id, in: context) else { continue }
                    try move(entry, to: primary, in: context)
                    moved += 1
                }
                guard moved > 0 else { return }
                try save(context: context)
                DaemonLog.client("library.page_entries_moved", fields: ["count": String(moved)])
            }
        } catch { DaemonLog.client("library.page_entries_failed", fields: ["error": error.localizedDescription]) }
    }

    /// A title on a page has a row like any other title, outside every watch
    /// list, for its release date and the other facts the background fill
    /// learns (`setPageMembership` makes it). Pages of an earlier version, or
    /// of a backup, get theirs here.
    private func addRowsOfPageTitlesLogged() {
        do {
            try withMutation(shared: false) { context in
                let entries = try context.fetch(FetchDescriptor<LibraryPageEntry>())
                let ids = Array(Set(entries.map(\.itemID)))
                guard !ids.isEmpty else { return }
                var known = Set(try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { ids.contains($0.id) })).map(\.id))
                var added = 0
                for entry in entries where !known.contains(entry.itemID) && entry.mediaType != "Download" {
                    let details = detailsPreview(for: entry)
                    // An ID from before provider identities may be another
                    // row's title now: a second row would be in its way.
                    guard try resolvedItemID(for: details, in: context) == entry.itemID else { continue }
                    known.insert(entry.itemID)
                    _ = newItem(id: entry.itemID, from: details, in: context)
                    added += 1
                }
                guard added > 0 else { return }
                try save(context: context)
                DaemonLog.client("library.page_titles_added", fields: ["count": String(added)])
            }
        } catch { DaemonLog.client("library.page_titles_failed", fields: ["error": error.localizedDescription]) }
    }

    /// Conflict rules of ADR-0020: the most active status, favourite if any
    /// source is, the most recently changed rating, both notes.
    nonisolated static func absorbTitleState(of source: StoredMediaItem, into primary: StoredMediaItem) {
        if statusRank(source.watchTypeRaw) < statusRank(primary.watchTypeRaw) {
            primary.watchTypeRaw = source.watchTypeRaw
            primary.sortPosition = nil
        }
        if source.isFavorite, !primary.isFavorite {
            primary.isFavorite = true
            primary.favoriteSortPosition = primary.favoriteSortPosition ?? source.favoriteSortPosition
        }
        if source.userRating > 0, primary.userRating == 0 || (source.ratingUpdatedAt ?? .distantPast) > (primary.ratingUpdatedAt ?? .distantPast) {
            primary.userRating = source.userRating
        }
        switch (primary.userNote, source.userNote) {
        case (nil, let note?): primary.userNote = note
        case (let mine?, let theirs?) where mine != theirs: primary.userNote = mine + "\n\n" + theirs
        default: break
        }
        if !source.sceneNotesData.isEmpty {
            primary.sceneNotesData = SceneNotes.encode(SceneNotes.merged(SceneNotes.decode(primary.sceneNotesData),
                                                                         SceneNotes.decode(source.sceneNotesData)))
        }
        primary.createdAt = min(primary.createdAt, source.createdAt)
        primary.releaseYear = primary.releaseYear ?? source.releaseYear
        absorbFacts(of: source, into: primary)
        primary.posterURL = primary.posterURL ?? source.posterURL
        primary.bannerURL = primary.bannerURL ?? source.bannerURL
        // A poster the user chose for either source becomes the title's.
        if primary.customPosterRef == nil { handOverPoster(of: source, to: primary) }
        clearTitleState(source)
    }

    /// Moves a chosen poster to the source that shows the title now. When
    /// both have one, the one chosen last stays.
    nonisolated private static func handOverPoster(of source: StoredMediaItem, to kept: StoredMediaItem) {
        guard source.customPosterRef != nil else { return }
        if kept.customPosterRef == nil
            || (source.customPosterUpdatedAt ?? .distantPast) > (kept.customPosterUpdatedAt ?? .distantPast) {
            kept.customPosterRef = source.customPosterRef
            kept.customPosterSourceURL = source.customPosterSourceURL
            kept.customPosterUpdatedAt = source.customPosterUpdatedAt
        }
        source.customPosterRef = nil
        source.customPosterSourceURL = nil
        source.customPosterUpdatedAt = nil
    }

    /// Release facts another source of the same title already learned fill
    /// the gaps of the one that keeps them.
    nonisolated static func absorbFacts(of source: StoredMediaItem, into primary: StoredMediaItem) {
        primary.releaseDate = primary.releaseDate ?? source.releaseDate
        primary.runtimeMinutes = primary.runtimeMinutes ?? source.runtimeMinutes
        primary.imdbID = primary.imdbID ?? source.imdbID
        primary.tmdbID = primary.tmdbID ?? source.tmdbID
    }

    /// A merged source shows nowhere on its own: every library query keys on these.
    nonisolated static func clearTitleState(_ item: StoredMediaItem) {
        item.watchTypeRaw = -1
        item.isFavorite = false
        item.userRating = 0
        item.userNote = nil
        item.sceneNotesData = ""
        item.sortPosition = nil
        item.favoriteSortPosition = nil
    }

    /// Watching > On Hold > Plan to Watch > Completed > Dropped > not in the library.
    nonisolated static func statusRank(_ raw: Int) -> Int {
        switch WatchType(rawValue: raw) {
        case .watching: return 0
        case .onHold: return 1
        case .planToWatch: return 2
        case .completed: return 3
        case .dropped: return 4
        case nil: return 5
        }
    }

    /// Same normalised title, type family and known year; nil when a title
    /// cannot be matched strongly (no year, a download, a live channel).
    static func strongMatchKey(_ item: StoredMediaItem) -> String? {
        guard let year = item.releaseYear, year > 0, let family = typeFamily(item.mediaType) else { return nil }
        let title = normalizedTitle(item.title)
        return title.isEmpty ? nil : "\(title)|\(year)|\(family)"
    }

    nonisolated static func typeFamily(_ mediaType: String) -> String? {
        switch mediaType.lowercased() {
        case "movie", "animemovie": return "movie"
        case "tvseries", "anime", "ova", "cartoon", "asiandrama", "documentary": return "series"
        default: return nil
        }
    }

    /// Entries that look like one title and aren't merged yet, for the user to
    /// decide about: titles of the library, and those only played, rated or
    /// put on a page when one of the library is among them.
    struct DuplicateGroup {
        enum Match: String, CaseIterable {
            /// The same address at two mirrors of one provider.
            case address = "same_address"
            case externalID = "same_tmdb_or_imdb_id"
            case titleAndYear = "strong_with_year"
            case titleAndType = "title_and_type"
        }
        let match: Match
        let items: [StoredMediaItem]
    }

    func duplicateGroups() throws -> [DuplicateGroup] {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let rows = try context.fetch(FetchDescriptor<StoredMediaItem>(sortBy: [SortDescriptor(\.title), SortDescriptor(\.id)]))
        let ids = Set(rows.map(\.id))
        let titles = rows.filter { row in
            row.mediaType != "Download" && PlaybackKind.catalogue(row.mediaType) != .live && row.mergedIntoID.map { !ids.contains($0) || $0 == row.id } ?? true
        }
        func family(_ item: StoredMediaItem) -> String { Self.typeFamily(item.mediaType) ?? item.mediaType.lowercased() }
        func keys(_ item: StoredMediaItem, _ match: DuplicateGroup.Match) -> [String] {
            switch match {
            case .address:
                return TitleAddress(item).map { TitleAddress.holdsLongID($0.place) ? ["\($0.key)|\($0.family)"] : [] } ?? []
            case .externalID:
                return [item.tmdbID.map { "tmdb|\(family(item))|\($0)" }, item.imdbID.map { "imdb|\($0)" }].compactMap { $0 }
            case .titleAndYear:
                return [Self.strongMatchKey(item)].compactMap { $0 }
            case .titleAndType:
                let title = Self.normalizedTitle(item.title)
                return title.isEmpty ? [] : ["\(title)|\(family(item))"]
            }
        }
        var groups: [DuplicateGroup] = []
        var reported: [Set<String>] = []
        for match in DuplicateGroup.Match.allCases {
            var buckets: [String: [StoredMediaItem]] = [:]
            var order: [String] = []
            for title in titles {
                for key in keys(title, match) {
                    if buckets[key] == nil { order.append(key) }
                    buckets[key, default: []].append(title)
                }
            }
            for items in order.compactMap({ buckets[$0] }) where items.count > 1 {
                guard items.contains(where: { $0.watchType != nil || $0.isFavorite }) else { continue }
                // Two shows of one name that TMDB tells apart aren't duplicates.
                if match == .titleAndType, Set(items.compactMap(\.tmdbID)).count == items.count { continue }
                let members = Set(items.map(\.id))
                guard !reported.contains(where: { members.isSubset(of: $0) }) else { continue }
                reported.append(members)
                groups.append(.init(match: match, items: items))
            }
        }
        return groups
    }

    /// Case, accents, punctuation and a trailing "(2009)" do not tell titles apart.
    nonisolated static func normalizedTitle(_ title: String) -> String {
        let folded = title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
        var words = folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        if words.count > 1, let last = words.last, last.count == 4, let year = Int(last), (1900...2100).contains(year) {
            words.removeLast()
        }
        return words.joined(separator: " ")
    }
}

// MARK: - Library pages (ADR-0021)

extension LibraryStore {
    /// Restores pages into [context]. A page already here (same ID, or else
    /// the same name) gains the entries it lacks; any other page is added
    /// after the local ones. Entries follow their title's local ID.
    nonisolated fileprivate static func applyPages(_ pages: [BackupDocument.Page], itemIDs: [String: String],
                                                   replacing: Bool, in context: ModelContext) throws {
        guard !pages.isEmpty else { return }
        // A replace has already deleted the local pages in this transaction.
        let local = replacing ? [] : try context.fetch(FetchDescriptor<LibraryPage>())
        var byID = Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) })
        var byName = Dictionary(local.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        var keys = replacing ? [] : Set(try context.fetch(FetchDescriptor<LibraryPageEntry>()).map(\.id))
        var position = local.map(\.sortPosition).max() ?? 0
        for incoming in pages {
            let page: LibraryPage
            if let existing = byID[incoming.id] ?? byName[incoming.name.lowercased()] {
                page = existing
                if page.pageDescription.isEmpty, let description = incoming.pageDescription {
                    page.pageDescription = LibraryPagePolicy.normalizedDescription(description)
                }
            } else {
                position += 1
                page = LibraryPage(id: incoming.id, name: incoming.name, createdAt: incoming.createdAt, sortPosition: position)
                page.pageDescription = LibraryPagePolicy.normalizedDescription(incoming.pageDescription ?? "")
                context.insert(page)
                byID[page.id] = page
                byName[page.name.lowercased()] = page
            }
            for entry in incoming.entries {
                let itemID = itemIDs[entry.itemID] ?? entry.itemID
                let key = LibraryPageEntry.key(pageID: page.id, itemID: itemID, episodeData: entry.episodeData)
                guard keys.insert(key).inserted else { continue }
                let row = LibraryPageEntry(pageID: page.id, itemID: itemID, details: DetailsDto(
                    provider: entry.providerName, providerId: entry.providerID, url: entry.providerURL, name: entry.title,
                    type: entry.mediaType, posterUrl: entry.posterURL, backgroundPosterUrl: entry.bannerURL
                ), episode: entry.episodeData.map {
                    EpisodeDto(data: $0, name: entry.episodeName, season: entry.season, episode: entry.episode,
                               posterUrl: entry.episodeThumbnailURL, description: nil, score: nil, date: nil,
                               runTimeMinutes: nil, audio: entry.audio)
                }, addedAt: entry.addedAt)
                row.sortPosition = entry.sortPosition.flatMap { $0.isFinite ? $0 : nil }
                context.insert(row)
            }
        }
    }

    enum PageError: LocalizedError, Equatable {
        case emptyName
        case duplicateName(String)
        case pageNotFound
        case localTitle
        case entryNotFound
        case duplicateEntry

        var errorDescription: String? {
            switch self {
            case .emptyName: return "Give the page a name."
            case .duplicateName(let name): return "You already have a page named “\(name)”."
            case .pageNotFound: return "That page no longer exists."
            case .localTitle: return "Downloaded files can't be added to pages. Add the title from its provider instead."
            case .entryNotFound: return "That entry is not on this page."
            case .duplicateEntry: return "An entry is listed more than once."
            }
        }
    }

    /// Pages in sidebar order, with how many titles and episodes each holds.
    func pages() throws -> [LibraryPageSummary] {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return try context.fetch(Self.pageOrder).map { try summary(of: $0, in: context) }
    }

    func page(id: String) throws -> LibraryPageSummary? {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return try pageRow(id: id, in: context).map { try summary(of: $0, in: context) }
    }

    /// A page's entries in its order: entries added since it was arranged
    /// by hand first, newest first, then the arranged ones in their order.
    func pageEntries(pageID: String) throws -> [LibraryPageEntry] {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return Self.ordered(try context.fetch(FetchDescriptor<LibraryPageEntry>(
            predicate: #Predicate { $0.pageID == pageID },
            sortBy: [SortDescriptor(\.addedAt, order: .reverse), SortDescriptor(\.id)],
        )))
    }

    /// Stable: unplaced entries keep their newest-first order ahead of the placed ones.
    private static func ordered(_ entries: [LibraryPageEntry]) -> [LibraryPageEntry] {
        let unplaced = entries.filter { $0.sortPosition == nil }
        let placed = entries.enumerated().filter { $0.element.sortPosition != nil }
            .sorted { first, second in
                let a = first.element.sortPosition ?? 0
                let b = second.element.sortPosition ?? 0
                return a != b ? a < b : first.offset < second.offset
            }
            .map { $0.element }
        return unplaced + placed
    }

    /// Arranges a page by hand: `orderedEntryIDs` first, in that order, then
    /// the page's other entries in their current order. Every ID must be an
    /// entry of the page.
    func reorderPageEntries(pageID: String, orderedEntryIDs: [String]) throws {
        try withMutation(shared: false) { context in
            guard try pageRow(id: pageID, in: context) != nil else { throw PageError.pageNotFound }
            let current = Self.ordered(try context.fetch(FetchDescriptor<LibraryPageEntry>(
                predicate: #Predicate { $0.pageID == pageID },
                sortBy: [SortDescriptor(\.addedAt, order: .reverse), SortDescriptor(\.id)],
            )))
            let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
            var seen = Set<String>()
            for id in orderedEntryIDs {
                guard byID[id] != nil else { throw PageError.entryNotFound }
                guard seen.insert(id).inserted else { throw PageError.duplicateEntry }
            }
            let arranged = orderedEntryIDs.compactMap { byID[$0] } + current.filter { !seen.contains($0.id) }
            for (index, entry) in arranged.enumerated() where entry.sortPosition != Double(index + 1) {
                entry.sortPosition = Double(index + 1)
            }
            guard context.hasChanges else { return }
            try save(context: context)
        }
    }

    /// Creates a page at the end of the sidebar and returns its ID.
    @discardableResult
    func createPage(named rawName: String, description: String = "") throws -> String {
        try withMutation(shared: false) { context in
            let name = try uniqueName(rawName, excluding: nil, in: context)
            let last = try context.fetch(Self.pageOrder).last?.sortPosition ?? 0
            let page = LibraryPage(name: name, sortPosition: last + 1)
            page.pageDescription = LibraryPagePolicy.normalizedDescription(description)
            context.insert(page)
            try save(context: context)
            return page.id
        }
    }

    func renamePage(id: String, to rawName: String) throws {
        try withMutation(shared: false) { context in
            guard let page = try pageRow(id: id, in: context) else { throw PageError.pageNotFound }
            let name = try uniqueName(rawName, excluding: id, in: context)
            guard name != page.name else { return }
            page.name = name
            try save(context: context)
        }
    }

    /// Deletes the page and its entries. The titles themselves, their
    /// history and status are untouched.
    func deletePage(id: String) throws {
        try withMutation(shared: false) { context in
            guard let page = try pageRow(id: id, in: context) else { return }
            try remove(context.fetch(FetchDescriptor<LibraryPageEntry>(predicate: #Predicate { $0.pageID == id })), in: context)
            context.delete(page)
            try save(context: context)
        }
    }

    /// Sidebar drag-to-reorder: `List.onMove` semantics.
    func movePages(fromOffsets source: IndexSet, toOffset destination: Int) throws {
        try withMutation(shared: false) { context in
            var pages = try context.fetch(Self.pageOrder)
            pages.move(fromOffsets: source, toOffset: destination)
            for (index, page) in pages.enumerated() where page.sortPosition != Double(index + 1) {
                page.sortPosition = Double(index + 1)
            }
            guard context.hasChanges else { return }
            try save(context: context)
        }
    }

    /// IDs of the pages that hold this title (`episode` nil) or this episode.
    func pageIDs(containing details: DetailsDto, episode: EpisodeDto? = nil) throws -> Set<String> {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let entries = try pageEntries(of: resolvedItemID(for: details, in: context), episode: episode, in: context)
        return Set(entries.map(\.pageID))
    }

    /// The title's entries on any page, whichever of its sources they were
    /// added from. An episode is also found by its season and number, as
    /// providers change its data.
    private func pageEntries(of itemID: String, episode: EpisodeDto?, in context: ModelContext) throws -> [LibraryPageEntry] {
        let ids = try sourceIDs(itemID: itemID, in: context)
        return try context.fetch(FetchDescriptor<LibraryPageEntry>(predicate: #Predicate { ids.contains($0.itemID) })).filter { entry in
            guard let episode else { return !entry.isEpisode }
            guard entry.isEpisode else { return false }
            return entry.episodeData == episode.data || entry.season != nil && entry.episode != nil && entry.season == episode.season
                && entry.episode == episode.episode && EpisodeHistory.isSameEdition(entry.audio, episode.audio)
        }
    }

    /// Adds the title (`episode` nil) or the episode to a page, or removes it.
    func setPageMembership(pageID: String, details: DetailsDto, episode: EpisodeDto? = nil, isMember: Bool) throws {
        guard details.type != "Download", details.localDownloadID == nil else { throw PageError.localTitle }
        try withMutation(shared: false) { context in
            guard try pageRow(id: pageID, in: context) != nil else { throw PageError.pageNotFound }
            let itemID = try resolvedItemID(for: details, in: context)
            let existing = try pageEntries(of: itemID, episode: episode, in: context).filter { $0.pageID == pageID }
            guard isMember == existing.isEmpty else { return }
            if isMember {
                let entry = LibraryPageEntry(pageID: pageID, itemID: itemID, details: details, episode: episode)
                context.insert(entry)
                let item = try ensureItem(for: details, in: context)
                if item.mergedIntoID != nil {
                    try move(entry, to: try titleEntry(item, in: context), in: context)
                }
            } else {
                try remove(existing, in: context)
            }
            try save(context: context)
        }
    }

    func removePageEntry(id: String) throws {
        try withMutation(shared: false) { context in
            guard let entry = try context.fetch(FetchDescriptor<LibraryPageEntry>(predicate: #Predicate { $0.id == id })).first else { return }
            try remove([entry], in: context)
            try save(context: context)
        }
    }

    /// Takes entries off their pages, and the rows of titles that nothing
    /// else keeps: only their place on a page put them in the store.
    private func remove(_ entries: [LibraryPageEntry], in context: ModelContext) throws {
        let removed = Set(entries.map(\.id))
        let titles = Array(Set(entries.map(\.itemID)))
        let staying = Set(try context.fetch(FetchDescriptor<LibraryPageEntry>(predicate: #Predicate { titles.contains($0.itemID) }))
            .filter { !removed.contains($0.id) }.map(\.itemID))
        for item in try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate { titles.contains($0.id) }))
        where !staying.contains(item.id) && item.progressUpdatedAt == nil && item.progressSeconds == 0 && item.lastEpisodeData == nil {
            let id = item.id
            guard try !hasIndependentUserData(item, in: context),
                  try context.fetchCount(FetchDescriptor<EpisodeProgress>(predicate: #Predicate { $0.itemID == id })) == 0 else { continue }
            // What its page said stays only for a title that was opened.
            if try context.fetchCount(FetchDescriptor<TitleSignal>(predicate: #Predicate { $0.itemID == id })) == 0,
               let facts = try facts(itemID: id, in: context) { context.delete(facts) }
            context.delete(item)
        }
        for entry in entries { context.delete(entry) }
    }

    /// The details a page entry opens and plays: its saved title, without
    /// loading the provider's page.
    func detailsPreview(for entry: LibraryPageEntry) -> DetailsDto {
        DetailsDto(
            provider: entry.providerName, providerId: entry.providerID, url: entry.providerURL, name: entry.title,
            type: entry.mediaType, posterUrl: entry.posterURL, backgroundPosterUrl: entry.bannerURL
        )
    }

    /// Plays a saved episode, resuming it when it was left part-way through.
    /// The player opens at once and the provider's episode list loads behind
    /// its spinner; a renamed episode is found again by season and number.
    func playPageEpisode(_ entry: LibraryPageEntry, appState: AppState) {
        guard let data = entry.episodeData else { return }
        let (itemID, season, number, audio) = (entry.itemID, entry.season, entry.episode, entry.audio)
        openAndPlay(entry.title, provider: entry.providerID ?? entry.providerName, url: entry.providerURL, appState: appState,
                    savedData: { _ in data }) { store, details in
            let episode = try Self.resumeEpisode(in: details, data: data, season: season, episode: number, audio: audio)
            let progress = try store.episodeProgress(itemID: itemID, episodes: details.episodes)[episode.data]
            return (episode, progress?.isResumable == true ? progress?.positionSeconds : nil)
        }
    }

    /// Opens the player at once and loads the title's page behind its
    /// spinner; `start` picks the episode and position from the page.
    /// - Parameter savedData: the data it will probably play, known before the
    ///   page has loaded.
    private func openAndPlay(_ title: String, provider: String, url: String, appState: AppState,
                             savedData: @escaping @MainActor (LibraryStore) async -> String?,
                             start pick: @escaping @MainActor (LibraryStore, DetailsDto) throws -> (episode: EpisodeDto?, position: Double?)) {
        guard !AppLock.shared.isLocked else { return }
        let owner: ProfileOperationContext
        do { owner = try captureProfileOperation() }
        catch { appState.presentError("Couldn't play: \(error.localizedDescription)"); return }
        startPlay(title, needsEngine: true, appState: appState) { [weak self] start in
            guard let self else { return }
            let data = await savedData(self)
            let current = { self.owns(owner) && start.isCurrent() }
            guard current() else { return }
            let search = TitleWarmup.shared.startSearch(provider: provider, detailsURL: url, data: data)
            defer { TitleWarmup.shared.end(search) }
            do {
                let details = try await DaemonClient.shared.details(provider: provider, url: url)
                guard details.type != "Download", details.localDownloadID == nil else { throw ResumeError.invalidRemoteDetails }
                guard current() else { return }
                TitleWarmup.shared.pageLoaded(search, details: details)
                let (episode, position) = try pick(self, details)
                await start.play(details, episode, position)
            } catch {
                guard current(), !(error is CancellationError) else { return }
                start.report("Couldn't play \(title): \(error.localizedDescription)")
            }
        }
    }

    /// Plays a finished download from its file.
    static func playLocalFile(_ record: DownloadRecord, resumeAt: Double?, appState: AppState) {
        let details = details(ofDownload: record)
        let file = record.destinationURL
        Task {
            await appState.player.play(details: details, episode: nil, resumeAt: resumeAt,
                                       preferences: UserPreferences.shared, localMediaURL: file)
        }
    }

    static func details(ofDownload record: DownloadRecord) -> DetailsDto {
        var details = DetailsDto(provider: record.provider, url: record.destinationPath, name: record.title, type: "Download",
                                 durationMinutes: record.durationSeconds.map { Int($0 / 60) })
        details.localDownloadID = record.id
        return details
    }

    nonisolated private static var pageOrder: FetchDescriptor<LibraryPage> {
        FetchDescriptor(sortBy: [SortDescriptor(\.sortPosition), SortDescriptor(\.createdAt)])
    }

    private func pageRow(id: String, in context: ModelContext) throws -> LibraryPage? {
        try context.fetch(FetchDescriptor<LibraryPage>(predicate: #Predicate { $0.id == id })).first
    }

    private func summary(of page: LibraryPage, in context: ModelContext) throws -> LibraryPageSummary {
        let id = page.id
        let titles = try context.fetchCount(FetchDescriptor<LibraryPageEntry>(predicate: #Predicate { $0.pageID == id && $0.episodeData == nil }))
        let all = try context.fetchCount(FetchDescriptor<LibraryPageEntry>(predicate: #Predicate { $0.pageID == id }))
        return LibraryPageSummary(id: id, name: page.name, titleCount: titles, episodeCount: all - titles,
                                  pageDescription: page.pageDescription)
    }

    /// Page names are unique, ignoring case, so the sidebar and menus are unambiguous.
    private func uniqueName(_ rawName: String, excluding pageID: String?, in context: ModelContext) throws -> String {
        guard let name = LibraryPage.normalizedName(rawName) else { throw PageError.emptyName }
        let clash = try context.fetch(FetchDescriptor<LibraryPage>()).contains {
            $0.id != pageID && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
        }
        if clash { throw PageError.duplicateName(name) }
        return name
    }
}

// MARK: - Shot gallery (ADR-0024)

/// Which stills a gallery screen shows.
enum GalleryScope: Hashable, Sendable {
    /// Every still of the profile.
    case all
    /// Stills on no board.
    case unsorted
    case board(String)
}

extension LibraryStore {
    enum GalleryError: LocalizedError {
        case emptyName
        case duplicateName(String)
        case boardNotFound
        case stillNotFound
        case tooDeep
        case invalidMove
        case imageUnreadable
        case notAnExport

        var errorDescription: String? {
            switch self {
            case .emptyName: return "Give the board a name."
            case .duplicateName(let name): return "A board named “\(name)” is already there."
            case .boardNotFound: return "That board no longer exists."
            case .stillNotFound: return "That still no longer exists."
            case .tooDeep: return "Boards can sit at most \(GalleryPolicy.maxDepth) levels deep."
            case .invalidMove: return "A board can't go inside itself or one of its own boards."
            case .imageUnreadable: return "The frame couldn't be saved as an image."
            case .notAnExport: return "This folder's gallery file is from a newer CloudStream or isn't a gallery export."
            }
        }
    }

    /// The active profile's gallery folder.
    var galleryStoreName: String { activeProfileStoreName }

    func stillImageURL(id: String) -> URL {
        galleryFiles.imageURL(stillID: id, storeName: activeProfileStoreName)
    }

    func stillThumbnailURL(id: String) -> URL {
        galleryFiles.thumbnailURL(stillID: id, storeName: activeProfileStoreName)
    }

    /// Every still, and the stills on no board.
    func galleryCounts() throws -> (all: Int, unsorted: Int) {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let ids = try context.fetch(FetchDescriptor<GalleryStill>()).map(\.id)
        let filed = Set(try context.fetch(FetchDescriptor<GalleryBoardEntry>()).map(\.stillID))
        return (ids.count, ids.filter { !filed.contains($0) }.count)
    }

    /// Boards directly inside `parentID` (nil: the top level), in their order.
    func galleryBoards(parentID: String?) throws -> [GalleryBoardSummary] {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return try boardRows(parentID: parentID, in: context).map { try boardSummary(of: $0, in: context) }
    }

    /// Every board, each followed by the boards inside it, with its depth:
    /// the order menus list them in.
    func galleryBoardTree() throws -> [GalleryBoardSummary] {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let all = try context.fetch(Self.boardOrder)
        let children = Dictionary(grouping: all, by: { $0.parentID ?? "" })
        var result: [GalleryBoardSummary] = []
        var visited: Set<String> = []
        func visit(_ parent: String, depth: Int) throws {
            guard depth < GalleryPolicy.maxDepth else { return }
            for board in children[parent] ?? [] where visited.insert(board.id).inserted {
                var summary = try boardSummary(of: board, in: context)
                summary.depth = depth
                result.append(summary)
                try visit(board.id, depth: depth + 1)
            }
        }
        try visit("", depth: 0)
        return result
    }

    func galleryBoard(id: String) throws -> GalleryBoardSummary? {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return try boardRow(id: id, in: context).map { try boardSummary(of: $0, in: context) }
    }

    /// The board and the boards it sits in, top level first.
    func galleryBoardPath(id: String) throws -> [GalleryBoardSummary] {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return try ancestry(of: id, in: context).reversed().map { try boardSummary(of: $0, in: context) }
    }

    /// The stills a screen shows, newest first (on a board: most recently added first).
    func galleryStills(in scope: GalleryScope) throws -> [GalleryStillSummary] {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let newest = FetchDescriptor<GalleryStill>(sortBy: [SortDescriptor(\.capturedAt, order: .reverse), SortDescriptor(\.id)])
        switch scope {
        case .all:
            return try context.fetch(newest).map(GalleryStillSummary.init)
        case .unsorted:
            let filed = Set(try context.fetch(FetchDescriptor<GalleryBoardEntry>()).map(\.stillID))
            return try context.fetch(newest).filter { !filed.contains($0.id) }.map(GalleryStillSummary.init)
        case .board(let boardID):
            let entries = try context.fetch(FetchDescriptor<GalleryBoardEntry>(
                predicate: #Predicate { $0.boardID == boardID },
                sortBy: [SortDescriptor(\.addedAt, order: .reverse), SortDescriptor(\.id)],
            ))
            let stills = Dictionary(try context.fetch(FetchDescriptor<GalleryStill>()).map { ($0.id, $0) },
                                    uniquingKeysWith: { first, _ in first })
            return entries.compactMap { stills[$0.stillID] }.map(GalleryStillSummary.init)
        }
    }

    func galleryStill(id: String) throws -> GalleryStillSummary? {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return try stillRow(id: id, in: context).map(GalleryStillSummary.init)
    }

    /// IDs of the stills on any board.
    func galleryFiledStillIDs() throws -> Set<String> {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return Set(try context.fetch(FetchDescriptor<GalleryBoardEntry>()).map(\.stillID))
    }

    /// Makes a still on the board lead its cover; nil goes back to the
    /// newest stills.
    func setGalleryBoardCover(boardID: String, stillID: String?) throws {
        try withMutation(shared: false) { context in
            guard let board = try boardRow(id: boardID, in: context) else { throw GalleryError.boardNotFound }
            if let stillID {
                let key = GalleryBoardEntry.key(boardID: boardID, stillID: stillID)
                guard try context.fetchCount(FetchDescriptor<GalleryBoardEntry>(predicate: #Predicate { $0.id == key })) > 0 else {
                    throw GalleryError.stillNotFound
                }
            }
            guard board.coverStillID != stillID else { return }
            board.coverStillID = stillID
            try save(context: context)
        }
    }

    /// IDs of the boards a still is on.
    func galleryBoardIDs(containingStill stillID: String) throws -> Set<String> {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return Set(try context.fetch(FetchDescriptor<GalleryBoardEntry>(predicate: #Predicate { $0.stillID == stillID })).map(\.boardID))
    }

    /// Creates a board at the end of `parentID`'s boards (nil: the top level)
    /// and returns its ID.
    @discardableResult
    func createGalleryBoard(named rawName: String, parentID: String?) throws -> String {
        try withMutation(shared: false) { context in
            if let parentID {
                guard try boardRow(id: parentID, in: context) != nil else { throw GalleryError.boardNotFound }
                guard try ancestry(of: parentID, in: context).count < GalleryPolicy.maxDepth else { throw GalleryError.tooDeep }
            }
            let name = try uniqueBoardName(rawName, parentID: parentID, excluding: nil, in: context)
            let last = try boardRows(parentID: parentID, in: context).last?.sortPosition ?? 0
            let board = GalleryBoard(name: name, parentID: parentID, sortPosition: last + 1)
            context.insert(board)
            try save(context: context)
            return board.id
        }
    }

    func renameGalleryBoard(id: String, to rawName: String) throws {
        try withMutation(shared: false) { context in
            guard let board = try boardRow(id: id, in: context) else { throw GalleryError.boardNotFound }
            let name = try uniqueBoardName(rawName, parentID: board.parentID, excluding: id, in: context)
            guard name != board.name else { return }
            board.name = name
            try save(context: context)
        }
    }

    /// Puts a board (with everything inside it) into another board, or at
    /// the top level when `parentID` is nil. It goes last there.
    func moveGalleryBoard(id: String, toParent parentID: String?) throws {
        try withMutation(shared: false) { context in
            guard let board = try boardRow(id: id, in: context) else { throw GalleryError.boardNotFound }
            guard board.parentID != parentID else { return }
            var targetDepth = 0
            if let parentID {
                let path = try ancestry(of: parentID, in: context)
                guard !path.isEmpty else { throw GalleryError.boardNotFound }
                guard !path.contains(where: { $0.id == id }) else { throw GalleryError.invalidMove }
                targetDepth = path.count
            }
            guard targetDepth + (try subtreeHeight(of: id, in: context)) <= GalleryPolicy.maxDepth else { throw GalleryError.tooDeep }
            board.name = try uniqueBoardName(board.name, parentID: parentID, excluding: id, in: context)
            board.sortPosition = (try boardRows(parentID: parentID, in: context).last?.sortPosition ?? 0) + 1
            board.parentID = parentID
            try save(context: context)
        }
    }

    /// Drag-to-reorder among one board's boards: `List.onMove` semantics.
    func moveGalleryBoards(parentID: String?, fromOffsets source: IndexSet, toOffset destination: Int) throws {
        try withMutation(shared: false) { context in
            var boards = try boardRows(parentID: parentID, in: context)
            boards.move(fromOffsets: source, toOffset: destination)
            for (index, board) in boards.enumerated() where board.sortPosition != Double(index + 1) {
                board.sortPosition = Double(index + 1)
            }
            guard context.hasChanges else { return }
            try save(context: context)
        }
    }

    /// Deletes the board and every board inside it. The stills stay in the
    /// gallery; one left on no board is Unsorted again.
    func deleteGalleryBoard(id: String) throws {
        try withMutation(shared: false) { context in
            guard try boardRow(id: id, in: context) != nil else { return }
            var doomed: [String] = []
            var queue = [id]
            var seen: Set<String> = []
            while let next = queue.popLast() {
                guard seen.insert(next).inserted else { continue }
                doomed.append(next)
                queue += try boardRows(parentID: next, in: context).map(\.id)
            }
            for boardID in doomed {
                for entry in try context.fetch(FetchDescriptor<GalleryBoardEntry>(predicate: #Predicate { $0.boardID == boardID })) {
                    context.delete(entry)
                }
                if let board = try boardRow(id: boardID, in: context) { context.delete(board) }
            }
            try save(context: context)
        }
    }

    /// Puts a still on a board, or takes it off.
    func setGalleryMembership(stillID: String, boardID: String, isMember: Bool) throws {
        try withMutation(shared: false) { context in
            guard try boardRow(id: boardID, in: context) != nil else { throw GalleryError.boardNotFound }
            guard try stillRow(id: stillID, in: context) != nil else { throw GalleryError.stillNotFound }
            let key = GalleryBoardEntry.key(boardID: boardID, stillID: stillID)
            let existing = try context.fetch(FetchDescriptor<GalleryBoardEntry>(predicate: #Predicate { $0.id == key })).first
            switch (isMember, existing) {
            case (true, nil): context.insert(GalleryBoardEntry(boardID: boardID, stillID: stillID))
            case (false, let entry?):
                context.delete(entry)
                // A cover taken off its board stops being the cover.
                if let board = try boardRow(id: boardID, in: context), board.coverStillID == stillID {
                    board.coverStillID = nil
                }
            default: return
            }
            try save(context: context)
        }
    }

    /// Files a frame the player wrote to `stillImageURL(id:)` of the profile
    /// that was active when it was taken. The frame is dropped when that
    /// profile is no longer the active one.
    func addGalleryStill(id: String, capture: GalleryCapture, owner: ProfileOperationContext,
                         storeName: String, capturedAt: Date = Date(), trimBars: Bool = true) async throws -> GalleryStillSummary {
        guard GalleryFiles.isValidStillID(id) else { throw GalleryError.imageUnreadable }
        let files = galleryFiles
        let image = files.imageURL(stillID: id, storeName: storeName)
        let thumbnail = files.thumbnailURL(stillID: id, storeName: storeName)
        let finished = await Task.detached(priority: .utility) {
            GalleryFiles.finishCapture(imageURL: image, thumbnailURL: thumbnail, trimBars: trimBars)
        }.value
        guard let finished else {
            files.removeFiles(stillID: id, storeName: storeName)
            throw GalleryError.imageUnreadable
        }
        guard owns(owner), storeName == activeProfileStoreName else {
            files.removeFiles(stillID: id, storeName: storeName)
            throw CancellationError()
        }
        do {
            let summary: GalleryStillSummary = try withMutation(shared: false) { context in
                let still = GalleryStill(id: id, capture: capture, pixelWidth: finished.width, pixelHeight: finished.height,
                                         palette: finished.palette, barsTrimmed: finished.barsTrimmed, capturedAt: capturedAt)
                context.insert(still)
                try save(context: context)
                return GalleryStillSummary(still)
            }
            if !AppEnvironment.isIsolated(), TMDbTitleQuery(title: capture.title, mediaType: capture.mediaType, year: capture.year,
                                                            tmdbID: nil, imdbID: nil) != nil {
                Task { [weak self] in await self?.lookUpGalleryCredits(stillID: id) }
            }
            return summary
        } catch {
            files.removeFiles(stillID: id, storeName: storeName)
            throw error
        }
    }

    /// Files a title's poster, given as the image bytes the host sent, at
    /// its full size. Posters keep their borders: only frames lose bars.
    func addGalleryPoster(_ data: Data, capture: GalleryCapture,
                          owner: ProfileOperationContext) async throws -> GalleryStillSummary {
        let storeName = activeProfileStoreName
        let files = galleryFiles
        try files.prepareFolder(storeName: storeName)
        let id = UUID().uuidString
        let target = files.imageURL(stillID: id, storeName: storeName)
        let written = await Task.detached(priority: .userInitiated) { GalleryTransfer.writePNG(data, to: target) }.value
        guard written else {
            files.removeFiles(stillID: id, storeName: storeName)
            throw GalleryError.imageUnreadable
        }
        return try await addGalleryStill(id: id, capture: capture, owner: owner, storeName: storeName, trimBars: false)
    }

    /// Replaces a still's tags with `tags`, cleaned (`GalleryPolicy`).
    func setGalleryTags(_ tags: [String], stillID: String) throws {
        try withMutation(shared: false) { context in
            guard let still = try stillRow(id: stillID, in: context) else { throw GalleryError.stillNotFound }
            let list = GalleryPolicy.tagList(tags)
            guard list != still.tagList else { return }
            still.tagList = list
            try save(context: context)
        }
    }

    /// Sets a still's note; empty clears it.
    func setGalleryNote(_ note: String, stillID: String) throws {
        try withMutation(shared: false) { context in
            guard let still = try stillRow(id: stillID, in: context) else { throw GalleryError.stillNotFound }
            let cleaned = String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(GalleryPolicy.maxNoteLength))
            guard cleaned != still.note else { return }
            still.note = cleaned
            try save(context: context)
        }
    }

    /// Every tag in the profile's gallery, each once (ignoring case), in
    /// name order: suggestions and the Tag filter.
    func galleryTags() throws -> [String] {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        var seen = Set<String>()
        var tags: [String] = []
        for still in try context.fetch(FetchDescriptor<GalleryStill>(sortBy: [SortDescriptor(\.capturedAt), SortDescriptor(\.id)])) {
            for tag in GalleryPolicy.tags(from: still.tagList) where seen.insert(tag.lowercased()).inserted {
                tags.append(tag)
            }
        }
        return tags.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Deletes a still from the gallery and every board, and its image.
    func deleteGalleryStill(id: String) throws {
        let storeName = activeProfileStoreName
        try withMutation(shared: false) { context in
            for entry in try context.fetch(FetchDescriptor<GalleryBoardEntry>(predicate: #Predicate { $0.stillID == id })) {
                context.delete(entry)
            }
            if let still = try stillRow(id: id, in: context) { context.delete(still) }
            for board in try context.fetch(FetchDescriptor<GalleryBoard>()) where board.coverStillID == id {
                board.coverStillID = nil
            }
            guard context.hasChanges else { return }
            try save(context: context)
        }
        galleryFiles.removeFiles(stillID: id, storeName: storeName)
    }

    /// Removes gallery images no still points to: a
    /// frame written as the player closed, or an import cut short by a quit.
    private func tidyGalleryFiles() {
        guard let context, !context.hasChanges else { return }
        guard let rows = try? context.fetch(FetchDescriptor<GalleryStill>()) else { return }
        let keep = Set(rows.map(\.id))
        let files = galleryFiles
        let storeName = activeProfileStoreName
        Task.detached(priority: .utility) {
            let removed = files.prune(storeName: storeName, keeping: keep)
            if removed > 0 { DaemonLog.client("gallery.orphans_removed", fields: ["count": String(removed)]) }
        }
    }

    /// Opens the film or episode a still came from at the moment it was taken.
    func playGalleryStill(_ still: GalleryStillSummary, appState: AppState) {
        guard !AppLock.shared.isLocked, still.canPlayFromHere else { return }
        let resumeAt = still.positionSeconds >= 1 ? still.positionSeconds : nil
        if let downloadID = still.localDownloadID.flatMap(UUID.init(uuidString:)) {
            let record = readForDisplay(or: nil) { try downloadRecords().first { $0.id == downloadID && $0.statusRaw == 4 } }
            guard let record, FileManager.default.fileExists(atPath: record.destinationPath) else {
                appState.presentError("The downloaded file of \(still.title) is no longer on this Mac.")
                return
            }
            Self.playLocalFile(record, resumeAt: resumeAt, appState: appState)
            return
        }
        openAndPlay(still.title, provider: still.providerID ?? still.providerName, url: still.providerURL, appState: appState) { _, details in
            guard still.episodeData != nil || still.episode != nil else { return (nil, resumeAt) }
            return (try Self.resumeEpisode(in: details, data: still.episodeData, season: still.season, episode: still.episode, audio: still.audio), resumeAt)
        }
    }

    private static var boardOrder: FetchDescriptor<GalleryBoard> {
        FetchDescriptor(sortBy: [SortDescriptor(\.sortPosition), SortDescriptor(\.createdAt), SortDescriptor(\.id)])
    }

    private func boardRows(parentID: String?, in context: ModelContext) throws -> [GalleryBoard] {
        var descriptor = Self.boardOrder
        descriptor.predicate = #Predicate { $0.parentID == parentID }
        return try context.fetch(descriptor)
    }

    private func boardRow(id: String, in context: ModelContext) throws -> GalleryBoard? {
        try context.fetch(FetchDescriptor<GalleryBoard>(predicate: #Predicate { $0.id == id })).first
    }

    private func stillRow(id: String, in context: ModelContext) throws -> GalleryStill? {
        try context.fetch(FetchDescriptor<GalleryStill>(predicate: #Predicate { $0.id == id })).first
    }

    /// The board and the boards it sits in, innermost first; empty when it
    /// does not exist. Bounded, so a damaged parent link can't loop.
    private func ancestry(of id: String, in context: ModelContext) throws -> [GalleryBoard] {
        var path: [GalleryBoard] = []
        var next: String? = id
        while let current = next, path.count <= GalleryPolicy.maxDepth, !path.contains(where: { $0.id == current }) {
            guard let board = try boardRow(id: current, in: context) else { break }
            path.append(board)
            next = board.parentID
        }
        return path
    }

    /// Levels in a board's subtree, the board itself counting as 1.
    private func subtreeHeight(of id: String, in context: ModelContext, depth: Int = 1) throws -> Int {
        guard depth <= GalleryPolicy.maxDepth else { return depth }
        return try boardRows(parentID: id, in: context).reduce(1) { height, child in
            max(height, 1 + (try subtreeHeight(of: child.id, in: context, depth: depth + 1)))
        }
    }

    private func boardSummary(of board: GalleryBoard, in context: ModelContext) throws -> GalleryBoardSummary {
        let id = board.id
        let stills = try context.fetchCount(FetchDescriptor<GalleryBoardEntry>(predicate: #Predicate { $0.boardID == id }))
        let boards = try context.fetchCount(FetchDescriptor<GalleryBoard>(predicate: #Predicate { $0.parentID == id }))
        var pinned: String?
        if let cover = board.coverStillID {
            let key = GalleryBoardEntry.key(boardID: id, stillID: cover)
            if try context.fetchCount(FetchDescriptor<GalleryBoardEntry>(predicate: #Predicate { $0.id == key })) > 0 {
                pinned = cover
            }
        }
        var newest = try newestEntries(boardID: id, in: context)
        if newest.isEmpty, boards > 0 {
            // An empty board shows what the boards inside it hold.
            newest = try boardRows(parentID: id, in: context)
                .flatMap { try newestEntries(boardID: $0.id, in: context) }
                .sorted { $0.addedAt > $1.addedAt }
        }
        return GalleryBoardSummary(id: id, name: board.name, parentID: board.parentID, stillCount: stills, boardCount: boards,
                                   collageStillIDs: GalleryPolicy.collage(pinned: pinned, newest: newest.map(\.stillID)),
                                   pinnedCoverID: pinned)
    }

    private func newestEntries(boardID: String, in context: ModelContext) throws -> [GalleryBoardEntry] {
        var newest = FetchDescriptor<GalleryBoardEntry>(predicate: #Predicate { $0.boardID == boardID },
                                                        sortBy: [SortDescriptor(\.addedAt, order: .reverse), SortDescriptor(\.id)])
        newest.fetchLimit = GalleryPolicy.collageSize + 1
        return try context.fetch(newest)
    }

    /// Board names are unique among the boards beside them, ignoring case.
    private func uniqueBoardName(_ rawName: String, parentID: String?, excluding boardID: String?,
                                 in context: ModelContext) throws -> String {
        guard let name = GalleryPolicy.normalizedName(rawName) else { throw GalleryError.emptyName }
        let clash = try boardRows(parentID: parentID, in: context).contains {
            $0.id != boardID && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
        }
        if clash { throw GalleryError.duplicateName(name) }
        return name
    }
}

// MARK: - Gallery, part 3: export, import and credits (ADR-0024)

extension LibraryStore {
    /// What exporting `scope` writes: a board with the boards inside it as
    /// folders, Unsorted, or the whole gallery (each top-level board a
    /// folder, unfiled stills in "Unsorted"). Reads every still, board and
    /// filing once, so a large gallery costs one pass, not one per board.
    func galleryExportPlan(_ scope: GalleryScope) throws -> GalleryTransfer.Plan {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        let stills = Dictionary(try context.fetch(FetchDescriptor<GalleryStill>()).map { ($0.id, GalleryStillSummary($0)) },
                                uniquingKeysWith: { first, _ in first })
        // Each board's stills, most recently added first (as `galleryStills(in: .board)`).
        let entries = try context.fetch(FetchDescriptor<GalleryBoardEntry>(
            sortBy: [SortDescriptor(\.addedAt, order: .reverse), SortDescriptor(\.id)]))
        var filed: [String: [GalleryStillSummary]] = [:]
        for entry in entries {
            if let still = stills[entry.stillID] { filed[entry.boardID, default: []].append(still) }
        }
        let boards = try context.fetch(Self.boardOrder)
        let children = Dictionary(grouping: boards, by: { $0.parentID ?? "" })
        var plan = GalleryTransfer.Plan(name: "CloudStream Gallery", folders: [], boards: [], memberships: [:])
        var visited = Set<String>()
        func walk(_ board: GalleryBoard, parentID: String?, path: [String]) {
            guard visited.insert(board.id).inserted else { return }
            plan.boards.append(.init(id: board.id, name: board.name, parentID: parentID))
            let onBoard = filed[board.id] ?? []
            plan.folders.append(.init(path: path, stills: onBoard))
            for still in onBoard { plan.memberships[still.id, default: []].append(board.id) }
            guard path.count < GalleryPolicy.maxDepth + 1 else { return }
            for child in children[board.id] ?? [] {
                walk(child, parentID: board.id, path: path + [child.name])
            }
        }
        let unsorted: () -> [GalleryStillSummary] = {
            let anyBoard = Set(entries.map(\.stillID))
            return stills.values.filter { !anyBoard.contains($0.id) }
                .sorted { $0.capturedAt != $1.capturedAt ? $0.capturedAt > $1.capturedAt : $0.id < $1.id }
        }
        switch scope {
        case .board(let id):
            guard let board = boards.first(where: { $0.id == id }) else { throw GalleryError.boardNotFound }
            plan.name = board.name
            walk(board, parentID: nil, path: [])
        case .unsorted:
            plan.name = "Unsorted"
            plan.folders.append(.init(path: [], stills: unsorted()))
        case .all:
            for board in children[""] ?? [] {
                walk(board, parentID: nil, path: [board.name])
            }
            let loose = unsorted()
            if !loose.isEmpty { plan.folders.append(.init(path: ["Unsorted"], stills: loose)) }
        }
        return plan
    }

    /// What exporting chosen stills writes: one folder of them, named after
    /// the still when there is one, with their tags and credits but no boards.
    func galleryExportPlan(stillIDs: [String]) throws -> GalleryTransfer.Plan {
        var seen = Set<String>()
        let stills = try stillIDs.filter { seen.insert($0).inserted }.compactMap { try galleryStill(id: $0) }
        guard !stills.isEmpty else { throw GalleryError.stillNotFound }
        let name = stills.count == 1 ? GalleryTransfer.fileBaseName(for: stills[0]) : "CloudStream Stills"
        return GalleryTransfer.Plan(name: name, folders: [.init(path: [], stills: stills)], boards: [], memberships: [:])
    }

    /// Writes chosen stills as a folder inside `destination`.
    /// - Parameter progress: stills written so far and the total.
    func exportGalleryStills(_ stillIDs: [String], to destination: URL,
                             progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> GalleryTransfer.ExportResult {
        try await writeExport(galleryExportPlan(stillIDs: stillIDs), to: destination, progress: progress)
    }

    /// Writes `scope` as a folder inside `destination`.
    /// - Parameter progress: stills written so far and the total.
    func exportGallery(_ scope: GalleryScope, to destination: URL,
                       progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> GalleryTransfer.ExportResult {
        try await writeExport(galleryExportPlan(scope), to: destination, progress: progress)
    }

    /// Copies run off the main thread. Cancelling the calling task stops the
    /// copy before the next image and leaves nothing in `destination`.
    private func writeExport(_ plan: GalleryTransfer.Plan, to destination: URL,
                             progress: @escaping @Sendable (Int, Int) -> Void) async throws -> GalleryTransfer.ExportResult {
        let files = galleryFiles
        let storeName = activeProfileStoreName
        let total = GalleryTransfer.stillCount(of: plan)
        progress(0, total)
        let cancellation = GalleryTransfer.Cancellation()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try GalleryTransfer.write(plan, to: destination, imageURL: { files.imageURL(stillID: $0, storeName: storeName) },
                                          isCancelled: { cancellation.isCancelled }, progress: { progress($0, total) })
            }.value
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// Files images from outside the gallery (old screenshots, photos) as
    /// stills, in Unsorted or on `boardID`. An old CloudStream screenshot's
    /// name gives its title and moment. Cancelling the calling task stops
    /// after the image in hand; the report says what was added.
    /// - Parameter limit: most images taken; the report says when there were more.
    /// - Parameter progress: images handled so far and the total.
    func importGalleryImages(_ urls: [URL], onto boardID: String?, owner: ProfileOperationContext,
                             limit: Int = GalleryTransfer.maxImportFiles,
                             progress: (Int, Int) -> Void = { _, _ in }) async throws -> GalleryTransfer.ImportReport {
        let storeName = activeProfileStoreName
        let files = galleryFiles
        try files.prepareFolder(storeName: storeName)
        // One more than is taken, to tell a full import from a cut one.
        let found = await Task.detached(priority: .userInitiated) { GalleryTransfer.imageFiles(in: urls, limit: limit + 1) }.value
        let images = Array(found.prefix(limit))
        var report = GalleryTransfer.ImportReport()
        if found.count > limit { report.limitReached = limit }
        var board = boardID
        progress(0, images.count)
        for (index, source) in images.enumerated() {
            if Task.isCancelled { report.stopped = true; break }
            guard owns(owner), storeName == activeProfileStoreName else { throw CancellationError() }
            defer { progress(index + 1, images.count) }
            let id = UUID().uuidString
            let target = files.imageURL(stillID: id, storeName: storeName)
            let copied = await Task.detached(priority: .userInitiated) { GalleryTransfer.copyAsPNG(from: source, to: target) }.value
            guard copied else {
                files.removeFiles(stillID: id, storeName: storeName)
                report.unreadable += 1
                continue
            }
            let name = GalleryTransfer.parseScreenshotName(source.deletingPathExtension().lastPathComponent)
            let capture = GalleryCapture(importedTitle: name.title, season: name.season, episode: name.episode,
                                         positionSeconds: name.positionSeconds ?? 0)
            do {
                _ = try await addGalleryStill(id: id, capture: capture, owner: owner, storeName: storeName,
                                              capturedAt: GalleryTransfer.creationDate(of: source) ?? Date())
            } catch GalleryError.imageUnreadable {
                report.unreadable += 1
                continue
            }
            report.added += 1
            if let target = board {
                // A board deleted during the import: the rest go to Unsorted
                // rather than failing the import.
                do { try setGalleryMembership(stillID: id, boardID: target, isMember: true) }
                catch GalleryError.boardNotFound { board = nil; report.boardGone = true }
            }
        }
        return report
    }

    /// Brings an export back: its boards (joining a board of the same name
    /// in the same place), its stills (skipping ones already here, but
    /// putting them on the export's boards) with their tags, palettes and
    /// credits. The export's top boards go inside `parentID`, or at the top
    /// level.
    /// Cancelling the calling task stops after the still in hand; the
    /// report says what was added.
    /// - Parameter progress: stills handled so far and the total.
    func importGallery(_ manifest: GalleryTransfer.Manifest, from folder: URL, into parentID: String?,
                       owner: ProfileOperationContext,
                       progress: (Int, Int) -> Void = { _, _ in }) async throws -> GalleryTransfer.ImportReport {
        guard manifest.format == GalleryTransfer.format, manifest.version <= GalleryTransfer.version else {
            throw GalleryError.notAnExport
        }
        let storeName = activeProfileStoreName
        let files = galleryFiles
        try files.prepareFolder(storeName: storeName)
        var report = GalleryTransfer.ImportReport()

        // Boards, parents first, in the export's order: the export's ID to
        // the board here.
        var seenBoards = Set<String>()
        var pending = manifest.boards.prefix(GalleryTransfer.maxImportBoards).filter { seenBoards.insert($0.id).inserted }
        let exported = Set(pending.map(\.id))
        var local: [String: String] = [:]
        var failed = Set<String>()
        while !pending.isEmpty {
            var waiting: [GalleryTransfer.Manifest.Board] = []
            var placed = false
            for board in pending {
                var parent = parentID
                if let exportParent = board.parentID, exported.contains(exportParent), exportParent != board.id {
                    guard let mapped = local[exportParent] else {
                        if failed.contains(exportParent) { failed.insert(board.id) } else { waiting.append(board) }
                        continue
                    }
                    parent = mapped
                }
                placed = true
                guard let name = GalleryPolicy.normalizedName(board.name) else {
                    failed.insert(board.id)
                    continue
                }
                if let same = try galleryBoards(parentID: parent).first(where: {
                    $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
                }) {
                    local[board.id] = same.id
                } else if let created = try? createGalleryBoard(named: name, parentID: parent) {
                    local[board.id] = created
                    report.boardsCreated += 1
                } else {
                    failed.insert(board.id)
                }
            }
            // Boards whose parents form a loop have no place.
            guard placed else { break }
            pending = waiting
        }

        var seen = Set<String>()
        // No limit of their own: the gallery file's size bounds them.
        let stills = manifest.stills.filter { seen.insert($0.id).inserted }
        progress(0, stills.count)
        for (index, still) in stills.enumerated() {
            if Task.isCancelled { report.stopped = true; break }
            guard owns(owner), storeName == activeProfileStoreName else { throw CancellationError() }
            defer { progress(index + 1, stills.count) }
            guard GalleryFiles.isValidStillID(still.id) else { report.unreadable += 1; continue }
            if try galleryStill(id: still.id) != nil {
                report.alreadyHere += 1
            } else {
                guard try await addImportedStill(still, from: folder, owner: owner, storeName: storeName) else {
                    report.unreadable += 1
                    continue
                }
                report.added += 1
            }
            for boardID in still.boardIDs.compactMap({ local[$0] }) {
                // A board deleted during the import loses its stills, not
                // the import.
                do { try setGalleryMembership(stillID: still.id, boardID: boardID, isMember: true) }
                catch GalleryError.boardNotFound { report.boardGone = true }
            }
        }
        return report
    }

    /// Copies one exported still's image in and files it as the export
    /// describes it. false when its image is missing or unreadable.
    private func addImportedStill(_ entry: GalleryTransfer.Manifest.Still, from folder: URL,
                                  owner: ProfileOperationContext, storeName: String) async throws -> Bool {
        guard let source = GalleryTransfer.resolve(entry.file, in: folder) else { return false }
        let files = galleryFiles
        let image = files.imageURL(stillID: entry.id, storeName: storeName)
        let thumbnail = files.thumbnailURL(stillID: entry.id, storeName: storeName)
        let finished = await Task.detached(priority: .userInitiated) { () -> GalleryFiles.Capture? in
            guard GalleryTransfer.copyAsPNG(from: source, to: image) else { return nil }
            // Already trimmed (or kept whole) where it was taken.
            return GalleryFiles.finishCapture(imageURL: image, thumbnailURL: thumbnail, trimBars: false)
        }.value
        guard let finished else {
            files.removeFiles(stillID: entry.id, storeName: storeName)
            return false
        }
        guard owns(owner), storeName == activeProfileStoreName else {
            files.removeFiles(stillID: entry.id, storeName: storeName)
            throw CancellationError()
        }
        do {
            try withMutation(shared: false) { context in
                let still = GalleryStill(id: entry.id, capture: GalleryCapture(manifest: entry),
                                         pixelWidth: finished.width, pixelHeight: finished.height,
                                         palette: finished.palette, barsTrimmed: entry.barsTrimmed,
                                         capturedAt: entry.capturedAt)
                let palette = entry.palette.filter { !GalleryPolicy.palette(from: $0).isEmpty }
                if !palette.isEmpty { still.paletteData = palette.joined(separator: ",") }
                still.tagList = GalleryPolicy.tagList(entry.tags)
                still.director = entry.director
                still.cinematographer = entry.cinematographer
                if !entry.director.isEmpty || !entry.cinematographer.isEmpty { still.creditsCheckedAt = Date() }
                still.note = String((entry.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(GalleryPolicy.maxNoteLength))
                context.insert(still)
                try save(context: context)
            }
        } catch {
            files.removeFiles(stillID: entry.id, storeName: storeName)
            throw error
        }
        return true
    }

    /// The TMDB question for a still: its title, with the IDs of the
    /// library's copy of the title when there is one.
    func galleryCreditsQuery(stillID: String) throws -> TMDbTitleQuery? {
        let context = context
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        guard let still = try stillRow(id: stillID, in: context) else { return nil }
        let url = still.providerURL
        let name = still.providerName
        let item = url.isEmpty ? nil : try context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate {
            $0.providerURL == url && $0.providerName == name && $0.mediaType != "Download"
        })).first
        return TMDbTitleQuery(title: still.title, mediaType: still.mediaType, year: still.year ?? item?.releaseYear,
                              tmdbID: item?.tmdbID, imdbID: item?.imdbID,
                              hasEpisodes: still.episode != nil ? true : still.season == nil ? false : nil)
    }

    /// Asks TMDB once, in builds with a key, who directed and who shot the
    /// still's film or episode. A failed request is asked again next time.
    func lookUpGalleryCredits(stillID: String, client: TMDbMetadataClient = .live) async {
        guard client.isEnabled, !galleryCreditsInFlight.contains(stillID),
              let still = try? galleryStill(id: stillID), !still.creditsChecked,
              let owner = try? captureProfileOperation() else { return }
        galleryCreditsInFlight.insert(stillID)
        defer { galleryCreditsInFlight.remove(stillID) }
        var crew: TMDbCrew?
        if let query = try? galleryCreditsQuery(stillID: stillID) {
            do {
                crew = try await client.crew(query, season: still.season, episode: still.episode)
            } catch {
                return
            }
        }
        guard owns(owner) else { return }
        try? withMutation(shared: false) { context in
            guard let row = try stillRow(id: stillID, in: context), row.creditsCheckedAt == nil else { return }
            row.director = crew?.directors.joined(separator: ", ") ?? ""
            row.cinematographer = crew?.cinematographers.joined(separator: ", ") ?? ""
            row.creditsCheckedAt = Date()
            try save(context: context)
        }
    }
}

// MARK: - Chosen posters (ADR-0025)

extension LibraryStore {
    /// Titles still without a poster ask their provider again this often.
    nonisolated static let missingPosterRecheckInterval: TimeInterval = 7 * 24 * 60 * 60

    enum CustomPosterError: LocalizedError {
        case imageUnreadable

        var errorDescription: String? {
            switch self {
            case .imageUnreadable: "That image couldn’t be read."
            }
        }
    }

    /// The poster the user chose for a title, as a `cloudstream-poster:`
    /// reference; a merged source answers with its title's. Reads `version`,
    /// so a view asking it redraws when a poster changes.
    func customPoster(forItemID id: String) -> String? {
        _ = version
        return customPosterMap()[id]
    }

    func customPoster(for details: DetailsDto) -> String? {
        if let poster = customPoster(forItemID: Self.itemID(for: details)) { return poster }
        // Saved from another mirror, or before its provider was known.
        return customPosterMap().isEmpty ? nil : savedItem(for: details).flatMap { customPoster(forItemID: $0.id) }
    }

    /// The row a title was saved under, whatever its provider's address is now.
    private func savedItem(for details: DetailsDto) -> StoredMediaItem? {
        guard let context else { return nil }
        let id = (try? resolvedItemID(for: details, in: context)) ?? Self.itemID(for: details)
        return try? mutationItem(id: id, in: context)
    }

    /// What cards show for a saved title: the chosen poster, else the
    /// provider's.
    func displayPosterURL(for item: StoredMediaItem) -> String? {
        customPoster(forItemID: item.id) ?? item.posterURL
    }

    func displayPosterURL(for title: SavedTitle) -> String? {
        customPoster(forItemID: title.id) ?? title.posterURL
    }

    func displayPosterURL(for details: DetailsDto) -> String? {
        customPoster(for: details) ?? details.posterUrl
    }

    func displayPosterURL(for result: SearchResultDto) -> String? {
        customPoster(forItemID: result.id) ?? result.posterUrl
    }

    func displayPosterURL(for entry: LibraryPageEntry) -> String? {
        customPoster(forItemID: entry.itemID) ?? entry.posterURL
    }

    private func customPosterMap() -> [String: String] {
        if let cache = customPosterCache, cache.version == version, cache.store == activeProfileStoreName { return cache.map }
        var map: [String: String] = [:]
        if let context {
            let chosen = (try? context.fetch(FetchDescriptor<StoredMediaItem>(
                predicate: #Predicate<StoredMediaItem> { $0.customPosterRef != nil }))) ?? []
            for item in chosen {
                if let reference = item.customPosterRef, CustomPosterReference.id(from: reference) != nil { map[item.id] = reference }
            }
            if !map.isEmpty {
                let sources = (try? context.fetch(FetchDescriptor<StoredMediaItem>(
                    predicate: #Predicate<StoredMediaItem> { $0.mergedIntoID != nil }))) ?? []
                for source in sources where map[source.id] == nil {
                    if let primary = source.mergedIntoID, let reference = map[primary] { map[source.id] = reference }
                }
            }
        }
        customPosterCache = (version, activeProfileStoreName, map)
        return map
    }

    /// The file a reference names in the active profile's poster folder;
    /// nil for anything else.
    func customPosterFileURL(for reference: String) -> URL? {
        guard let id = CustomPosterReference.id(from: reference) else { return nil }
        return customPosterFiles.imageURL(id: id, storeName: activeProfileStoreName)
    }

    /// Keeps `data`, cropped to `crop` (fractions of the image; nil keeps it
    /// whole), as the poster of the title `details` names. A merged source's
    /// poster goes on its title. A title that has no saved row gets one,
    /// outside the library, so the poster shows wherever the title does.
    /// - Parameter sourceURL: where the image came from, kept when it is a
    ///   public https address so a restore elsewhere can fetch it again.
    func setCustomPoster(_ data: Data, crop: CGRect?, sourceURL: String?, for details: DetailsDto,
                         owner: ProfileOperationContext) async throws {
        let storeName = activeProfileStoreName
        let files = customPosterFiles
        try files.prepareFolder(storeName: storeName)
        let id = UUID().uuidString
        // A cropped image is no longer what its address shows: a backup
        // carries the copy instead, and nothing fetches the address again.
        let source = crop == nil ? CustomPosterPolicy.portableSource(sourceURL) : nil
        let written = await Task.detached(priority: .userInitiated) {
            files.write(data, crop: crop, id: id, storeName: storeName, backupCopy: source == nil)
        }.value
        guard written else {
            files.remove(id: id, storeName: storeName)
            throw CustomPosterError.imageUnreadable
        }
        guard owns(owner), storeName == activeProfileStoreName else {
            files.remove(id: id, storeName: storeName)
            throw CancellationError()
        }
        var replaced: String?
        do {
            try withMutation(shared: false) { context in
                let item = try customPosterOwner(for: details, in: context)
                replaced = CustomPosterReference.id(from: item.customPosterRef)
                item.customPosterRef = CustomPosterReference.make(id)
                item.customPosterSourceURL = source
                item.customPosterUpdatedAt = mutationClock()
                try save(context: context)
            }
        } catch {
            files.remove(id: id, storeName: storeName)
            throw error
        }
        if let replaced, replaced != id { files.remove(id: replaced, storeName: storeName) }
    }

    /// Puts the provider's poster back on the title `details` names.
    func resetCustomPoster(for details: DetailsDto) throws {
        let storeName = activeProfileStoreName
        var removed: [String] = []
        try withMutation(shared: false) { context in
            guard let row = try mutationItem(id: try resolvedItemID(for: details, in: context), in: context) else { return }
            var rows = [row]
            if let primaryID = row.mergedIntoID, let primary = try mutationItem(id: primaryID, in: context) { rows.append(primary) }
            for item in rows where item.customPosterRef != nil {
                if let id = CustomPosterReference.id(from: item.customPosterRef) { removed.append(id) }
                item.customPosterRef = nil
                item.customPosterSourceURL = nil
                item.customPosterUpdatedAt = mutationClock()
            }
            guard !removed.isEmpty else { return }
            try save(context: context)
        }
        for id in removed { customPosterFiles.remove(id: id, storeName: storeName) }
    }

    /// The row that holds a title's chosen poster: its merged title's when it
    /// is a source, a new row outside the library when it has none.
    private func customPosterOwner(for details: DetailsDto, in context: ModelContext) throws -> StoredMediaItem {
        let id = try resolvedItemID(for: details, in: context)
        if let row = try mutationItem(id: id, in: context) {
            if let primaryID = row.mergedIntoID, let primary = try mutationItem(id: primaryID, in: context) { return primary }
            return row
        }
        return newItem(id: id, from: details, in: context)
    }

    /// The public address the chosen poster was taken from whole, if any.
    func customPosterSource(for details: DetailsDto) -> String? {
        guard let context, let row = savedItem(for: details) else { return nil }
        if row.customPosterRef != nil { return row.customPosterSourceURL }
        guard let primaryID = row.mergedIntoID, let primary = try? mutationItem(id: primaryID, in: context) else { return nil }
        return primary.customPosterSourceURL
    }

    /// The poster Save Poster to Gallery keeps for a title: the one the user
    /// chose, when there is one, else the provider's (nil). A chosen poster
    /// taken whole from a public address is fetched there at its largest
    /// size; otherwise, or when that fails, the kept copy is used.
    /// - Returns: the image and the address the still records as its poster.
    func chosenPosterForGallery(_ details: DetailsDto,
                                fetch: @escaping @Sendable ([String]) async throws -> Data = {
                                    try await GalleryTransferService.fetchPoster($0, headers: nil)
                                }) async throws -> (data: Data, imageURL: String)? {
        guard let reference = customPoster(for: details), let file = customPosterFileURL(for: reference) else { return nil }
        let source = customPosterSource(for: details)
        let recorded = source ?? details.posterUrl ?? ""
        if let source {
            do { return (try await fetch(GalleryPolicy.posterCandidates(source)), recorded) }
            catch is CancellationError { throw CancellationError() }
            catch {}
        }
        let data = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: file) }.value
        return (data, recorded)
    }

    /// The facts the TMDB poster list needs for a title.
    func posterQuery(for details: DetailsDto) -> TMDbTitleQuery? {
        let ids = TitleMetadata.externalIDs(from: details.syncIds)
        var year = details.year
        var tmdbID = ids.tmdb
        var imdbID = ids.imdb
        if let context, let row = savedItem(for: details) {
            var item = row
            if let primaryID = row.mergedIntoID, let primary = try? mutationItem(id: primaryID, in: context) { item = primary }
            year = year ?? item.releaseYear
            tmdbID = tmdbID ?? item.tmdbID
            imdbID = imdbID ?? item.imdbID
        }
        // A preview from the library has neither episodes nor a film's data.
        let hasEpisodes = details.isSeries ? true : details.movieData.map { _ in false }
        return TMDbTitleQuery(title: details.name, mediaType: details.type, year: year, tmdbID: tmdbID, imdbID: imdbID,
                              hasEpisodes: hasEpisodes)
    }

    /// What subtitles are searched by (ADR-0032). A downloaded video keeps only
    /// its name and provider, so the library's title of that name helps out.
    func subtitleFacts(for details: DetailsDto) -> SubtitleTarget.Facts {
        if details.type == "Download" {
            let (title, provider) = (details.name, details.provider)
            let item = context.flatMap { context in
                try? context.fetch(FetchDescriptor<StoredMediaItem>(predicate: #Predicate {
                    $0.title == title && $0.providerName == provider && $0.mediaType != "Download"
                })).first
            }
            return .init(mediaType: item?.mediaType ?? details.type, year: item?.releaseYear, tmdbID: item?.tmdbID, imdbID: item?.imdbID)
        }
        let ids = TitleMetadata.externalIDs(from: details.syncIds)
        let known = posterQuery(for: details)
        return .init(mediaType: details.type, year: known?.year ?? details.year, tmdbID: known?.tmdbID ?? ids.tmdb, imdbID: known?.imdbID ?? ids.imdb)
    }

    /// The default posters of a title's other sources (ADR-0020), for the
    /// poster picker: each source's poster and backdrop, once each.
    func sourceArtwork(for details: DetailsDto) -> [String] {
        guard let context, let row = savedItem(for: details) else {
            return [details.posterUrl, details.backgroundPosterUrl].compactMap { $0 }.filter { !$0.isEmpty }
        }
        let primaryID = row.mergedIntoID ?? row.id
        let target: String? = primaryID
        let sources = (try? context.fetch(FetchDescriptor<StoredMediaItem>(
            predicate: #Predicate<StoredMediaItem> { $0.mergedIntoID == target }))) ?? []
        let primary = row.mergedIntoID == nil ? row : ((try? mutationItem(id: primaryID, in: context)) ?? row)
        var seen = Set<String>()
        return ([details.posterUrl, details.backgroundPosterUrl] + ([primary] + sources).flatMap { [$0.posterURL, $0.bannerURL] })
            .compactMap { $0 }
            .filter { !$0.isEmpty && !CustomPosterReference.isReference($0) && seen.insert($0).inserted }
    }

    // MARK: Backups

    /// Adds the small copy of each chosen poster that has no public address,
    /// within the backup's poster budget. Posters past it go without a copy,
    /// and a restore leaves them out.
    nonisolated fileprivate static func attachingCustomPosterImages(to snapshot: LibrarySnapshot, files: CustomPosterFiles,
                                                                    storeName: String) -> LibrarySnapshot {
        var snapshot = snapshot
        var budget = CustomPosterPolicy.backupBudgetBytes
        for index in snapshot.items.indices {
            let item = snapshot.items[index]
            guard item.customPosterSourceURL == nil, let id = CustomPosterReference.id(from: item.customPoster) else { continue }
            guard let data = files.backupData(id: id, storeName: storeName), data.count <= budget else {
                snapshot.items[index].customPoster = nil
                snapshot.items[index].customPosterUpdatedAt = nil
                continue
            }
            budget -= data.count
            snapshot.items[index].customPosterImage = data
        }
        return snapshot
    }

    /// Writes the poster copies a backup carries into the active profile's
    /// folder under new IDs, and leaves out posters that can be neither
    /// written nor downloaded again. The rows are written afterwards.
    private func materializingCustomPosters(_ snapshot: LibrarySnapshot) -> LibrarySnapshot {
        var snapshot = snapshot
        let storeName = activeProfileStoreName
        let files = customPosterFiles
        var prepared = false
        for index in snapshot.items.indices {
            let item = snapshot.items[index]
            guard item.customPoster != nil else { continue }
            if let data = item.customPosterImage {
                if !prepared { prepared = (try? files.prepareFolder(storeName: storeName)) != nil }
                let id = UUID().uuidString
                if prepared, files.writeRestored(data, id: id, storeName: storeName) {
                    snapshot.items[index].customPoster = CustomPosterReference.make(id)
                    snapshot.items[index].customPosterSourceURL = nil
                } else if CustomPosterPolicy.portableSource(item.customPosterSourceURL) == nil {
                    snapshot.items[index].customPoster = nil
                }
            } else if CustomPosterPolicy.portableSource(item.customPosterSourceURL) == nil {
                snapshot.items[index].customPoster = nil
            }
            snapshot.items[index].customPosterImage = nil
            if snapshot.items[index].customPoster == nil { snapshot.items[index].customPosterUpdatedAt = nil }
        }
        return snapshot
    }

    // MARK: Housekeeping

    /// Removes poster files no title points to and downloads again the
    /// posters a restore named but this Mac lacks.
    private func tidyCustomPosters() {
        guard let context, !context.hasChanges else { return }
        let storeName = activeProfileStoreName
        let rows: [StoredMediaItem]
        do {
            try persistenceFault?(.queryRead)
            rows = try context.fetch(FetchDescriptor<StoredMediaItem>(
                predicate: #Predicate<StoredMediaItem> { $0.customPosterRef != nil }))
        } catch {
            // Without the titles, every poster would look unused.
            DaemonLog.client("poster.tidy_failed", fields: ["error": error.localizedDescription])
            return
        }
        let files = customPosterFiles
        var keep = Set<String>()
        var missing: [(itemID: String, reference: String, source: String)] = []
        for row in rows {
            guard let reference = row.customPosterRef, let id = CustomPosterReference.id(from: reference) else { continue }
            keep.insert(id)
            if let source = row.customPosterSourceURL, !files.exists(id: id, storeName: storeName) {
                missing.append((row.id, reference, source))
            }
        }
        Task.detached(priority: .utility) { files.prune(storeName: storeName, keeping: keep) }
        for poster in missing where !customPosterRepairs.contains(poster.reference) {
            customPosterRepairs.insert(poster.reference)
            Task { [weak self] in
                await self?.repairCustomPoster(itemID: poster.itemID, reference: poster.reference, source: poster.source, storeName: storeName)
            }
        }
    }

    /// Downloads a restored poster again and points its title at the new
    /// copy, so every view loads it afresh.
    private func repairCustomPoster(itemID: String, reference: String, source: String, storeName: String) async {
        defer { customPosterRepairs.remove(reference) }
        guard !AppEnvironment.isIsolated(), let owner = try? captureProfileOperation(),
              let data = try? await GalleryTransferService.fetchPoster([source], headers: nil) else { return }
        let files = customPosterFiles
        let id = UUID().uuidString
        let written = await Task.detached(priority: .utility) {
            (try? files.prepareFolder(storeName: storeName)) != nil
                && files.write(data, crop: nil, id: id, storeName: storeName, backupCopy: false)
        }.value
        guard written else { return }
        guard owns(owner), storeName == activeProfileStoreName else {
            files.remove(id: id, storeName: storeName)
            return
        }
        let saved = (try? withMutation(shared: false) { context -> Bool in
            guard let item = try mutationItem(id: itemID, in: context), item.customPosterRef == reference else { return false }
            item.customPosterRef = CustomPosterReference.make(id)
            try save(context: context)
            return true
        }) ?? false
        if !saved { files.remove(id: id, storeName: storeName) }
    }
}

// MARK: - Recovery copies before AI-client changes (ADR-0026)

extension LibraryStore {
    /// How many recovery copies made before MCP changes are kept per folder.
    static let mcpRecoverySnapshotLimit = 10

    /// Writes a verified copy of the active profile's store to its
    /// IdentityRecovery folder before an MCP client changes the library,
    /// keeping the newest `mcpRecoverySnapshotLimit` of them. Returns nil for
    /// an in-memory store, which has nothing on disk to copy.
    @discardableResult
    func createMCPRecoverySnapshot(reason: String) throws -> URL? {
        guard !inMemory else { return nil }
        guard let owner = profileContainer ?? container, let configuration = owner.configurations.first else {
            throw ImportError.storeUnavailable
        }
        try flushPendingProgress()
        let tag = reason.filter { $0.isLetter || $0.isNumber || $0 == "_" }.prefix(48)
        return try recoveryCopy(of: configuration.url, kind: Self.mcpRecoveryReasonPrefix, tag: String(tag), keep: Self.mcpRecoverySnapshotLimit)
    }

    /// A verified copy of a store beside it; only the newest `keep` of its
    /// kind stay.
    private func recoveryCopy(of store: URL, kind: String, tag: String = "", keep: Int) throws -> URL {
        let directory = store.deletingLastPathComponent().appendingPathComponent("IdentityRecovery", isDirectory: true)
        let copy = try SQLiteRecoverySnapshot.create(source: store, directory: directory, reason: kind + tag)
        SQLiteRecoverySnapshot.prune(directory: directory, sourceStore: store.lastPathComponent, reasonPrefix: kind, keep: keep)
        return copy
    }

    nonisolated static let mcpRecoveryReasonPrefix = "mcp-"
}

// MARK: - Recommendations (ADR-0027)

extension LibraryStore {
    /// Opened titles that were never saved are remembered up to this many.
    static let visitLimit = 300
    /// Opening a page again within this time is the same visit.
    static let visitGap: TimeInterval = 30 * 60

    /// Keeps what the page says about the title, for the caller to save.
    /// Returns whether that was news; nil for a preview, which says nothing.
    @discardableResult
    fileprivate func recordFacts(_ details: DetailsDto, itemID: String, in context: ModelContext) -> Bool? {
        guard let facts = ProviderFacts(details),
              let stored = try? context.fetch(FetchDescriptor<TitleFacts>(predicate: #Predicate { $0.itemID == itemID })) else { return nil }
        if let row = stored.first { return facts.apply(to: row, at: mutationClock()) }
        let row = TitleFacts(itemID: itemID)
        facts.apply(to: row, at: mutationClock())
        context.insert(row)
        return true
    }

    private func signal(_ itemID: String, in context: ModelContext) throws -> TitleSignal {
        if let row = try context.fetch(FetchDescriptor<TitleSignal>(predicate: #Predicate { $0.itemID == itemID })).first { return row }
        let row = TitleSignal(itemID: itemID)
        context.insert(row)
        return row
    }

    /// Forgets that title pages were opened, and what was known about titles
    /// that are not kept anywhere now; nil for every title. A choice not to
    /// be suggested a title stays.
    fileprivate func forgetVisits(itemID: String?, in context: ModelContext) throws {
        let rows = try itemID.map { id in
            try context.fetch(FetchDescriptor<TitleSignal>(predicate: #Predicate { $0.itemID == id }))
        } ?? context.fetch(FetchDescriptor<TitleSignal>())
        for row in rows {
            if row.dismissedAt == nil { context.delete(row) } else {
                row.opens = 0
                row.lastOpened = nil
                row.shownScore = 0
                row.shownDay = 0
            }
        }
        try forgetFactsOfUnsavedTitles(itemID: itemID, in: context)
    }

    /// What pages said about titles that have no row of their own; nil for all.
    private func forgetFactsOfUnsavedTitles(itemID: String? = nil, in context: ModelContext) throws {
        if let itemID {
            if try mutationItem(id: itemID, in: context) == nil, let facts = try facts(itemID: itemID, in: context) { context.delete(facts) }
            return
        }
        let stored = Set(try context.fetch(FetchDescriptor<StoredMediaItem>()).map(\.id))
        for row in try context.fetch(FetchDescriptor<TitleFacts>()) where !stored.contains(row.itemID) { context.delete(row) }
    }

    /// The title's page was opened. A title that isn't saved keeps enough to
    /// be found again.
    func recordOpen(details: DetailsDto) throws {
        guard details.type != "Download", PlaybackKind.catalogue(details.type) != .live else { return }
        try withMutation(shared: false) { context in
            let id = try resolvedItemID(for: details, in: context)
            let row = try signal(id, in: context)
            let now = mutationClock()
            guard row.lastOpened.map({ now.timeIntervalSince($0) > Self.visitGap }) ?? true else { return }
            row.opens += 1
            row.lastOpened = now
            describe(row, name: details.name, mediaType: details.type, year: details.year, posterURL: details.posterUrl,
                     posterHeaders: details.posterHeaders, providerName: details.provider, providerID: details.providerId, url: details.url)
            row.runtimeMinutes = details.durationMinutes ?? row.runtimeMinutes
            if try mutationItem(id: id, in: context) == nil {
                recordFacts(details, itemID: id, in: context)
            }
            try save(context: context, notify: false)
        }
    }

    private func describe(_ row: TitleSignal, name: String, mediaType: String, year: Int?, posterURL: String?,
                          posterHeaders: [String: String]?, providerName: String, providerID: String?, url: String) {
        row.name = name
        row.mediaType = mediaType
        row.year = year ?? row.year
        row.posterURL = posterURL ?? row.posterURL
        row.posterHeadersData = TitleSignal.encodedHeaders(posterHeaders)
        row.providerName = providerName
        row.providerID = providerID
        row.url = url
    }

    /// Drops the oldest visits past the limit, and facts nothing refers to.
    /// Once at each opening of the library: a visit too many does no harm.
    func pruneVisits() throws {
        try withMutation(shared: false) { context in
            guard try context.fetchCount(FetchDescriptor<TitleSignal>()) > Self.visitLimit else { return }
            let saved = Set(try titles(in: context).map(\.id))
            let signals = try context.fetch(FetchDescriptor<TitleSignal>(sortBy: [SortDescriptor(\.lastOpened, order: .reverse)]))
            let visits = signals.filter { !saved.contains($0.itemID) && $0.dismissedAt == nil }
            guard visits.count > Self.visitLimit else { return }
            for row in visits.dropFirst(Self.visitLimit) { context.delete(row) }
            let kept = saved.union(visits.prefix(Self.visitLimit).map(\.itemID))
            for row in try context.fetch(FetchDescriptor<TitleFacts>()) where !kept.contains(row.itemID) { context.delete(row) }
            try save(context: context, notify: false)
        }
    }

    /// Home showed these titles as suggestions: they count once a day.
    func recordSuggested(itemIDs: Set<String>, day: Int) throws {
        guard !itemIDs.isEmpty else { return }
        try withMutation(shared: false) { context in
            let now = mutationClock()
            let ids = Array(itemIDs)
            let known = try context.fetch(FetchDescriptor<TitleSignal>(predicate: #Predicate { ids.contains($0.itemID) }))
            let byID = Dictionary(known.map { ($0.itemID, $0) }, uniquingKeysWith: { first, _ in first })
            var changed = false
            for id in ids {
                let row = byID[id] ?? TitleSignal(itemID: id)
                if row.modelContext == nil { context.insert(row) }
                changed = row.markShown(day: day, now: now) || changed
            }
            if changed { try save(context: context, notify: false) }
        }
    }

    /// "Not Interested", or its Undo. The title stays in the library.
    func setSuggested(_ suggested: Bool, title: RecommendationTitle) throws {
        try withMutation(shared: false) { context in
            let row = try signal(title.id, in: context)
            guard (row.dismissedAt == nil) != suggested else { return }
            row.dismissedAt = suggested ? nil : mutationClock()
            if let source = title.sources.first {
                describe(row, name: title.name, mediaType: title.mediaType, year: title.year, posterURL: title.posterURL,
                         posterHeaders: title.posterHeaders, providerName: source.providerName, providerID: source.providerID, url: source.url)
            }
            try save(context: context, notify: false)
        }
    }

    /// Settings ▸ Library ▸ Reset Recommendations: which pages were opened,
    /// what was suggested and what was turned down. The library stays.
    func resetRecommendationSignals() throws {
        try withMutation(shared: false) { context in
            for row in try context.fetch(FetchDescriptor<TitleSignal>()) { context.delete(row) }
            try forgetFactsOfUnsavedTitles(in: context)
            try save(context: context)
        }
    }

    fileprivate func facts(itemID: String, in context: ModelContext) throws -> TitleFacts? {
        try context.fetch(FetchDescriptor<TitleFacts>(predicate: #Predicate { $0.itemID == itemID })).first
    }

    /// What TMDB answered about the title's logo, and when (`TitleLogos`).
    func tmdbLogo(itemID: String) throws -> (path: String, checkedAt: Date)? {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        guard let row = try facts(itemID: itemID, in: context), let path = row.tmdbLogoPath, let date = row.tmdbLogoAt else { return nil }
        return (path, date)
    }

    /// Keeps it with a title that is saved or was opened; for any other
    /// there is nothing to keep it with.
    func recordTMDbLogo(_ path: String, itemID: String) throws {
        try withMutation(shared: false) { context in
            var row = try facts(itemID: itemID, in: context)
            if row == nil, try mutationItem(id: itemID, in: context) != nil {
                let new = TitleFacts(itemID: itemID)
                context.insert(new)
                row = new
            }
            guard let row else { return }
            row.tmdbLogoPath = path
            row.tmdbLogoAt = mutationClock()
            try save(context: context, notify: false)
        }
    }

    /// Plots still without a vector, the most recently used titles first.
    func plotsWithoutVector(limit: Int) throws -> [(itemID: String, plot: String)] {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        var descriptor = FetchDescriptor<TitleFacts>(predicate: #Predicate { $0.plot != nil && $0.plotVector == nil },
                                                     sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        descriptor.fetchLimit = limit
        return try context.fetch(descriptor).compactMap { row in row.plot.map { (row.itemID, $0) } }
    }

    /// Keeps the vectors made for plots that have not changed since.
    func savePlotVectors(_ vectors: [(itemID: String, plot: String, vector: Data)]) throws {
        guard !vectors.isEmpty else { return }
        try withMutation(shared: false) { context in
            let ids = vectors.map(\.itemID)
            let rows = try context.fetch(FetchDescriptor<TitleFacts>(predicate: #Predicate { ids.contains($0.itemID) }))
            let byID = Dictionary(rows.map { ($0.itemID, $0) }, uniquingKeysWith: { first, _ in first })
            for made in vectors {
                if let row = byID[made.itemID], row.plot == made.plot { row.plotVector = made.vector }
            }
            if context.hasChanges { try save(context: context, notify: false) }
        }
    }

    /// Nothing saved, played or put on a page yet.
    func isEmptyLibrary() throws -> Bool {
        guard let context else { throw ImportError.storeUnavailable }
        try persistenceFault?(.queryRead)
        return try context.fetchCount(FetchDescriptor<StoredMediaItem>()) == 0
            // A title can sit on a page without being saved.
            && context.fetchCount(FetchDescriptor<LibraryPageEntry>()) == 0
    }

    /// The databases the recommender reads off the main thread; nil while
    /// they can't be read, or a restore is writing them.
    var recommendationStores: RecommendationReader.Stores? {
        guard !isImporting, profileStoreHealth == .available, libraryContext != nil, let container else { return nil }
        return .init(library: profileContainer ?? container, downloads: container)
    }
}

extension LibraryStore {
    /// Plays a suggested title where it was left, or from its start. The
    /// player opens at once and the title's page loads behind its spinner.
    func playSuggestion(_ title: RecommendationTitle, appState: AppState) {
        guard let source = title.sources.first else { return }
        let page = DetailCoordinate.libraryItem(id: source.id, provider: source.providerName, providerID: source.providerID, url: source.url)
        openAndPlay(title.name, provider: source.providerID ?? source.providerName, url: source.url, appState: appState, savedData: { store in
            guard let saved = await appState.savedDetails(for: page) else { return nil }
            return saved.isSeries ? (try? store.startingPoint(in: saved, itemID: source.id))?.episode?.data : saved.movieData
        }) { store, details in
            try store.startingPoint(in: details, itemID: source.id)
        }
    }

    /// What Play on the title's own page would start: the episode in progress,
    /// else the next one not watched, else the first; a film where it was left.
    func startingPoint(in details: DetailsDto, itemID: String) throws -> (episode: EpisodeDto?, position: Double?) {
        let saved = try item(id: itemID)
        guard details.isSeries else {
            let position = saved?.progressSeconds ?? 0
            let finished = WatchProgressPolicy.isWatched(position: position, duration: saved?.totalDurationSeconds ?? 0)
            return (nil, position > WatchProgressPolicy.minimumResumeSeconds && !finished ? position : nil)
        }
        let pick = NextEpisodeResolver.pick(in: details, progress: try episodeProgress(itemID: itemID, episodes: details.episodes),
                                            last: saved.map { .init(data: $0.lastEpisodeData, season: $0.lastSeason, episode: $0.lastEpisode, audio: $0.lastAudio) })
        guard let episode = pick?.episode ?? details.episodes.first else { throw ResumeError.invalidRemoteDetails }
        return (episode, pick?.resumeAt)
    }
}
