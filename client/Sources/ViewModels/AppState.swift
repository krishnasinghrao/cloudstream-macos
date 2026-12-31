import Accessibility
import CryptoKit
import SwiftUI
import WebKit

/// Root navigation destinations (native macOS sidebar). Settings lives in the
/// standard `Settings` scene (⌘,), not the sidebar.
enum AppDestination: Hashable {
    case home
    case search
    case watching
    case planToWatch
    case completed
    case favorites
    case onHold
    case dropped
    case downloaded
    case history
    case extensions
    /// One of the user's library pages (ADR-0021), by ID.
    case page(String)
    /// The shot gallery (ADR-0024): the Gallery tab with its stills and
    /// boards, or one board's page by ID.
    case gallery
    case board(String)

    /// The Library collection this destination shows, if any.
    var libraryCollection: LibraryCollection? {
        switch self {
        case .watching: .watching
        case .planToWatch: .planToWatch
        case .completed: .completed
        case .onHold: .onHold
        case .dropped: .dropped
        case .favorites: .favorites
        case .home, .search, .downloaded, .history, .extensions, .page, .gallery, .board: nil
        }
    }

    /// The screen's title. Pages are named by the user; see LibraryPageView.
    var title: String {
        switch self {
        case .home: "Home"
        case .search: "Search"
        case .watching: "Watching"
        case .planToWatch: "Plan to Watch"
        case .favorites: "Favorites"
        case .completed: "Completed"
        case .onHold: "On Hold"
        case .dropped: "Dropped"
        case .downloaded: "Downloads"
        case .history: "History"
        case .extensions: "Extensions"
        case .page: "Page"
        case .gallery: "Gallery"
        case .board: "Board"
        }
    }

    /// Screens whose titles the window's search field filters instead of searching providers.
    var filtersLibrary: Bool {
        switch self {
        case .page, .gallery, .board: return true
        default: return libraryCollection != nil
        }
    }
}

/// Details are pushed onto the NavigationStack; coordinates let us push before
/// the network call resolves and swap in the loaded DTO.
extension StoredMediaItem {
    /// The title page this library entry opens (`WindowSession.openLibraryItem`).
    var detailCoordinate: DetailCoordinate {
        .libraryItem(id: id, provider: providerName, providerID: providerID, url: providerURL)
    }
}

enum DetailCoordinate: Hashable {
    case result(SearchResultDto)
    case libraryItem(id: String, provider: String, providerID: String? = nil, url: String)

    var provider: String {
        switch self {
        case .result(let result): return result.provider
        case .libraryItem(_, let provider, _, _): return provider
        }
    }

    /// Unambiguous provider reference for the details request.
    var requestProvider: String {
        switch self {
        case .result(let result): return result.providerKey
        case .libraryItem(_, let provider, let providerID, _): return providerID ?? provider
        }
    }

    var url: String {
        switch self {
        case .result(let result): return result.url
        case .libraryItem(_, _, _, let url): return url
        }
    }

    /// The title's library identity: the key of its info page on disk.
    var savedKey: String {
        switch self {
        case .result(let result): return result.id
        case .libraryItem(_, let provider, let providerID, let url):
            return LibraryIdentity.key(providerID: providerID, providerName: provider, url: url)
        }
    }
}

/// Application-scoped services, connection health, caches and player session.
/// Main-window navigation and searches are owned by WindowSession.
@MainActor
@Observable
final class AppState {
    static let shared = AppState()

    @ObservationIgnored private let launchedAt = ContinuousClock.now
    var windowSession: WindowSession { WindowSessionRegistry.shared.routedSession }
    @ObservationIgnored private var detailsCache = DetailsCache()
    /// Title pages being loaded for a resting pointer (`prefetchDetails`).
    @ObservationIgnored private var hoverPrefetches: Set<DetailCoordinate> = []
    /// Info pages saved on disk.
    @ObservationIgnored private let detailsPages = DetailsPageStore(directory: DetailsPageStore.defaultDirectory())
    @ObservationIgnored private var detailsSaveTask: Task<Void, Never>?
    /// Advanced by Clear Cache, so a save already under way cannot bring a page back.
    @ObservationIgnored private var detailsSaveGeneration: UInt64 = 0
    /// Advanced by provider setting changes made in this app (address,
    /// credentials, per-provider enable state).
    private var providerSettingsGeneration: UInt64 = 0
    private var detailsGeneration: DetailsCache.Generation {
        .init(engine: connection.generation, extensions: extensions.providerGeneration, settings: providerSettingsGeneration)
    }

    /// Hashable form of the current provider-data generation for other caches.
    var providerDataGeneration: [UInt64] { [connection.generation, extensions.providerGeneration, providerSettingsGeneration] }

    /// A provider's address, credentials or enable state changed: details
    /// loaded before the change are no longer authoritative.
    func providerSettingsChanged() {
        providerSettingsGeneration &+= 1
        RecentSearchResults.shared.removeAll()
        rememberExtensionSetup()
    }

    /// Backups don't wait for the engine: they hold the repositories and the
    /// switched-off providers as of the last change.
    private func rememberExtensionSetup() {
        Task { await BackupService.shared.refreshExtensionSetup(appState: self) }
    }

