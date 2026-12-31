import Foundation

/// Keeps the suggestions on Home and title pages up to date (ADR-0027).
///
/// Everything is worked out on this Mac from the profile's own library: the
/// store is read and the ranking runs off the main thread, only while a
/// screen that shows suggestions is open, and never more often than the work
/// itself takes many times over. Nothing is requested from a provider or any
/// other service.
@MainActor
@Observable
final class RecommendationService {
    static let shared = RecommendationService()

    typealias Embed = @Sendable ([String]) -> [Data]?

    private let library: LibraryStore
    private let defaults: UserDefaults
    private let embed: Embed
    private let homepage: @MainActor () async -> [SearchResultDto]
    private let now: () -> Date
    private let calendar: Calendar

    private struct Result {
        let plan: HomePlan
        let engine: RecommendationEngine
    }

    /// What the current answer was worked out from.
    struct Stamp: Equatable {
        let library: UInt64
        let facts: UInt64
        let profile: UInt64
        let installed: Set<String>?
        let homepage: Date?
        let usesHomepage: Bool
        let day: Int
    }

    /// The suggestions and the profile they belong to: another profile's are
    /// never shown, not even for the moment until its own are ready.
    private var current: (profile: UInt64, result: Result)?
    /// Counts what asks for a fresh answer besides the library: a reset, a
    /// new day, vectors made in the background.
    private(set) var revision: UInt64 = 0

    /// Turned down since the last answer; rows already on screen drop them.
    private(set) var hidden = Set<String>()

    /// Answers worked out so far: a title page that is open takes over one
    /// that another screen asked for.
    private(set) var computations = 0

    @ObservationIgnored private var stamp: Stamp?
    @ObservationIgnored private var computedRevision: UInt64 = 0
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var lastCost: Duration = .zero
    @ObservationIgnored private var shown = Set<String>()
    @ObservationIgnored private var showTask: Task<Void, Never>?
    @ObservationIgnored private var embedTask: Task<Void, Never>?
    @ObservationIgnored private var embeddingUnavailable = false

    init(library: LibraryStore = .shared, defaults: UserDefaults = AppEnvironment.defaults,
         embed: @escaping Embed = { PlotEmbedder.vectors(for: $0) },
         homepage: @escaping @MainActor () async -> [SearchResultDto] = { await DiscoverStore.shared.savedTitles() },
         now: @escaping () -> Date = Date.init, calendar: Calendar = .current) {
        self.library = library
        self.defaults = defaults
        self.embed = embed
        self.homepage = homepage
        self.now = now
        self.calendar = calendar
    }

    // MARK: What screens read

    /// What Home suggests; empty until the first answer is ready.
    var plan: HomePlan {
        guard let current, current.profile == library.profileGeneration else { return HomePlan() }
        return current.result.plan
    }

    /// False until this profile's first answer: Home then keeps quiet rather
    /// than saying there is nothing.
    var isReady: Bool { current?.profile == library.profileGeneration }

    /// Home will most likely open with a hero: its place is kept while the
    /// first answer of this launch is worked out, so the page doesn't jump.
    /// As last time; the first time ever, when there are titles to suggest.
    /// Not once the library could not be read.
    var expectsHero: Bool {
        guard !isReady, failedProfile != library.profileGeneration else { return false }
        return defaults.object(forKey: Self.heroKey) as? Bool ?? ((try? library.isEmptyLibrary()) == false)
    }
    /// The profile whose first answer failed.
    private var failedProfile: UInt64?
    private static let heroKey = "recommendationsHadHero"

    private var engine: RecommendationEngine? {
        guard let current, current.profile == library.profileGeneration else { return nil }
        return current.result.engine
    }

    /// Changes whenever a screen that shows suggestions should ask again.
    struct Trigger: Hashable {
        let library: UInt64
        let facts: UInt64
        let profile: UInt64
        let revision: UInt64
        let installed: Set<String>?
        let homepage: Date?
        let enabled: Bool
        /// What changes behind the lock is caught up with when it opens.
        let locked: Bool
        /// Home shows a provider's page, whose saved copy counts from the
        /// first answer on: a small library's hero comes from it.
        var usesHomepage = false
    }

