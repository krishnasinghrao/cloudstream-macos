import Foundation

/// Fills in what saved titles were filed without (release date and year,
/// runtime, IMDb and TMDB IDs) in the background, so sorting by release date
/// orders the whole library instead of only the titles opened by hand.
///
/// Each title has two steps, both recorded on its row so they are done once,
/// not once per launch:
/// 1. **Provider**: load its details page from its own provider, like opening
///    it would. Only while the engine is usable, nothing is playing and the
///    episode checker is idle, spaced out like `EpisodeUpdateChecker`.
/// 2. **TMDB** (when the build has a key): the release date and runtime, by
///    the IMDb/TMDB ID the provider gave or one certain name match. These are
///    light requests to another service, so they also run during playback.
///
/// A provider the engine reports unavailable (not installed, turned off, or
/// its name shared by two extensions) is skipped for the rest of the session
/// after one answer, and tried again when the installed extensions change.
/// Other failures wait 10 minutes, then an hour, 6 hours, a day, then 3 days
/// before the title is tried again (`TitleMetadata.retryDelay`).
///
/// Runs a batch, pauses briefly while work remains, and otherwise looks again
/// every few minutes; choosing the Release Date sort moves the titles it
/// shows to the front and wakes it. Every suspension is fenced by the
/// captured profile, lock generation and (for provider steps) engine
/// generation.
@MainActor
final class LibraryMetadataHydrator {
    static let shared = LibraryMetadataHydrator()

    static let batchSize = 20
    /// Between provider requests.
    static let spacing: Duration = .seconds(3)
    /// Between TMDB requests (its limit is about 50 a second).
    static let tmdbSpacing: Duration = .milliseconds(400)
    static let launchDelay: Duration = .seconds(45)
    /// Pause between batches while titles remain.
    static let batchPause: Duration = .seconds(5)
    /// How often to look again when nothing could be done.
    static let idleInterval: Duration = .seconds(10 * 60)
    /// Back-off after TMDB says too many requests.
    static let tmdbRateLimitPause: TimeInterval = 60
    /// TMDB didn't answer at all (no connection, or a network that blocks
    /// it): every title would wait out the same timeout, so TMDB rests and
    /// no title is counted as failed.
    static let tmdbUnreachablePause: TimeInterval = 15 * 60
    /// How often facts learned during a run are shown, at most.
    static let publishInterval: Duration = .seconds(10)

    private let library: LibraryStore
    private let backoff: ProviderBackoff
    private let tmdb: TMDbMetadataClient
    private let loadDetails: @MainActor (String, String) async throws -> DetailsDto
    private let authorization: @MainActor () -> UInt64?
    private let spacingDuration: Duration
    private let tmdbSpacingDuration: Duration
    private let now: () -> Date
    private var loop: Task<Void, Never>?
    private var run: Task<Int, Never>?
    private var sleeper: Task<Void, Never>?
    /// Provider keys the engine answered "unavailable" for this session.
    private(set) var unavailableProviders: Set<String> = []
    private var installedProviderKeys: Set<String>?
    private(set) var tmdbDisabled = false
    private var tmdbPausedUntil: Date?
    private var priority: [String] = []
    /// What Home's hero shows: filled first, so that its picks have their
    /// backdrop, plot and logo soon.
    var suggested: [String] = []
    var isRunning: Bool { run != nil }

    init(library: LibraryStore = .shared,
         backoff: ProviderBackoff = .shared,
         tmdb: TMDbMetadataClient = .live,
         spacing: Duration = LibraryMetadataHydrator.spacing,
         tmdbSpacing: Duration = LibraryMetadataHydrator.tmdbSpacing,
         now: @escaping () -> Date = Date.init,
         authorization: @escaping @MainActor () -> UInt64? = {
             AppLock.shared.isLocked ? nil : AppLock.shared.generation
         },
         loadDetails: @escaping @MainActor (String, String) async throws -> DetailsDto = {
             try await DaemonClient.shared.details(provider: $0, url: $1, background: true)
         }) {
        self.library = library
        self.backoff = backoff
        self.tmdb = tmdb
        self.spacingDuration = spacing
        self.tmdbSpacingDuration = tmdbSpacing
        self.now = now
        self.authorization = authorization
        self.loadDetails = loadDetails
    }