    /// True when the details shown for `coordinate` come from an earlier
    /// engine/provider configuration or are older than the freshness window.
    func detailsAreStale(for coordinate: DetailCoordinate) -> Bool {
        detailsCache.isStale(coordinate, generation: detailsGeneration)
    }

    /// When the page held for `coordinate` was loaded, while it is not
    /// current: saved on disk, from an earlier configuration or too old.
    /// Nil for a current page.
    func detailsSavedAt(for coordinate: DetailCoordinate) -> Date? {
        detailsCache.savedAt(coordinate, generation: detailsGeneration)
    }

    /// A copy of `coordinate`'s info page to show at once while it loads
    ///: the one held in memory, else the one saved on disk. Nil
    /// when the held copy is current, which `loadDetails` returns at once.
    func savedDetails(for coordinate: DetailCoordinate) async -> DetailsDto? {
        if detailsCache.current(coordinate, generation: detailsGeneration) != nil { return nil }
        if let snapshot = detailsCache.snapshot(coordinate) { return snapshot }
        let store = detailsPages
        let key = coordinate.savedKey
        guard let page = await Task.detached(priority: .userInitiated, operation: { store.read(key) }).value else { return nil }
        // A page loaded meanwhile wins.
        if let snapshot = detailsCache.snapshot(coordinate) { return snapshot }
        detailsCache.restore(page.details, for: coordinate, savedAt: page.savedAt,
                             keeping: WindowSessionRegistry.shared.activeDetailKeys)
        return page.details
    }

    private func saveDetails(_ details: DetailsDto, key: String) {
        let previous = detailsSaveTask
        let store = detailsPages
        let generation = detailsSaveGeneration
        detailsSaveTask = Task { [weak self] in
            await previous?.value
            guard let self, generation == self.detailsSaveGeneration else { return }
            await Task.detached(priority: .utility) { store.write(details, key: key) }.value
        }
    }

    /// Clear Cache: forgets every saved info page. Open pages stay.
    func clearSavedDetails() {
        detailsSaveGeneration &+= 1
        let previous = detailsSaveTask
        let store = detailsPages
        detailsSaveTask = Task.detached(priority: .utility) {
            await previous?.value
            store.removeAll()
        }
    }

    /// Bytes the saved info pages occupy on disk.
    func savedDetailsBytes() async -> Int64 {
        await detailsSaveTask?.value
        let store = detailsPages
        return await Task.detached(priority: .utility) { store.sizeBytes() }.value
    }
    func navigateTo(_ destination: AppDestination) { windowSession.navigateTo(destination) }
    func perform(_ route: DeepLinkRoute) { windowSession.perform(route) }

    // Engine
    private(set) var connection = EngineConnection() {
        didSet {
            connectionSubscribers.values.forEach { $0.yield(connection) }
            SmokeStatus.publish(connection)
        }
    }
    @ObservationIgnored private var connectionSubscribers: [UUID: AsyncStream<EngineConnection>.Continuation] = [:]

