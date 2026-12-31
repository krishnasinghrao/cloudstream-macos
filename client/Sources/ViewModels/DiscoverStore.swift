import Foundation

/// Provider homepages on Home (Android's
/// main Home screen, which macOS lacked). Rows are loaded per provider and
/// paginated; a failed load keeps whatever was already shown.
///
/// Page 1 of each provider is saved: Home shows the saved copy at
/// once, also before the engine is ready, and replaces it when the provider
/// answers. A section that does not load keeps the copy already shown.
@MainActor
@Observable
final class DiscoverStore {
    static let shared = DiscoverStore(homeStream: { DaemonClient.shared.homeStream(provider: $0) })

    enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    private(set) var providers: [ProviderInfoDto] = []
    private(set) var rows: [HomePageListDto] = []
    private(set) var state: LoadState = .idle
    private(set) var hasNextPage = false
    private(set) var isLoadingMore = false
    private(set) var loadedProvider: String?
    /// When the shown page came from the provider: now for a fresh load, the
    /// save time for a saved copy. Nil when nothing is shown.
    private(set) var updatedAt: Date?
    /// Shown sections kept from an earlier copy because they did not load this time.
    private(set) var staleSections: Set<String> = []
    /// Sections that did not load and have no earlier copy to show.
    private(set) var failedSections: [String] = []

    typealias HomeLoader = @Sendable (_ provider: String, _ page: Int) async throws -> HomePageDto
    /// Page 1 section by section; nil loads it whole through `HomeLoader`.
    typealias HomeStream = @Sendable (_ provider: String) -> AsyncThrowingStream<HomeStreamEventDto, Error>
    typealias ProviderLoader = @Sendable () async throws -> [ProviderInfoDto]

    @ObservationIgnored private var page = 1
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var moreTask: Task<Void, Never>?
    /// Advanced by every clear, provider change and refresh; a response is
    /// applied only by the load that still owns the current generation.
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var loadedAt: Date?
    /// Engine/provider configuration the shown rows were loaded under.
    @ObservationIgnored private var loadedConfiguration: [UInt64] = []
    /// What the running load asks for, while `state` is `.loading`.
    @ObservationIgnored private var loading: (provider: String, configuration: [UInt64])?
    @ObservationIgnored private let loadHome: HomeLoader
    @ObservationIgnored private let homeStream: HomeStream?
    @ObservationIgnored private let loadProviders: ProviderLoader
    @ObservationIgnored private let savedPages: HomePageStore
    /// Saved pages by provider key; nil until the file has been read.
    @ObservationIgnored private var saved: [String: HomePageStore.Page]?
    @ObservationIgnored private var savedRead: Task<[String: HomePageStore.Page], Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// Advanced by Clear Cache, so a save already under way cannot bring a page back.
    @ObservationIgnored private var savedGeneration: UInt64 = 0
    /// The provider Home asked for last.
    @ObservationIgnored private var requestedProvider: String?

    init(loadHome: @escaping HomeLoader = { try await DaemonClient.shared.home(provider: $0, page: $1) },
         homeStream: HomeStream? = nil,
         savedPages: HomePageStore = HomePageStore(file: HomePageStore.defaultFile()),
         loadProviders: @escaping ProviderLoader = { try await DaemonClient.shared.providerInfo() }) {
        self.loadHome = loadHome
        self.homeStream = homeStream
        self.savedPages = savedPages
        self.loadProviders = loadProviders
    }

    /// Homepages are cached in memory this long before a revisit reloads.
    static let freshness: TimeInterval = 10 * 60

    /// Providers that actually have a homepage.
    var homepageProviders: [ProviderInfoDto] { providers.filter(\.hasMainPage) }

    /// The engine has answered with its providers; false until then.
    private var hasProviderList = false
    /// The engine was asked for its providers, with or without an answer.
    /// Until then Home can't say that there are no homepages.
    private(set) var askedForProviders = false

    /// Provider list from the daemon; a first run picks the first homepage.
    func refreshProviders(preferences: UserPreferences) async {
        do {
            providers = try await loadProviders()
        } catch {
            // Keep the previous list; the rows section reports load errors.
            if !Task.isCancelled { askedForProviders = true }
            return
        }
        hasProviderList = true
        askedForProviders = true
        let homepages = homepageProviders, chosen = preferences.discoverProvider
        guard !homepages.contains(where: { $0.id == chosen }) else { return }
        // Selections are stable provider IDs; migrate a saved name when it is
        // unambiguous. A choice that is only missing now (Safe Mode, an
        // extension that is off) is kept: `effectiveProvider` stands in.
        let byName = homepages.filter { $0.name == chosen }
        if let match = chosen.isEmpty ? homepages.first : byName.count == 1 ? byName.first : nil {
            preferences.discoverProvider = match.id
        }
    }