    func start(appState: AppState) {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            await self?.pause(Self.launchDelay)
            while !Task.isCancelled {
                guard let self else { return }
                let worked = await self.runOnce(appState: appState)
                // Between busy batches the library hardly changes; between idle
                // ones its counts by provider may have.
                if worked == 0, appState.isEngineBootstrapped { await WorkerWarmthReport.sendIfChanged() }
                await self.pause(worked > 0 ? Self.batchPause : Self.idleInterval)
            }
        }
    }

    /// The library shows these titles in Release Date order: fill them first.
    func prioritize(_ itemIDs: [String]) {
        var seen = Set<String>()
        let ids = Array(itemIDs.lazy.filter { seen.insert($0).inserted }.prefix(500))
        guard ids != priority else { return }
        priority = ids
        nudge()
    }

    /// Ends the current wait so the next batch starts now.
    func nudge() { sleeper?.cancel() }

    func cancelCurrentRun() { run?.cancel() }

    func stop() {
        loop?.cancel()
        loop = nil
        sleeper?.cancel()
        cancelCurrentRun()
    }

    /// A profile switch starts over: the other profile's rows are different.
    func resetAttempts() {
        unavailableProviders.removeAll()
        priority.removeAll()
        suggested.removeAll()
    }

    private func pause(_ duration: Duration) async {
        let wait = Task { _ = try? await Task.sleep(for: duration) }
        sleeper = wait
        await withTaskCancellationHandler { await wait.value } onCancel: { wait.cancel() }
        if sleeper == wait { sleeper = nil }
    }

    /// One batch. Returns how many titles it worked on.
    @discardableResult
    func runOnce(appState: AppState) async -> Int {
        let keys = appState.installedProviderKeys
        if keys != nil, keys != installedProviderKeys {
            // An extension was installed, removed, turned on or off.
            installedProviderKeys = keys
            unavailableProviders.removeAll()
        }
        // Provider steps never compete with the user's own provider requests
        // or the episode checker for the same providers.
        return await runOnce(
            online: { ConnectivityMonitor.shared.isOnline },
            canUseProviders: {
                appState.isEngineBootstrapped && appState.player.session == nil && !EpisodeUpdateChecker.shared.isRunning
            },
            engineGeneration: { appState.connection.generation }
        )
    }

    @discardableResult
    func runOnce(online: @escaping @MainActor () -> Bool = { true },
                 canUseProviders: @escaping @MainActor () -> Bool,
                 engineGeneration: @escaping @MainActor () -> UInt64) async -> Int {
        guard run == nil, online(), let lockGeneration = authorization() else { return 0 }
        let useTMDb = tmdb.isEnabled && !tmdbDisabled && !(tmdbPausedUntil.map { $0 > now() } ?? false)
        let owner: LibraryStore.ProfileOperationContext
        let due: [LibraryStore.MetadataCandidate]
        do {
            owner = try library.captureProfileOperation()
            due = try library.titlesNeedingMetadata(includeTMDb: useTMDb, priority: suggested + priority, now: now())
        } catch { return 0 }
        guard !due.isEmpty else { return 0 }
        let engine = engineGeneration()
        let current = {
            !Task.isCancelled && self.library.owns(owner) && self.authorization() == lockGeneration && online()
        }
        let providersUsable = { canUseProviders() && engineGeneration() == engine }
        let task = Task { () -> Int in
            var worked = 0, providerFacts = 0, tmdbMatched = 0, failed = 0
            var tmdbOn = useTMDb
            var requested = false
            // Facts are saved quietly and shown together: one library change
            // per title made every screen read and sort the library again
            // every few seconds while a large library filled in.
            var unpublished = false
            var lastPublished = ContinuousClock.now
            @MainActor func publish() {
                if unpublished { self.library.publishBackgroundChanges() }
                self.library.publishBackgroundFacts()
                unpublished = false
                lastPublished = ContinuousClock.now
            }
            @MainActor func learned(_ changed: Bool) {
                unpublished = unpublished || changed
                if ContinuousClock.now - lastPublished >= Self.publishInterval { publish() }
            }
            /// Spaces requests out; false when the run should end.
            func spaced(_ duration: Duration) async -> Bool {
                defer { requested = true }
                guard requested, duration > .zero else { return current() }
                do { try await Task.sleep(for: duration) } catch { return false }
                return current()
            }
            for item in due {
                guard current(), worked < Self.batchSize else { break }
                let providerGone = self.unavailableProviders.contains(item.provider) || self.backoff.isPaused(item.provider)
                let doProvider = item.needsProvider && !providerGone && providersUsable()
                // TMDB matches better with the provider's year and IDs, so it
                // waits for the provider step unless that step cannot happen
                // or keeps failing.
                let doTMDb = item.needsTMDb && tmdbOn
                    && (!item.needsProvider || doProvider || providerGone || item.failures >= 2)
                guard doProvider || doTMDb else { continue }
                worked += 1

                var providerFailed = false
                if doProvider {
                    guard await spaced(self.spacingDuration), providersUsable() else { break }
                    do {
                        let details = try await self.loadDetails(item.provider, item.url)
                        guard current() else { break }
                        self.backoff.recordSuccess(item.provider)
                        // Only the captured row is written; a provider payload
                        // cannot redirect the update to another title.
                        let changed = (try? self.library.absorbMetadata(details: details, itemID: item.id, notify: false)) == true
                        if changed { providerFacts += 1 }
                        learned(changed)
                    } catch {
                        guard current() else { break }
                        if Self.isProviderUnavailable(error) {
                            self.unavailableProviders.insert(item.provider)
                        } else {
                            providerFailed = true
                            failed += 1
                            self.backoff.recordFailure(item.provider, error: error)
                            try? self.library.recordMetadataFailure(itemID: item.id)
                        }
                    }
                }

                // After a failed provider step the title already waits for
                // its retry; TMDB goes ahead only once that keeps happening.
                guard doTMDb, tmdbOn, !providerFailed || item.failures >= 2 else { continue }
                guard let query = try? self.library.tmdbQuery(itemID: item.id) else {
                    // A kind of media TMDB does not list: nothing to ask.
                    try? self.library.absorbTMDb(nil, itemID: item.id, notify: false)
                    continue
                }
                guard await spaced(self.tmdbSpacingDuration) else { break }
                do {
                    let facts = try await self.tmdb.lookup(query)
                    guard current() else { break }
                    let changed = try? self.library.absorbTMDb(facts, itemID: item.id, notify: false)
                    if changed != nil, facts != nil { tmdbMatched += 1 }
                    learned(changed == true)
                } catch TMDbLookupError.unauthorized {
                    self.tmdbDisabled = true
                    tmdbOn = false
                    DaemonLog.client("library.tmdb_key_refused")
                } catch TMDbLookupError.rateLimited {
                    self.tmdbPausedUntil = self.now().addingTimeInterval(Self.tmdbRateLimitPause)
                    tmdbOn = false
                } catch TMDbLookupError.unreachable {
                    self.tmdbPausedUntil = self.now().addingTimeInterval(Self.tmdbUnreachablePause)
                    tmdbOn = false
                } catch {
                    guard current() else { break }
                    failed += 1
                    try? self.library.recordMetadataFailure(itemID: item.id)
                }
            }
            publish()
            if worked > 0 {
                DaemonLog.client("library.metadata_run", fields: [
                    "titles": String(worked), "provider_facts": String(providerFacts),
                    "tmdb_matched": String(tmdbMatched), "failed": String(failed),
                    "providers_unavailable": String(self.unavailableProviders.count),
                ])
            }
            return worked
        }
        run = task
        let worked = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        run = nil
        return worked
    }

    /// The engine's 422: the title's provider is not installed, turned off,
    /// or its name is shared by two extensions. No retry can fix that.
    nonisolated static func isProviderUnavailable(_ error: Error) -> Bool {
        if case .http(statusCode: 422, _)? = error as? DaemonClient.DaemonError { return true }
        return false
    }
}

/// Tells the engine how many library titles come from each provider, so the
/// extensions the library relies on are among those it keeps running. Sent
/// when the engine starts and again only when the counts change.
@MainActor
enum WorkerWarmthReport {
    private static var lastSent: [String: Int]?

    /// The engine forgets the counts when it restarts.
    static func engineStarted() {
        lastSent = nil
    }

    /// Sends the counts when they differ from what the engine last took. An
    /// emptied library is sent too, once, so the engine stops ranking by the
    /// titles that are gone; a send that fails is tried again next time.
    /// - Parameter send: tests' stand-in for the engine; nil posts to it.
    static func sendIfChanged(library: LibraryStore = .shared,
                              send: (([String: Int]) async -> Bool)? = nil) async {
        guard let counts = try? library.libraryTitlesByProvider(), counts != (lastSent ?? [:]) else { return }
        let taken: Bool
        if let send { taken = await send(counts) } else { taken = await DaemonClient.shared.reportLibraryTitles(counts) }
        if taken { lastSent = counts }
    }
}