    func waitForUsableEngine() async throws {
        let id = UUID()
        let changes = AsyncStream<EngineConnection>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            connectionSubscribers[id] = continuation
            continuation.yield(connection)
        }
        defer { connectionSubscribers.removeValue(forKey: id) }
        try await EngineConnection.awaitUsable(in: changes)
    }
    var daemonState: DaemonState { connection.daemonState }
    var daemonVersion: String?
    let extensions = ExtensionsStore()
    var providers: [PluginDto] { extensions.plugins }
    var repositories: [RepositoryDto] { extensions.repositories }
    private var engineGeneration: UInt64 { connection.generation }

    // Player
    let player = PlayerViewModel()
    let preferences = UserPreferences.shared

    /// Last /health snapshot (extension restore progress, safe mode, policy).
    var engineHealth: HealthDto? { connection.health }
    private var healthWatchTask: Task<Void, Never>?
    /// Read-only extensions refresh so engine-side background results (updates,
    /// revocations) reach the UI and notifications without user action.
    private var extensionsPollTask: Task<Void, Never>?
    #if DEBUG
    private var uiTestExtensionImported = false
    #endif

    private var bootstrapTask: Task<Void, Never>?
    private var observingEngine = false
    private var connectionTask: Task<Void, Never>?
    private var verificationTask: Task<Void, Never>?
    private var solvePollTask: Task<Void, Never>?
    private var mediaPollTask: Task<Void, Never>?
    private var webViewPollTask: Task<Void, Never>?

    private init() {
        // Bootstrap reconciles once per engine; later installs, removals and
        // enable changes reach the library through this.
        extensions.onProvidersChanged = { [weak self] in
            // Results remembered from the old set of extensions could show
            // one that's gone, turned off or updated.
            RecentSearchResults.shared.removeAll()
            guard let self, self.isEngineBootstrapped, LibraryStore.shared.profileStoreHealth == .available else { return }
            self.reconcileLibraryIdentities()
        }
        extensions.onRefreshed = { [weak self] in self?.rememberExtensionSetup() }
        extensions.onExtensionsRemoved = { [weak self] removed, installed in
            self?.preferences.pruneSources(removedProviders: removed, installedProviders: installed)
        }
    }

    var isEngineReady: Bool { connection.isReady }
    var isEngineBootstrapped: Bool { connection.isUsable }

    /// Whether work nobody waits for may ask an extension: not while a video
    /// plays, and not just after waking, when a failure says nothing about its site.
    var mayUseExtensionsInBackground: Bool {
        isEngineBootstrapped && ConnectivityMonitor.shared.isOnline && ConnectivityMonitor.shared.isSettled && !player.isActive
    }

    /// Application-scoped, idempotent observation. Streams are independent
    /// replayable subscriptions, never reconsumed by a replacement window.
    func observeEngine() {
        guard !observingEngine else { return }
        observingEngine = true
        // Which version wrote what follows, and on what Mac.
        let info = Bundle.main.infoDictionary ?? [:], system = ProcessInfo.processInfo.operatingSystemVersion
        DaemonLog.client("app.started", fields: [
            "version": info["CFBundleShortVersionString"] as? String ?? "?", "build": info["CFBundleVersion"] as? String ?? "?",
            "macOS": "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)",
            "memoryGB": String(ProcessInfo.processInfo.physicalMemory >> 30),
        ])
        connection.invalidate(DaemonSupervisor.shared.state)
        connectionTask = Task { [weak self] in
            guard let self else { return }
            for await snapshot in DaemonSupervisor.shared.connectionChanges {
                guard !Task.isCancelled else { return }
                guard snapshot == DaemonSupervisor.shared.connectionSnapshot else { continue }
                if case .ready = snapshot.state, let endpoint = snapshot.endpoint {
                    guard connection.endpoint != endpoint || connection.isFailed else { continue }
                    resetEngineWork()
                    connection.beginVerification(endpoint)
                    let generation = engineGeneration
                    verificationTask = Task { [weak self] in
                        await self?.verifyConnection(endpoint, generation: generation)
                    }
                } else {
                    resetEngineWork()
                    connection.invalidate(snapshot.state)
                }
            }
        }
    }

    private func verifyConnection(_ endpoint: DaemonEndpoint, generation: UInt64) async {
        var generation = generation
        var failures = 0
        var health: HealthDto?
        // Transport ownership belongs to the supervisor. Verification never
        // writes an endpoint from a queued old event into the client actor.
        while true {
            health = nil
            var lastError: Error?
            for attempt in 1...3 {
                guard generation == engineGeneration, !Task.isCancelled else { return }
                do { health = try await DaemonClient.shared.connectAndVerify(); break }
                catch {
                    lastError = error
                    if attempt < 3 {
                        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                    }
                }
            }
            guard generation == engineGeneration, !Task.isCancelled,
                  endpoint == DaemonSupervisor.shared.endpoint else { return }
            guard health == nil, let lastError else { break }
            connection.fail(lastError.localizedDescription, generation: generation)
            // The supervisor still reports this engine ready: verify it again
            // later instead of staying failed until a restart (APP-02). A new
            // supervisor snapshot cancels this task.
            failures += 1
            do { try await Task.sleep(for: EngineConnection.reverifyDelay(after: failures)) } catch { return }
            guard generation == engineGeneration, !Task.isCancelled, connection.isFailed,
                  case .ready = DaemonSupervisor.shared.state, endpoint == DaemonSupervisor.shared.endpoint else { return }
            DaemonLog.client("engine.reverify", fields: ["failures": String(failures)])
            connection.beginVerification(endpoint)
            generation = engineGeneration
        }
        if let health {
            guard connection.acceptHealth(health, generation: generation) else { return }
            daemonVersion = health.version
            DaemonLog.client("engine.answered", fields: ["msSinceLaunch": String(Int((ContinuousClock.now - launchedAt) / .milliseconds(1)))])
            // A relayed stream belonged to the previous engine (section 9).
            player.engineReconnected()
            startSolvePolling()
            startWebViewPolling()
            bootstrapTask = Task { [weak self] in await self?.bootstrap() }
        }
    }

    private func resetEngineWork() {
        WindowSessionRegistry.shared.cancelAllSearches()
        verificationTask?.cancel()
        bootstrapTask?.cancel()
        extensions.engineChanged()
        WebViewSolverService.shared.reset()
        // An early search ended with the old engine.
        TitleWarmup.shared.reset()
        MediaResolverService.shared.reset()
        WebViewSessionService.shared.reset()
        WebContentNetworkPolicy.shared.reset()
        // Artwork's proxy went with the old engine too.
        ArtworkEgress.shared.reset()
        solvePollTask?.cancel()
        mediaPollTask?.cancel()
        webViewPollTask?.cancel()
        healthWatchTask?.cancel()
        healthWatchTask = nil
        extensionsPollTask?.cancel()
    }

    func stopApplicationTasks() {
        observingEngine = false
        connectionTask?.cancel(); connectionTask = nil
        resetEngineWork()
        noticeDismissTask?.cancel()
        connection.invalidate(.initializing)
    }

    /// Restarts the engine; `safeMode` starts it without loading extension code.
    func restartEngine(safeMode: Bool) {
        DaemonSupervisor.shared.restart(safeMode: safeMode)
    }

    /// The engine can't read its list of extensions, and starting it again changes nothing.
    var isExtensionListDamaged: Bool { connection.isFailed && connection.health?.recoveryError != nil }

    func startWithoutExtensions() {
        do {
            try EngineDataRoot.setStateAside()
            DaemonLog.client("engine.state_set_aside")
            DaemonSupervisor.shared.restart()
        } catch { presentError("Couldn't set the damaged list aside: \(error.localizedDescription)") }
    }

    /// Extensions restore in the background after the engine is reachable.
    /// /health answers when that has finished; then refresh the installed list once.
    private func watchExtensionRestore(generation: UInt64) {
        guard healthWatchTask == nil else { return }
        healthWatchTask = Task { [weak self] in
            guard let self else { return }
            defer { if generation == engineGeneration { healthWatchTask = nil } }
            var watch = EngineConnection.RestoreWatch(now: ContinuousClock.now)
            while !watch.expired(at: ContinuousClock.now) {
                guard generation == engineGeneration, !Task.isCancelled else { return }
                var restored = false
                do {
                    let health = try await DaemonClient.shared.connectAndVerify(untilRestored: true)
                    guard generation == engineGeneration, !Task.isCancelled else { return }
                    guard connection.acceptHealth(health, generation: generation) else {
                        return
                    }
                    watch.note(health.extensions, at: ContinuousClock.now)
                    restored = connection.providersRestored
                    if EngineConnection.RestoreWatch.step(isLocked: AppLock.shared.isLocked, providersRestored: restored) == .bootstrap {
                        await bootstrap()
                        guard generation == engineGeneration, !Task.isCancelled else { return }
                        if isEngineBootstrapped { return }
                    }
                } catch {
                    guard generation == engineGeneration, !Task.isCancelled else { return }
                    // A transient /health failure does not abandon restoration.
                    DaemonLog.client("engine.restore_health_retry", fields: ["error": error.localizedDescription])
                }
                let step = EngineConnection.RestoreWatch.step(isLocked: AppLock.shared.isLocked, providersRestored: restored)
                do { try await Task.sleep(for: .seconds(step == .hold ? 2 : 1)) } catch { return }
                if step == .hold { watch.hold(at: ContinuousClock.now) }
            }
            guard generation == engineGeneration, !Task.isCancelled else { return }
            connection.fail("Provider restoration did not complete. Restart the engine to retry.", generation: generation)
        }
    }

    #if DEBUG
    /// UI tests only (Debug builds, isolated data root): import a local fixture
    /// extension through developer mode so install/enable/uninstall flows can be
    /// driven without network access. Absent from Release builds.
    private func importUITestExtensionIfRequested() async {
        let environment = ProcessInfo.processInfo.environment
        guard environment["CS_IN_MEMORY_DB"] == "1", let path = environment["CS_UITEST_DEVELOPER_EXTENSION"],
              !uiTestExtensionImported else { return }
        uiTestExtensionImported = true
        await extensions.setDeveloperMode(true)
        await extensions.installExtensionFile(URL(fileURLWithPath: path))
        await extensions.refresh()
    }
    #endif

    /// Matches titles saved before provider identity was recorded against the
    /// installed providers. Runs when an engine becomes usable and whenever
    /// the installed providers change, so a title that only now has exactly
    /// one candidate is bound without waiting for the next launch. Ambiguous
    /// or missing providers stay unresolved for an explicit choice.
    ///
    /// A pass with the same provider catalog and library as the last one can
    /// change nothing, so it is skipped, and the unresolved count is logged
    /// only when it changes.
    func reconcileLibraryIdentities() {
        let catalog = LibraryIdentityMigration.catalog(plugins: providers)
        let fingerprint = IdentityReconcileFingerprint(catalog: catalog, store: LibraryStore.shared)
        guard fingerprint != lastIdentityReconcile else { return }
        do {
            let report = try LibraryStore.shared.migrateProviderIdentities(providers: catalog)
            if report.unresolved.count != lastUnresolvedIdentityCount, !report.unresolved.isEmpty {
                DaemonLog.client("library.identity_unresolved", fields: ["count": "\(report.unresolved.count)"])
            }
            lastUnresolvedIdentityCount = report.unresolved.count
            // Recorded after the pass, whose own changes bump the library version.
            lastIdentityReconcile = IdentityReconcileFingerprint(catalog: catalog, store: LibraryStore.shared)
        } catch {
            presentError("Couldn't update library identities: \(error.localizedDescription)")
        }
    }

    struct IdentityReconcileFingerprint: Equatable {
        let providers: [String]
        let profileGeneration: UInt64
        let libraryVersion: UInt64
        @MainActor init(catalog: [LibraryIdentityMigration.Provider], store: LibraryStore) {
            providers = catalog.map { "\($0.id)\u{1F}\($0.name)" }.sorted()
            profileGeneration = store.profileGeneration
            libraryVersion = store.version
        }
    }
    @ObservationIgnored private var lastIdentityReconcile: IdentityReconcileFingerprint?
    @ObservationIgnored private var lastUnresolvedIdentityCount = 0

    /// Whether a saved title has no usable provider installation: none was
    /// recorded, or the recorded one is no longer installed. Only answered
    /// from a complete provider list, so a starting engine never makes every
    /// title look orphaned.
    func isProviderMissing(_ providerID: String?) -> Bool {
        guard let providerID, !providerID.isEmpty else { return true }
        guard isEngineBootstrapped, extensions.refreshError == nil else { return false }
        return !providers.contains { $0.providerIds?.contains(providerID) == true }
    }

    /// Provider IDs and names of the installed extensions, or nil while the
    /// list is incomplete.
    var installedProviderKeys: Set<String>? {
        guard isEngineBootstrapped, extensions.refreshError == nil else { return nil }
        return Set(providers.flatMap { ($0.providerIds ?? []) + $0.providers })
    }

    /// Refreshes the authoritative saved state without remote repository sync.
    func bootstrap() async {
        guard isEngineReady else { return }
        let generation = engineGeneration
        guard connection.providersRestored else { watchExtensionRestore(generation: generation); return }
        let refreshed = await extensions.refresh()
        guard generation == engineGeneration, !Task.isCancelled else { return }
        guard refreshed else { watchExtensionRestore(generation: generation); return }
        reconcileLibraryIdentities()
        // Credentials never persist in the engine; await resend for this generation.
        let credentialFailures = await ProviderCredentialStore.resendAll(availableProviderIds: Set(providers.filter(\.isOperational).flatMap { $0.providerIds ?? [] }))
        guard generation == engineGeneration, !Task.isCancelled else { return }
        if !credentialFailures.isEmpty {
            presentError(Self.credentialMessage(credentialFailures))
        }
        #if DEBUG
        await importUITestExtensionIfRequested()
        #endif
        if preferences.activeProvider.isEmpty, let first = providers.first {
            preferences.activeProvider = first.providers.first ?? ""
        }
        // Still the same healthy engine (no restart raced the sync)?
        if isEngineReady && refreshed {
            let wasUsable = connection.isUsable
            guard connection.markUsable(generation: generation) else { return }
            if !wasUsable {
                DaemonLog.client("engine.usable", fields: ["msSinceLaunch": String(Int((ContinuousClock.now - launchedAt) / .milliseconds(1)))])
                ArtworkRetry.shared.bump()
            }
            // Downloads that waited for this engine.
            DownloadService.shared.drainQueue()
            extensionsPollTask?.cancel()
            extensionsPollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30 * 60))
                    guard let self, generation == self.engineGeneration, self.isEngineReady else { return }
                    await self.extensions.refresh()
                }
            }
            // The refresh above came before the engine counted as usable.
            await BackupService.shared.refreshExtensionSetup(appState: self)
            // Provider capabilities (homepage, VPN) for Discover and Extensions.
            await DiscoverStore.shared.refreshProviders(preferences: preferences)
        }
    }

    /// - Parameter failures: the reason for each provider ID, which ends in the provider's name.
    static func credentialMessage(_ failures: [String: String]) -> String {
        let names = Set(failures.keys.map { $0.split(separator: ":", maxSplits: 1).last.map(String.init) ?? $0 }).sorted()
        let reason = failures.min { $0.key < $1.key }?.value ?? ""
        return "Couldn't sign in again to \(names.joined(separator: ", ")): \(reason) Check them in Extensions."
    }

    /// User-actionable failure from a screen that has nowhere better to show
    /// it (library resume, repo sync, downloads). Rendered by the root banner.
    var transientError: String?

    func presentError(_ message: String) {
        transientError = message
        announce(message)
    }

    /// VoiceOver says what appears at the window's edge, away from where it is.
    private func announce(_ message: String) {
        guard !AppLock.shared.isLocked else { return }
        AccessibilityNotification.Announcement(message).post()
    }

    func dismissTransientError() {
        transientError = nil
    }

    /// Short confirmation (backup written, restore done). Auto-dismisses.
    var transientNotice: String?
    /// Takes back what the shown confirmation is about, when that is possible.
    private(set) var noticeUndo: (() -> Void)?
    private var noticeDismissTask: Task<Void, Never>?

    func presentNotice(_ message: String, undo: (() -> Void)? = nil) {
        transientNotice = message
        noticeUndo = undo
        announce(message)
        noticeDismissTask?.cancel()
        noticeDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(undo == nil ? 4 : 8))
            guard !Task.isCancelled else { return }
            self?.dismissNotice()
        }
    }

    func dismissNotice() {
        transientNotice = nil
        noticeUndo = nil
    }

    // MARK: - Anti-bot solve polling

    /// While the engine is ready, long-polls `/solve/pending` and drives the
    /// offscreen WebKit solver for parked challenges, and `/media/pending`
    /// for extensions waiting on a WebViewResolver page. Each request
    /// is held by the engine until something is parked (up to 25 s), so an
    /// idle app and engine do not wake each other every few seconds.
    private func startSolvePolling() {
        solvePollTask?.cancel()
        solvePollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isEngineReady else {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                let generation = self.engineGeneration
                let pending: [SolvePendingDto]
                // While attempts run, the list is asked for without holding
                // the request, so a withdrawn task is noticed within a second
                // even when it was the last one.
                let solving = WebViewSolverService.shared.isSolving
                let askedAt = Date()
                do { pending = try await DaemonClient.shared.pendingSolves(waitMs: solving ? 0 : Self.longPollMilliseconds) }
                catch { try? await Task.sleep(for: .seconds(2)); continue }
                guard !Task.isCancelled, self.engineGeneration == generation, self.isEngineReady else { continue }
                WebViewSolverService.shared.withdraw(notListedIn: Set(pending.map(\.taskId)), askedAt: askedAt)
                var started = false
                // Up to the solver's limit at once, never one task twice. A
                // task for a site being solved already joins that attempt.
                for task in pending where !WebViewSolverService.shared.isSolving(taskId: task.taskId) {
                    if !WebViewSolverService.shared.canSolve(targetUrl: task.targetUrl) {
                        DaemonLog.client("solve.rejected_target", fields: ["taskId": task.taskId])
                        continue
                    }
                    if WebViewSolverService.shared.solve(taskId: task.taskId, targetUrl: task.targetUrl, userAgent: task.userAgent) { started = true }
                }
                // Tasks stay listed while they are being solved: do not spin.
                // Short, because a request parked meanwhile waits this long before it begins.
                if (!pending.isEmpty || WebViewSolverService.shared.isSolving) && !started { try? await Task.sleep(for: .milliseconds(500)) }
            }
        }
        mediaPollTask?.cancel()
        mediaPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isEngineReady else {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                let generation = self.engineGeneration
                let pending: [MediaPendingDto]
                do { pending = try await DaemonClient.shared.pendingMedia(waitMs: Self.longPollMilliseconds) }
                catch { try? await Task.sleep(for: .seconds(2)); continue }
                guard !Task.isCancelled, self.engineGeneration == generation, self.isEngineReady else { continue }
                let active = MediaResolverService.shared.activeTaskIds
                let fresh = pending.filter { !active.contains($0.taskId) }
                for task in fresh { MediaResolverService.shared.start(task) }
                // Enforce an unconditional >=250ms sleep on every polling iteration to prevent busy-spinning.
                try? await Task.sleep(for: .milliseconds(max(250, !pending.isEmpty && fresh.isEmpty ? 500 : 250)))
            }
        }
    }

    /// Extension-created WebViews: each command runs in the app's WebKit.
    private func startWebViewPolling() {
        webViewPollTask?.cancel()
        webViewPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isEngineReady else {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                let generation = self.engineGeneration
                let commands: [WebViewCommandDto]
                do { commands = try await DaemonClient.shared.pendingWebViewCommands(waitMs: Self.longPollMilliseconds) }
                catch { try? await Task.sleep(for: .seconds(2)); continue }
                guard !Task.isCancelled, self.engineGeneration == generation, self.isEngineReady else { continue }
                // Each command is handed out once by the engine.
                for command in commands { WebViewSessionService.shared.handle(command) }
            }
        }
    }

    /// How long the engine may hold a pending-work request (it caps at 25 s).
    static let longPollMilliseconds = 25_000

    /// Loads (or returns cached) details for a coordinate. The destination
    /// view owns rendering the failure — no shared "error of the top of the
    /// path" that smears one screen's error onto the next.
    /// - Parameter refresh: bypass both this cache and the daemon's (⌘R).
    func loadDetails(for coordinate: DetailCoordinate, refresh: Bool = false) async -> Result<DetailsDto, Error> {
        if !refresh, let cached = detailsCache.current(coordinate, generation: detailsGeneration) { return .success(cached) }

        if !isEngineBootstrapped {
            // No engine: an earlier copy can still be shown, marked stale. It
            // is never served once an engine is available to revalidate it.
            if !refresh, let snapshot = detailsCache.snapshot(coordinate) { return .success(snapshot) }
            // Asked for while the app starts, by a click or a link. Leaving
            // the page ends the wait, and so does an engine that failed.
            do { try await waitForUsableEngine() } catch { return .failure(error) }
        }
        let generation = detailsGeneration
        do {
            let details = try await DaemonClient.shared.details(
                provider: coordinate.requestProvider,
                url: coordinate.url,
                refresh: refresh
            )
            // Stored under the generation that requested it: a change during
            // the request leaves this entry stale rather than authoritative.
            detailsCache.store(details, for: coordinate, generation: generation,
                               keeping: WindowSessionRegistry.shared.activeDetailKeys)
            if details.localDownloadID == nil { saveDetails(details, key: coordinate.savedKey) }
            return .success(details)
        } catch {
            return .failure(error)
        }
    }

    /// How many title pages a resting pointer may load at once. A sweep across
    /// a shelf never queues more than this behind the extension.
    static let maxHoverPrefetches = 2

    /// Loads a title's page, and its title logo, while the pointer rests on
    /// its card, so opening it a moment later is instant. The open that
    /// follows joins this request in the engine instead of starting another.
    /// Nothing happens without an engine, for a page already held, or when
    /// two pages are already loading this way.
    func prefetchDetails(for coordinate: DetailCoordinate) async {
        guard isEngineBootstrapped,
              detailsCache.current(coordinate, generation: detailsGeneration) == nil,
              !hoverPrefetches.contains(coordinate),
              hoverPrefetches.count < Self.maxHoverPrefetches else { return }
        hoverPrefetches.insert(coordinate)
        defer { hoverPrefetches.remove(coordinate) }
        guard case .success(let details) = await loadDetails(for: coordinate),
              let logo = TitleLogos.request(details.logoUrl, headers: details.posterHeaders) else { return }
        await ImageCache.shared.prefetch([logo])
    }
}