    func trigger(appState: AppState) -> Trigger {
        Trigger(library: library.version, facts: library.factsVersion, profile: library.profileGeneration, revision: revision,
                installed: appState.installedProviderKeys,
                homepage: appState.preferences.showDiscoverOnHome ? DiscoverStore.shared.updatedAt : nil,
                enabled: appState.preferences.showSuggestions,
                locked: AppLock.shared.isLocked,
                usesHomepage: appState.preferences.showDiscoverOnHome)
    }

    // MARK: Working it out

    /// Changes close together are answered once: longer apart the longer the
    /// work takes, so a large library filling in never keeps the Mac busy.
    static let shortestPause: Duration = .milliseconds(400)
    static let longestPause: Duration = .seconds(12)

    static func pause(afterCost cost: Duration) -> Duration { min(longestPause, max(shortestPause, cost * 20)) }

    /// Brings the suggestions up to date for the screen that shows them.
    /// Cancelled with that screen, or when something newer changed.
    func refresh(_ trigger: Trigger) async {
        guard trigger.enabled, !AppLock.shared.isLocked else { return }
        if isReady {
            do { try await Task.sleep(for: Self.pause(afterCost: lastCost)) } catch { return }
        }
        // One at a time; the one before may already have the answer.
        while let running = work {
            await running.value
            if Task.isCancelled { return }
        }
        let wanted = Stamp(library: library.version, facts: library.factsVersion, profile: library.profileGeneration,
                           installed: installedProviders(trigger.installed), homepage: trigger.homepage,
                           usesHomepage: trigger.usesHomepage || trigger.homepage != nil,
                           day: RecommendationEngine.day(of: now(), calendar: calendar))
        guard wanted != stamp || computedRevision != revision else { return }
        // Ends its own turn: whoever waits for it must find the place free.
        let task = Task {
            await compute(wanted, revision: revision)
            work = nil
        }
        work = task
        await task.value
        makeVectors()
    }

    /// Brings the suggestions up to date for a title page: only when there
    /// are none yet, or the library or the installed extensions changed since.
    /// Opening a page records a visit and what the page says; if those
    /// counted, every page would work the whole library out again.
    func refreshIfLibraryChanged(_ trigger: Trigger) async {
        if isReady, let stamp, stamp.library == library.version, stamp.installed == installedProviders(trigger.installed) { return }
        await refresh(trigger)
    }

    /// The engine's answer once it has one; at launch the last answer, so
    /// titles whose extension is gone are not suggested meanwhile.
    private func installedProviders(_ known: Set<String>?) -> Set<String>? {
        let key = "recommendationsInstalledProviders"
        guard let known else { return defaults.stringArray(forKey: key).map(Set.init) }
        let sorted = known.sorted()
        if defaults.stringArray(forKey: key) != sorted { defaults.set(sorted, forKey: key) }
        return known
    }

    private func compute(_ wanted: Stamp, revision: UInt64) async {
        guard let owner = try? library.captureProfileOperation(), let stores = library.recommendationStores else {
            failedProfile = library.profileGeneration
            return
        }
        let candidates = wanted.usesHomepage ? await homepage() : []
        let date = now()
        let calendar = calendar
        let started = ContinuousClock.now
        let result = await Task.detached(priority: .userInitiated) { () -> Result? in
            guard let input = try? RecommendationReader.read(stores, installed: wanted.installed, homepage: candidates,
                                                             now: date, calendar: calendar) else { return nil }
            let engine = RecommendationEngine(model: TasteModel(titles: input.titles, now: date),
                                              habits: ViewingHabits(plays: input.plays, calendar: calendar),
                                              calendar: calendar, continuing: input.continuing)
            return Result(plan: engine.home(), engine: engine)
        }.value
        lastCost = ContinuousClock.now - started
        // A failed read keeps what is shown; the next change tries again.
        guard library.owns(owner) else { return }
        guard let result else {
            failedProfile = library.profileGeneration
            return
        }
        computations += 1
        stamp = wanted
        computedRevision = revision
        let settled = result.plan.settled(after: plan, heroLimit: RecommendationEngine.heroLimit, themeLimit: RecommendationEngine.themeLimit,
                                          minimumRow: RecommendationEngine.minimumRow, current: result.engine.current,
                                          still: result.engine.still, holds: result.engine.holds)
            // Turned down while this was worked out: it doesn't know yet.
            .without(hidden)
        current = (wanted.profile, Result(plan: settled, engine: result.engine))
        if revision == self.revision { hidden = [] }
        if defaults.object(forKey: Self.heroKey) as? Bool != !settled.hero.isEmpty { defaults.set(!settled.hero.isEmpty, forKey: Self.heroKey) }
    }