    /// The provider Home shows: the user's choice, or the first homepage
    /// while the choice is not among the loaded ones. Empty when none has one.
    func effectiveProvider(_ preferences: UserPreferences) -> String {
        let homepages = homepageProviders, chosen = preferences.discoverProvider
        guard hasProviderList, !homepages.contains(where: { $0.id == chosen }) else { return chosen }
        return homepages.first?.id ?? ""
    }

    /// The line above the sections: the page's age, or why it is not up to
    /// date. nil when there is nothing to say.
    static func statusText(state: LoadState, updatedAt: Date?, hasRows: Bool) -> (text: String, retry: Bool)? {
        guard let updatedAt else {
            // A first load that broke off: the sections shown are not the whole page.
            if case .failed = state, hasRows { return ("Some sections didn't load.", true) }
            return nil
        }
        let age = updatedAt.formatted(.relative(presentation: .named))
        switch state {
        case .failed: return ("Couldn't refresh. Showing the page from \(age).", true)
        case .loading: return ("Refreshing… Updated \(age).", false)
        case .idle, .loaded: return ("Updated \(age).", false)
        }
    }

    /// Human-readable name for a stored provider selection.
    func displayName(for providerKey: String) -> String {
        providers.first { $0.id == providerKey }?.name ?? saved?[providerKey]?.providerName ?? providerKey
    }

    /// Shows the saved copy of `provider`'s page 1 while nothing is shown for
    /// it, without waiting for the engine.
    func showSaved(provider: String) async {
        guard !provider.isEmpty else { return }
        let pages = await savedPagesLoaded()
        guard requestedProvider == nil || requestedProvider == provider, rows.isEmpty,
              let page = pages[provider] else { return }
        present(page, provider: provider)
    }

    private func present(_ page: HomePageStore.Page, provider: String) {
        rows = page.lists
        updatedAt = page.savedAt
        staleSections = []
        failedSections = []
        loadedProvider = provider
    }

    private func savedPagesLoaded() async -> [String: HomePageStore.Page] {
        if let saved { return saved }
        let read: Task<[String: HomePageStore.Page], Never>
        if let savedRead {
            read = savedRead
        } else {
            let store = savedPages
            read = Task.detached(priority: .userInitiated) { store.read() }
            savedRead = read
        }
        let pages = await read.value
        if saved == nil { saved = pages }
        return saved ?? pages
    }

    /// Titles on the saved homepages, each once: suggestions for a library
    /// still too small to suggest from (ADR-0027).
    func savedTitles() async -> [SearchResultDto] {
        let pages = await savedPagesLoaded()
        var seen = Set<String>()
        let first = loadedProvider ?? ""
        return pages.sorted { ($0.key == first ? 0 : 1, $0.key) < ($1.key == first ? 0 : 1, $1.key) }
            .flatMap { $0.value.lists.flatMap(\.items) }.filter { seen.insert($0.id).inserted }
    }

    /// Saves a freshly loaded page 1; the file keeps the newest providers.
    private func save(_ lists: [HomePageListDto], provider: String, name: String) {
        let page = HomePageStore.Page(providerName: name, savedAt: Date(), lists: lists)
        let previous = saveTask
        let store = savedPages
        let generation = savedGeneration
        saveTask = Task { [weak self] in
            await previous?.value
            guard let self, generation == self.savedGeneration else { return }
            var pages = await self.savedPagesLoaded()
            guard generation == self.savedGeneration else { return }
            pages[provider] = page
            pages = HomePageStore.bounded(pages)
            self.saved = pages
            let snapshot = pages
            await Task.detached(priority: .utility) { store.write(snapshot) }.value
        }
    }

    /// Waits for saves already under way (tests).
    func flushSaved() async { await saveTask?.value }

    /// Clear Cache: forgets every saved page. What is shown stays.
    func clearSaved() {
        savedGeneration &+= 1
        saved = [:]
        let previous = saveTask
        let store = savedPages
        saveTask = Task.detached(priority: .utility) {
            await previous?.value
            store.remove()
        }
    }

    /// Bytes the saved pages occupy on disk.
    func savedBytes() async -> Int64 {
        await saveTask?.value
        let store = savedPages
        return await Task.detached(priority: .utility) { store.sizeBytes() }.value
    }