/// Recently viewed details, so back-navigation is instant. An entry is
/// authoritative only for the engine/provider configuration that produced it
/// and for a short time; least recently used entries are evicted first.
struct DetailsCache {
    struct Generation: Equatable {
        var engine: UInt64
        var extensions: UInt64
        var settings: UInt64
    }
    private struct Entry {
        let details: DetailsDto
        /// Nil for a page read from disk: shown, never authoritative.
        let generation: Generation?
        let loadedAt: Date
        var lastUsed: UInt64
    }

    /// Matches the engine's own details cache lifetime.
    static let freshness: TimeInterval = 10 * 60
    static let limit = 12

    private var entries: [DetailCoordinate: Entry] = [:]
    private var tick: UInt64 = 0
    var count: Int { entries.count }

    /// An authoritative hit: same configuration and still fresh.
    mutating func current(_ key: DetailCoordinate, generation: Generation, now: Date = Date()) -> DetailsDto? {
        guard let entry = entries[key], entry.generation == generation,
              now.timeIntervalSince(entry.loadedAt) < Self.freshness, now >= entry.loadedAt else { return nil }
        tick &+= 1
        entries[key]?.lastUsed = tick
        return entry.details
    }

    /// Whatever is held, for display when nothing can be loaded.
    func snapshot(_ key: DetailCoordinate) -> DetailsDto? { entries[key]?.details }