    /// The day turned while the app stayed open.
    func dayChanged() { revision &+= 1 }

    /// Titles for a title page's More Like This, the provider's and the
    /// user's own as one list.
    func related(to details: DetailsDto) async -> [RecommendationEngine.RelatedEntry] {
        let listed = details.recommendations ?? []
        let everything = listed.indices.map(RecommendationEngine.RelatedEntry.provider)
        guard let engine else { return everything }
        let id = (try? library.persistedItemID(for: details)) ?? details.id
        var seed = RecommendationTitle(id: id, name: details.name, mediaType: details.type)
        seed.year = details.year
        seed.runtimeMinutes = details.durationMinutes
        seed.genres = details.tags
        seed.people = details.actors.map(\.name)
        seed.plot = details.plot
        let keys = listed.map { TitleKey(name: $0.name, mediaType: $0.type, year: $0.year) }
        seed.similar = keys.map(\.storage)
        let known = seed
        return await Task.detached(priority: .userInitiated) { engine.related(to: known, provider: keys) }.value
    }

    // MARK: What the user does with them

    /// Counts a title as suggested today, once it was on screen.
    func noteShown(_ id: String) {
        guard shown.insert(id).inserted, showTask == nil else { return }
        let profile = library.profileGeneration
        showTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            self?.flushShown(profile: profile)
        }
    }

    func flushShown(profile: UInt64) {
        showTask?.cancel()
        showTask = nil
        let ids = shown
        shown = []
        guard profile == library.profileGeneration else { return }
        try? library.recordSuggested(itemIDs: ids, day: RecommendationEngine.day(of: now(), calendar: calendar))
    }

    /// "Not Interested": the title leaves the suggestions at once and stays
    /// away until it is allowed again. It is not removed from the library.
    func dismiss(_ title: RecommendationTitle) throws {
        try library.setSuggested(false, title: title)
        hidden.insert(title.id)
        guard let current else { return }
        self.current = (current.profile, Result(plan: current.result.plan.without([title.id]), engine: current.result.engine))
        revision &+= 1
    }

    /// Takes "Not Interested" back.
    func allow(_ title: RecommendationTitle) throws {
        try library.setSuggested(true, title: title)
        hidden.remove(title.id)
        revision &+= 1
    }

    /// Forgets opened pages, shown suggestions and what was turned down.
    func reset() throws {
        shown = []
        try library.resetRecommendationSignals()
        hidden = []
        // Home may arrange itself anew.
        current = nil
        stamp = nil
        revision &+= 1
    }

    // MARK: Plot vectors

    /// Plots per batch. macOS reads one on every core it can get: the plots
    /// of 480 titles in a row kept three cores busy for eight seconds, while
    /// the app was opening. Few at a time, with a pause between, go unnoticed.
    static let vectorBatch = 8
    static let vectorPause: Duration = .seconds(2)
    /// Batches in a row; the rest wait for the next time Home is used.
    static let vectorBatches = 60
    /// The app has opened and its first pictures are there by then.
    static let vectorDelay: Duration = .seconds(20)

    /// Reads new plots in the background, a few at a time. What they add is
    /// used from the next change on, not at once: nothing moves on its own.
    private func makeVectors() {
        guard embedTask == nil, !embeddingUnavailable, !ProcessInfo.processInfo.isLowPowerModeEnabled,
              let owner = try? library.captureProfileOperation() else { return }
        let embed = embed
        embedTask = Task { [weak self] in
            for batch in 0..<Self.vectorBatches {
                try? await Task.sleep(for: batch == 0 ? Self.vectorDelay : Self.vectorPause)
                guard let self, self.library.owns(owner), !AppLock.shared.isLocked, AppState.shared.player.session == nil,
                      let plots = try? self.library.plotsWithoutVector(limit: Self.vectorBatch), !plots.isEmpty else { break }
                let texts = plots.map(\.plot)
                guard let vectors = await Task.detached(priority: .background, operation: { embed(texts) }).value else {
                    self.embeddingUnavailable = true
                    break
                }
                guard self.library.owns(owner) else { break }
                let made = zip(plots, vectors).map { (itemID: $0.itemID, plot: $0.plot, vector: $1) }
                guard (try? self.library.savePlotVectors(made)) != nil else { break }
            }
            self?.embedTask = nil
        }
    }
}