    /// Loads page 1 of `provider`'s homepage unless a fresh copy is shown. A
    /// copy loaded under another engine/provider `configuration` is not fresh.
    /// Coming back to Home, or a second window on it, leaves a load of the
    /// same page running.
    func load(provider: String, force: Bool = false, configuration: [UInt64] = []) {
        requestedProvider = provider
        guard !provider.isEmpty else {
            invalidateLoads()
            rows = []
            state = .idle
            loadedProvider = nil
            loadedAt = nil
            updatedAt = nil
            staleSections = []
            failedSections = []
            return
        }
        if !force, provider == loadedProvider, state == .loaded, configuration == loadedConfiguration,
           let loadedAt, Date().timeIntervalSince(loadedAt) < Self.freshness {
            return
        }
        if !force, state == .loading, let loading, loading.provider == provider, loading.configuration == configuration { return }
        let generation = invalidateLoads()
        if provider != loadedProvider {
            rows = []
            loadedProvider = nil
            updatedAt = nil
            staleSections = []
            failedSections = []
            // The saved copy shows while the provider is asked.
            if let page = saved?[provider] { present(page, provider: provider) }
        }
        state = .loading
        loading = (provider, configuration)
        let loadHome = loadHome
        let homeStream = homeStream
        // With nothing on screen (a first load, no saved copy), sections show
        // as they arrive instead of all at once after the slowest. A copy
        // already shown stays until the whole page is in, so it never shrinks.
        let showsSectionsAsTheyLoad = rows.isEmpty
        loadTask = Task { [weak self] in
            do {
                let home: HomePageDto
                if let homeStream {
                    home = try await Self.collect(homeStream(provider)) { lists in
                        guard showsSectionsAsTheyLoad, let self, self.generation == generation, !Task.isCancelled else { return }
                        self.rows = Self.merge([], with: lists)
                    }
                } else {
                    home = try await loadHome(provider, 1)
                }
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                let fresh = Self.merge([], with: home.lists)
                // Rows kept from an earlier load or the saved copy belong to this same provider.
                self.loadedProvider = provider
                guard !fresh.isEmpty else {
                    // An empty answer keeps what is shown.
                    self.state = .failed("\(self.displayName(for: provider)) returned an empty homepage.")
                    return
                }
                let failed = Self.unique(home.failedSections ?? [])
                let kept = Self.keeping(failed, from: self.rows, in: fresh)
                self.rows = kept.rows
                self.staleSections = kept.stale
                self.failedSections = failed.filter { name in !kept.rows.contains { $0.name == name } }
                self.page = 1
                self.hasNextPage = home.hasNext
                self.loadedAt = Date()
                self.updatedAt = self.loadedAt
                self.loadedConfiguration = configuration
                self.state = .loaded
                self.save(fresh, provider: provider, name: home.provider)
            } catch {
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                // Rows kept from an earlier load belong to this same provider.
                self.loadedProvider = provider
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    /// Reads a homepage stream to its end: `onSections` gets every section so
    /// far, in the provider's order, as each arrives; returns the whole page.
    static func collect(_ stream: AsyncThrowingStream<HomeStreamEventDto, Error>,
                        onSections: ([HomePageListDto]) -> Void) async throws -> HomePageDto {
        var byIndex: [Int: [HomePageListDto]] = [:]
        for try await event in stream {
            switch event.type {
            case "shelf":
                guard let index = event.index, let lists = event.lists else { continue }
                byIndex[index] = lists
                onSections(byIndex.keys.sorted().flatMap { byIndex[$0] ?? [] })
            case "done":
                if let home = event.home { return home }
            case "error":
                if let failure = event.failure { throw DaemonClient.DaemonError.operationFailure(failure) }
                throw DaemonClient.DaemonError.extensionFailure(code: "home", message: event.error ?? "The homepage didn't load.")
            default:
                continue
            }
        }
        throw DaemonClient.DaemonError.streamEnded
    }

    /// Next page, appended into the existing rows (same-named shelves grow).
    func loadMore() {
        guard hasNextPage, !isLoadingMore, state == .loaded, let provider = loadedProvider else { return }
        isLoadingMore = true
        let generation = generation
        let next = page + 1
        let loadHome = loadHome
        moreTask = Task { [weak self] in
            let home: HomePageDto?
            var failure: String?
            do { home = try await loadHome(provider, next) } catch { home = nil; failure = error.localizedDescription }
            // A superseded load already reset the busy flag for its successor.
            guard let self, self.generation == generation else { return }
            self.isLoadingMore = false
            self.moreTask = nil
            if let failure, !Task.isCancelled { AppState.shared.presentError("Couldn't load more: \(failure)") }
            guard let home, !Task.isCancelled, self.loadedProvider == provider, self.page + 1 == next else { return }
            self.rows = Self.merge(self.rows, with: home.lists)
            self.page = next
            self.hasNextPage = home.hasNext
        }
    }

    /// Cancels both owned loads and resets pagination for a new generation.
    @discardableResult
    private func invalidateLoads() -> UInt64 {
        generation &+= 1
        loadTask?.cancel()
        loadTask = nil
        moreTask?.cancel()
        moreTask = nil
        isLoadingMore = false
        hasNextPage = false
        page = 1
        return generation
    }

    /// A random title from the loaded rows ("Surprise Me").
    func randomItem() -> SearchResultDto? {
        rows.flatMap(\.items).randomElement()
    }

    /// The fresh sections in the provider's order. A section that did not load
    /// this time keeps the copy already shown, at its earlier place.
    static func keeping(_ failed: [String], from shown: [HomePageListDto], in fresh: [HomePageListDto])
        -> (rows: [HomePageListDto], stale: Set<String>) {
        var rows = fresh
        var stale = Set<String>()
        let failedNames = Set(failed)
        for (index, section) in shown.enumerated()
        where failedNames.contains(section.name) && !rows.contains(where: { $0.name == section.name }) {
            rows.insert(section, at: min(index, rows.count))
            stale.insert(section.name)
        }
        return (rows, stale)
    }

    private static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    /// Merges paged shelves: items join the shelf with the same name,
    /// duplicates (same provider+url) are dropped, order is preserved.
    static func merge(_ existing: [HomePageListDto], with incoming: [HomePageListDto]) -> [HomePageListDto] {
        var result = existing
        for list in incoming {
            if let index = result.firstIndex(where: { $0.name == list.name }) {
                var seen = Set(result[index].items.map(\.id))
                let fresh = list.items.filter { seen.insert($0.id).inserted }
                result[index] = HomePageListDto(name: list.name, isHorizontal: result[index].isHorizontal, items: result[index].items + fresh)
            } else {
                var seen = Set<String>()
                let unique = list.items.filter { seen.insert($0.id).inserted }
                guard !unique.isEmpty else { continue }
                result.append(HomePageListDto(name: list.name, isHorizontal: list.isHorizontal, items: unique))
            }
        }
        return result
    }
}

/// Page 1 of each provider's Home on disk: the newest 20
/// providers, read once at launch. Regenerable: Clear Cache removes it.
/// Isolated runs (tests, UI tests) keep pages in memory only.
final class HomePageStore: Sendable {
    struct Page: Codable, Sendable {
        let providerName: String
        let savedAt: Date
        let lists: [HomePageListDto]
    }

    private struct File: Codable {
        var version = 1
        var pages: [String: Page]
    }

    static let maximumProviders = 20
    static let maximumBytes = 16 * 1_048_576
    private let file: URL?

    init(file: URL?) { self.file = file }

    static func defaultFile() -> URL? {
        guard !AppEnvironment.isIsolated() else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CloudStream", isDirectory: true)
            .appendingPathComponent("HomePages.json")
    }

    func read() -> [String: Page] {
        guard let file, let size = Self.fileSize(file), size <= Self.maximumBytes,
              let data = try? Data(contentsOf: file),
              let stored = try? JSONDecoder().decode(File.self, from: data), stored.version == 1 else { return [:] }
        return Self.bounded(stored.pages)
    }

    /// Atomic; the oldest providers are left out until the file fits its budget.
    func write(_ pages: [String: Page]) {
        guard let file else { return }
        var kept = Self.bounded(pages).mapValues { Page(providerName: $0.providerName, savedAt: $0.savedAt, lists: Self.storable($0.lists)) }
        while true {
            guard let data = try? JSONEncoder().encode(File(pages: kept)) else { return }
            if data.count <= Self.maximumBytes {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
                return
            }
            guard let oldest = kept.min(by: { $0.value.savedAt < $1.value.savedAt })?.key else { return }
            kept.removeValue(forKey: oldest)
        }
    }

    func remove() {
        guard let file else { return }
        try? FileManager.default.removeItem(at: file)
    }

    func sizeBytes() -> Int64 {
        guard let file, let size = Self.fileSize(file) else { return 0 }
        return Int64(size)
    }

    /// Read from the file system each time: `file` is kept for the store's
    /// life, and a URL caches the resource values it has read.
    private static func fileSize(_ file: URL) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.intValue
    }

    /// The newest `maximumProviders` pages.
    static func bounded(_ pages: [String: Page]) -> [String: Page] {
        guard pages.count > maximumProviders else { return pages }
        let newest = pages.sorted { $0.value.savedAt == $1.value.savedAt ? $0.key < $1.key : $0.value.savedAt > $1.value.savedAt }
        return Dictionary(uniqueKeysWithValues: newest.prefix(maximumProviders).map { ($0.key, $0.value) })
    }

    /// What is written to disk: poster request headers can carry cookies or
    /// tokens, so only `Referer` is kept.
    static func storable(_ lists: [HomePageListDto]) -> [HomePageListDto] {
        lists.map { list in
            HomePageListDto(name: list.name, isHorizontal: list.isHorizontal, items: list.items.map { item in
                var item = item
                let referer = item.posterHeaders?.filter { $0.key.caseInsensitiveCompare("Referer") == .orderedSame }
                item.posterHeaders = (referer?.isEmpty ?? true) ? nil : referer
                return item
            })
        }
    }
}