    func isStale(_ key: DetailCoordinate, generation: Generation, now: Date = Date()) -> Bool {
        guard let entry = entries[key] else { return false }
        return entry.generation != generation || now.timeIntervalSince(entry.loadedAt) >= Self.freshness
    }

    /// When a held page that is not current was loaded.
    func savedAt(_ key: DetailCoordinate, generation: Generation, now: Date = Date()) -> Date? {
        isStale(key, generation: generation, now: now) ? entries[key]?.loadedAt : nil
    }

    /// A page saved on disk, held for display until it is revalidated. A
    /// page already held is newer and stays.
    mutating func restore(_ details: DetailsDto, for key: DetailCoordinate, savedAt: Date,
                          keeping active: Set<DetailCoordinate> = []) {
        guard entries[key] == nil else { return }
        tick &+= 1
        entries[key] = Entry(details: details, generation: nil, loadedAt: savedAt, lastUsed: tick)
        evict(keeping: active, except: key)
    }

    mutating func store(_ details: DetailsDto, for key: DetailCoordinate, generation: Generation,
                        keeping active: Set<DetailCoordinate> = [], now: Date = Date()) {
        tick &+= 1
        entries[key] = Entry(details: details, generation: generation, loadedAt: now, lastUsed: tick)
        evict(keeping: active, except: key)
    }

    private mutating func evict(keeping active: Set<DetailCoordinate>, except key: DetailCoordinate) {
        // Open detail pages keep their entry; the rest go oldest-use first.
        let evictable = entries.filter { !active.contains($0.key) && $0.key != key }.sorted { $0.value.lastUsed < $1.value.lastUsed }
        for (candidate, _) in evictable.prefix(max(0, entries.count - Self.limit)) { entries[candidate] = nil }
    }
}

/// Info pages on disk: each page loaded from a provider, one
/// file per title, at most 500 titles and 200 MB, least recently used first,
/// none older than 7 days. Regenerable: Clear Cache removes them. Isolated
/// runs (tests, UI tests) keep nothing.
final class DetailsPageStore: Sendable {
    struct Page: Codable, Sendable {
        let savedAt: Date
        let details: DetailsDto
    }

    static let maximumAge: TimeInterval = 7 * 24 * 60 * 60
    /// A larger page (tens of thousands of episodes) is not saved.
    static let maximumPageBytes = 16 * 1_048_576
    private let directory: URL?
    private let maximumPages: Int
    private let maximumBytes: Int64

    init(directory: URL?, maximumPages: Int = 500, maximumBytes: Int64 = 200 * 1_048_576) {
        self.directory = directory
        self.maximumPages = maximumPages
        self.maximumBytes = maximumBytes
    }

    static func defaultDirectory() -> URL? {
        guard !AppEnvironment.isIsolated() else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CloudStream", isDirectory: true)
            .appendingPathComponent("Details", isDirectory: true)
    }

    private func file(for key: String) -> URL? {
        directory?.appendingPathComponent(SHA256.hash(data: Data(key.utf8)).hexString + ".json")
    }

    /// The saved page, unless it is older than 7 days. Reading counts as use.
    func read(_ key: String, now: Date = Date()) -> Page? {
        guard let file = file(for: key),
              let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= Self.maximumPageBytes,
              let data = try? Data(contentsOf: file),
              let page = try? JSONDecoder().decode(Page.self, from: data) else { return nil }
        guard now.timeIntervalSince(page.savedAt) < Self.maximumAge else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        return page
    }

    /// Atomic; then the store is pruned to its limits.
    func write(_ details: DetailsDto, key: String, now: Date = Date()) {
        guard let directory, let file = file(for: key),
              let data = try? JSONEncoder().encode(Page(savedAt: now, details: Self.storable(details))),
              data.count <= Self.maximumPageBytes else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard (try? data.write(to: file, options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        prune(now: now)
    }

    /// Drops pages unused for 7 days, then the least recently used ones
    /// until the rest fit the page and byte limits.
    func prune(now: Date = Date()) {
        guard let directory else { return }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        var pages: [(url: URL, used: Date, size: Int64)] = []
        for url in files where url.pathExtension == "json" {
            let values = try? url.resourceValues(forKeys: keys)
            let used = values?.contentModificationDate ?? .distantPast
            guard now.timeIntervalSince(used) < Self.maximumAge else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            pages.append((url, used, Int64(values?.fileSize ?? 0)))
        }
        var count = 0
        var bytes: Int64 = 0
        for page in pages.sorted(by: { $0.used > $1.used }) {
            count += 1
            bytes += page.size
            if count > maximumPages || bytes > maximumBytes { try? FileManager.default.removeItem(at: page.url) }
        }
    }

    func removeAll() {
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    func sizeBytes() -> Int64 {
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    }

    /// What is written to disk: request headers can carry cookies or tokens,
    /// so only `Referer` is kept.
    static func storable(_ details: DetailsDto) -> DetailsDto {
        var details = details
        details.posterHeaders = refererOnly(details.posterHeaders)
        details.recommendations = details.recommendations?.map { item in
            var item = item
            item.posterHeaders = refererOnly(item.posterHeaders)
            return item
        }
        details.trailers = details.trailers?.map { trailer in
            TrailerDto(url: trailer.url, referer: trailer.referer, raw: trailer.raw, headers: refererOnly(trailer.headers) ?? [:])
        }
        return details
    }

    private static func refererOnly(_ headers: [String: String]?) -> [String: String]? {
        let referer = headers?.filter { $0.key.caseInsensitiveCompare("Referer") == .orderedSame }
        return (referer?.isEmpty ?? true) ? nil : referer
    }
}


/// For the isolated smoke launch only (`CS_SMOKE_STATUS_FILE` plus an
/// isolated root): the app states which engine it owns and how far that
/// engine's verified connection has come, so a script can check this launch
/// instead of guessing from old log text or unrelated processes. The file
/// holds no token and nothing is written in a normal launch.
@MainActor
enum SmokeStatus {
    static func publish(_ connection: EngineConnection, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard AppEnvironment.isIsolated(environment), !AppEnvironment.isUnitTestHost,
              let path = environment["CS_SMOKE_STATUS_FILE"], path.hasPrefix("/") else { return }
        let phase: String
        switch connection.phase {
        case .launching: phase = "launching"
        case .verifying: phase = "verifying"
        case .restoring: phase = "restoring"
        case .usable: phase = "usable"
        case .recovering: phase = "recovering"
        case .failed: phase = "failed"
        }
        if connection.isUsable { startChecks(environment) }
        let supervisor = DaemonSupervisor.shared
        let resources = Bundle.main.resourceURL
        let status: [String: Any] = [
            "appPID": ProcessInfo.processInfo.processIdentifier,
            "generation": connection.generation,
            "phase": phase,
            "enginePID": supervisor.ownedEngineProcessID.map { Int($0) } ?? NSNull(),
            "launchID": supervisor.launchID?.uuidString ?? NSNull(),
            "ipcVersion": connection.health?.ipcVersion ?? NSNull(),
            "player": [
                "ffmpeg": DownloadService.ffmpegBinaryPath() != nil,
                "libmpv": resources.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Binaries/libmpv.dylib").path) } ?? false,
            ],
            "checks": checks,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: status, options: [.sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        publishEndpoint(connection, environment: environment)
    }

    private static var checks: [String: Any] = [:]
    private static var webView: WKWebView?

    /// Plays the video named by `CS_SMOKE_PLAY` and runs a page's script, so
    /// the launch also proves that a signed app may do both: only there do
    /// its entitlements and the Hardened Runtime apply.
    private static func startChecks(_ environment: [String: String]) {
        guard checks.isEmpty, let path = environment["CS_SMOKE_PLAY"], path.hasPrefix("/") else { return }
        checks = ["played": 0.0, "script": false]
        let app = AppState.shared
        Task {
            let details = DetailsDto(provider: "Smoke", url: path, name: "Smoke", type: "Download")
            await app.player.play(details: details, episode: nil, resumeAt: nil, preferences: app.preferences,
                                  localMediaURL: URL(fileURLWithPath: path))
            // A few seconds of video at most: how far it got, not where it is.
            var furthest = 0.0
            for _ in 0..<600 where furthest < 1 {
                try? await Task.sleep(for: .milliseconds(100))
                furthest = max(furthest, app.player.elapsed)
            }
            checks["played"] = furthest
            checks["playError"] = app.player.errorDetail
            publish(app.connection)
        }
        Task {
            let page = WKWebView(frame: .zero)
            webView = page
            // Long enough that WebKit compiles it.
            let sum = try? await page.evaluateJavaScript("(() => { let s = 0; for (let i = 0; i < 3e7; i++) s = (s + i) % 1000003; return s })()")
            checks["script"] = (sum as? NSNumber).map { $0.intValue > 0 } ?? false
            webView = nil
            publish(app.connection)
        }
    }

    /// Live checks only (`scripts/catalog_compat_run.py --app`): an isolated
    /// launch may hand its usable engine's endpoint to the script driving it,
    /// in a 0600 file inside the private test root. Never in a normal launch.
    private static func publishEndpoint(_ connection: EngineConnection, environment: [String: String]) {
        guard connection.isUsable, let endpoint = connection.endpoint,
              let path = environment["CS_LIVE_ENDPOINT_FILE"], path.hasPrefix("/"),
              let root = AppEnvironment.root(environment: environment),
              URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/"),
              let data = try? JSONSerialization.data(withJSONObject: ["port": endpoint.port, "token": endpoint.token]) else { return }
        FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600])
    }
}
