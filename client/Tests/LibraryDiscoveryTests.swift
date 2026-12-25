import XCTest
@testable import CloudStream

/// Offline-Features-Plan Phase 6: discover, new-episode tracking, library
/// filters and history.
@MainActor
final class LibraryDiscoveryTests: XCTestCase {
    private func result(_ name: String, provider: String = "P", type: String = "Movie") -> SearchResultDto {
        SearchResultDto(name: name, url: "u/\(name)", provider: provider, type: type, posterUrl: nil, quality: nil, score: nil, language: nil, episodes: nil, year: nil, isMovie: type == "Movie")
    }

    private func episode(_ n: Int, season: Int = 1, audio: String? = nil) -> EpisodeDto {
        EpisodeDto(data: "d-\(season)-\(n)-\(audio ?? "")", name: nil, season: season, episode: n, posterUrl: nil, description: nil, score: nil, date: nil, runTimeMinutes: nil, audio: audio)
    }

    private func series(_ episodes: [EpisodeDto], url: String = "u/s") -> DetailsDto {
        DetailsDto(provider: "P", url: url, name: "S", type: "TvSeries", posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil, plot: nil,
                   year: nil, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false,
                   episodes: episodes, movieData: nil)
    }

    // MARK: Discover

    /// PERF-07: the Home provider's worker is started at launch only when Home
    /// shows Discover, a provider is chosen and the app is unlocked.
    func testTheHomeWorkerIsWarmedOnlyWhenHomeShowsDiscover() throws {
        let suiteName = "warm-" + UUID().uuidString
        let suite = try XCTUnwrap(AppEnvironment.scratchDefaults(suiteName))
        addTeardownBlock { suite.removePersistentDomain(forName: suiteName) }
        let preferences = UserPreferences(defaults: suite)
        preferences.discoverProvider = "P"
        preferences.showDiscoverOnHome = true
        XCTAssertEqual(AppState.homeWorkerToWarm(preferences: preferences, locked: false), "P")
        XCTAssertNil(AppState.homeWorkerToWarm(preferences: preferences, locked: true), "never while locked")
        preferences.showDiscoverOnHome = false
        XCTAssertNil(AppState.homeWorkerToWarm(preferences: preferences, locked: false), "Discover hidden: nothing asks for it")
        preferences.showDiscoverOnHome = true
        preferences.discoverProvider = ""
        XCTAssertNil(AppState.homeWorkerToWarm(preferences: preferences, locked: false))
    }

    func testMergeAppendsPagesIntoSameShelfWithoutDuplicates() {
        let page1 = [HomePageListDto(name: "Trending", isHorizontal: false, items: [result("A"), result("B")])]
        let page2 = [
            HomePageListDto(name: "Trending", isHorizontal: true, items: [result("B"), result("C")]),
            HomePageListDto(name: "New", isHorizontal: false, items: [result("D"), result("D")]),
            HomePageListDto(name: "Empty", isHorizontal: false, items: []),
        ]
        let merged = DiscoverStore.merge(DiscoverStore.merge([], with: page1), with: page2)
        XCTAssertEqual(merged.map(\.name), ["Trending", "New"])
        XCTAssertEqual(merged[0].items.map(\.name), ["A", "B", "C"])
        XCTAssertFalse(merged[0].isHorizontal, "the shelf keeps its first layout")
        XCTAssertEqual(merged[1].items.map(\.name), ["D"])
    }

    func testMergeDeduplicatesWithinIncomingPageForExistingShelf() {
        let page1 = [HomePageListDto(name: "Trending", isHorizontal: false, items: [result("A")])]
        let page2 = [HomePageListDto(name: "Trending", isHorizontal: false, items: [result("B"), result("B"), result("A"), result("C")])]
        let merged = DiscoverStore.merge(page1, with: page2)
        XCTAssertEqual(merged[0].items.map(\.name), ["A", "B", "C"])
    }

    private func home(_ provider: String, page: Int, _ names: [String], hasNext: Bool = true) -> HomePageDto {
        HomePageDto(provider: provider, page: page, hasNext: hasNext,
                    lists: [HomePageListDto(name: "Shelf", isHorizontal: false, items: names.map { result($0, provider: provider) })])
    }

    private func settle(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(condition(), "Discover fixture did not reach the expected state")
    }

    func testAFirstHomeShowsEachSectionAsItArrivesInTheProvidersOrder() async throws {
        var continuation: AsyncThrowingStream<HomeStreamEventDto, Error>.Continuation?
        let stream = AsyncThrowingStream<HomeStreamEventDto, Error> { continuation = $0 }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("home-stream-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = DiscoverStore(loadHome: { _, _ in XCTFail("page 1 streams"); throw URLError(.badURL) },
                                  homeStream: { _ in stream }, savedPages: HomePageStore(file: file))
        store.load(provider: "P")
        await settle { continuation != nil }
        let slow = HomePageListDto(name: "Slow", isHorizontal: false, items: [result("S", provider: "P")])
        let fast = HomePageListDto(name: "Fast", isHorizontal: false, items: [result("F", provider: "P")])
        continuation?.yield(HomeStreamEventDto(type: "shelf", index: 1, lists: [fast]))
        await settle { store.rows.map(\.name) == ["Fast"] }
        XCTAssertEqual(store.state, .loading, "shown while the rest still loads")
        continuation?.yield(HomeStreamEventDto(type: "shelf", index: 0, lists: [slow]))
        await settle { store.rows.map(\.name) == ["Slow", "Fast"] }
        continuation?.yield(HomeStreamEventDto(type: "done", home: HomePageDto(provider: "P", page: 1, hasNext: false, lists: [slow, fast])))
        await settle { store.state == .loaded }
        XCTAssertEqual(store.rows.map(\.name), ["Slow", "Fast"])
        continuation?.finish()
    }

    func testLatePageTwoCannotAppendAfterRefreshOfSameProvider() async {
        let gate = HomeGate()
        let store = DiscoverStore(loadHome: gate.loader)
        store.load(provider: "P")
        await settle { gate.isWaiting("P", 1) }
        gate.finish("P", 1, home("P", page: 1, ["A"]))
        await settle { store.state == .loaded }
        store.loadMore()
        await settle { gate.isWaiting("P", 2) }
        XCTAssertTrue(store.isLoadingMore)

        store.load(provider: "P", force: true)
        XCTAssertFalse(store.isLoadingMore, "refresh resets pagination it invalidated")
        await settle { gate.isWaiting("P", 1) }
        gate.finish("P", 1, home("P", page: 1, ["N"]))
        await settle { store.state == .loaded }
        gate.finish("P", 2, home("P", page: 2, ["STALE"]))
        for _ in 0..<8 { await Task.yield() }
        XCTAssertEqual(store.rows.flatMap(\.items).map(\.name), ["N"])

        store.loadMore()
        await settle { gate.isWaiting("P", 2) }
        gate.finish("P", 2, home("P", page: 2, ["N", "O", "O"], hasNext: false))
        await settle { !store.isLoadingMore }
        XCTAssertEqual(store.rows.flatMap(\.items).map(\.name), ["N", "O"], "the refreshed generation paginates from page two")
        XCTAssertFalse(store.hasNextPage)
    }

    func testClearingProviderDropsLatePageOneAndPageTwo() async {
        let gate = HomeGate()
        let store = DiscoverStore(loadHome: gate.loader)
        store.load(provider: "P")
        await settle { gate.isWaiting("P", 1) }
        store.load(provider: "")
        gate.finish("P", 1, home("P", page: 1, ["A"]))
        for _ in 0..<8 { await Task.yield() }
        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertEqual(store.state, .idle)
        XCTAssertNil(store.loadedProvider)

        store.load(provider: "P")
        await settle { gate.isWaiting("P", 1) }
        gate.finish("P", 1, home("P", page: 1, ["A"]))
        await settle { store.state == .loaded }
        store.loadMore()
        await settle { gate.isWaiting("P", 2) }
        store.load(provider: "Q")
        gate.finish("P", 2, home("P", page: 2, ["B"]))
        await settle { gate.isWaiting("Q", 1) }
        gate.finish("Q", 1, home("Q", page: 1, ["Z"], hasNext: false))
        await settle { store.state == .loaded }
        XCTAssertEqual(store.rows.flatMap(\.items).map(\.name), ["Z"])
        XCTAssertFalse(store.isLoadingMore)
    }

    func testHomepageLoadedUnderAnotherConfigurationIsNotReused() async {
        let gate = HomeGate()
        let store = DiscoverStore(loadHome: gate.loader)
        store.load(provider: "P", configuration: [1, 1, 0])
        await settle { gate.isWaiting("P", 1) }
        gate.finish("P", 1, home("P", page: 1, ["A"]))
        await settle { store.state == .loaded }
        store.load(provider: "P", configuration: [1, 1, 0])
        XCTAssertEqual(store.state, .loaded, "a fresh copy for the same configuration is reused")
        store.load(provider: "P", configuration: [2, 1, 0])
        XCTAssertEqual(store.state, .loading, "an engine or provider change reloads the homepage")
        XCTAssertEqual(store.rows.flatMap(\.items).map(\.name), ["A"], "the same provider's rows stay visible while reloading")
        await settle { gate.isWaiting("P", 1) }
        gate.finish("P", 1, home("P", page: 1, ["B"]))
        await settle { store.state == .loaded }
        XCTAssertEqual(store.rows.flatMap(\.items).map(\.name), ["B"])
    }

    @MainActor
    private final class ProviderList {
        var value: [ProviderInfoDto] = []
    }

    func testAMissingProviderNeverReplacesTheChosenOne() async throws {
        let suiteName = "discover-" + UUID().uuidString
        let suite = try XCTUnwrap(AppEnvironment.scratchDefaults(suiteName))
        addTeardownBlock { suite.removePersistentDomain(forName: suiteName) }
        let preferences = UserPreferences(defaults: suite)
        func provider(_ name: String) -> ProviderInfoDto {
            ProviderInfoDto(name: name, providerId: "id-" + name, plugin: nil, mainUrl: "", language: "en", tvTypes: [],
                            hasMainPage: true, hasQuickSearch: false, vpnStatus: "None")
        }
        let list = ProviderList()
        let store = DiscoverStore(savedPages: HomePageStore(file: nil), loadProviders: { await list.value })
        preferences.discoverProvider = "id-B"
        XCTAssertEqual(store.effectiveProvider(preferences), "id-B", "the choice stands until the engine has answered")
        XCTAssertFalse(store.askedForProviders, "Home doesn't say there are no homepages before it knows")

        // Safe Mode: no provider is loaded.
        await store.refreshProviders(preferences: preferences)
        XCTAssertTrue(store.askedForProviders)
        XCTAssertEqual(preferences.discoverProvider, "id-B")
        XCTAssertEqual(store.effectiveProvider(preferences), "")

        list.value = [provider("A")]
        await store.refreshProviders(preferences: preferences)
        XCTAssertEqual(preferences.discoverProvider, "id-B")
        XCTAssertEqual(store.effectiveProvider(preferences), "id-A", "another homepage stands in")

        list.value = [provider("A"), provider("B")]
        await store.refreshProviders(preferences: preferences)
        XCTAssertEqual(store.effectiveProvider(preferences), "id-B")

        preferences.discoverProvider = "B"
        await store.refreshProviders(preferences: preferences)
        XCTAssertEqual(preferences.discoverProvider, "id-B", "a name saved by an old version becomes its ID")
        preferences.discoverProvider = ""
        await store.refreshProviders(preferences: preferences)
        XCTAssertEqual(preferences.discoverProvider, "id-A", "a first run starts with the first homepage")
    }

    func testAFirstHomeThatBreaksOffSaysSo() throws {
        let broken = try XCTUnwrap(DiscoverStore.statusText(state: .failed("x"), updatedAt: nil, hasRows: true))
        XCTAssertEqual(broken.text, "Some sections didn't load.")
        XCTAssertTrue(broken.retry)
        XCTAssertNil(DiscoverStore.statusText(state: .failed("x"), updatedAt: nil, hasRows: false), "the empty state explains it")
        XCTAssertNil(DiscoverStore.statusText(state: .loading, updatedAt: nil, hasRows: true))
        XCTAssertEqual(DiscoverStore.statusText(state: .failed("x"), updatedAt: Date(), hasRows: true)?.retry, true)
        XCTAssertEqual(DiscoverStore.statusText(state: .loaded, updatedAt: Date(), hasRows: true)?.retry, false)
    }

    // MARK: Saved Home pages (PERF-02)

    private func savedPagesFile() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("home-pages-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("HomePages.json")
    }

    private func shown(_ store: DiscoverStore) -> [String] { store.rows.flatMap(\.items).map(\.name) }

    func testASavedHomeShowsBeforeTheProviderAnswersAndIsThenReplaced() async {
        let file = savedPagesFile()
        let gate = HomeGate()
        let first = DiscoverStore(loadHome: gate.loader, savedPages: HomePageStore(file: file))
        first.load(provider: "P")
        await settle { gate.isWaiting("P", 1) }
        gate.finish("P", 1, HomePageDto(provider: "Fixture Provider", page: 1, hasNext: true,
                                        lists: [HomePageListDto(name: "Shelf", isHorizontal: false, items: [result("A"), result("B")])]))
        await settle { first.state == .loaded }
        await first.flushSaved()

        // The next launch shows it before the engine is ready.
        let next = HomeGate()
        let relaunched = DiscoverStore(loadHome: next.loader, savedPages: HomePageStore(file: file))
        await relaunched.showSaved(provider: "P")
        XCTAssertEqual(shown(relaunched), ["A", "B"])
        let savedAt = relaunched.updatedAt
        XCTAssertNotNil(savedAt)
        XCTAssertEqual(relaunched.displayName(for: "P"), "Fixture Provider", "named from the saved page while the provider list is unknown")

        relaunched.load(provider: "P")
        XCTAssertEqual(relaunched.state, .loading)
        XCTAssertEqual(shown(relaunched), ["A", "B"], "still shown while the provider is asked")
        await settle { next.isWaiting("P", 1) }
        next.finish("P", 1, home("P", page: 1, ["C"]))
        await settle { relaunched.state == .loaded }
        XCTAssertEqual(shown(relaunched), ["C"])
        XCTAssertGreaterThan(relaunched.updatedAt ?? .distantPast, savedAt ?? .distantFuture)

        // Clear Cache forgets the saved pages.
        relaunched.clearSaved()
        await relaunched.flushSaved()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let cleared = DiscoverStore(loadHome: HomeGate().loader, savedPages: HomePageStore(file: file))
        await cleared.showSaved(provider: "P")
        XCTAssertTrue(cleared.rows.isEmpty)
    }

    func testAFailedRefreshKeepsTheSavedPage() async {
        let file = savedPagesFile()
        let gate = HomeGate()
        let first = DiscoverStore(loadHome: gate.loader, savedPages: HomePageStore(file: file))
        first.load(provider: "P")
        await settle { gate.isWaiting("P", 1) }
        gate.finish("P", 1, home("P", page: 1, ["A"]))
        await settle { first.state == .loaded }
        await first.flushSaved()

        let next = HomeGate()
        let relaunched = DiscoverStore(loadHome: next.loader, savedPages: HomePageStore(file: file))
        await relaunched.showSaved(provider: "P")
        let savedAt = relaunched.updatedAt
        relaunched.load(provider: "P")
        await settle { next.isWaiting("P", 1) }
        next.fail("P", 1)
        await settle { if case .failed = relaunched.state { return true }; return false }
        XCTAssertEqual(shown(relaunched), ["A"], "the saved page stays, with a notice instead of a full-page error")
        XCTAssertEqual(relaunched.updatedAt, savedAt, "its age is still the saved one")
    }

    func testASectionThatDoesNotLoadKeepsItsEarlierCopyInPlace() async {
        let file = savedPagesFile()
        let gate = HomeGate()
        let store = DiscoverStore(loadHome: gate.loader, savedPages: HomePageStore(file: file))
        store.load(provider: "P")
        await settle { gate.isWaiting("P", 1) }
        gate.finish("P", 1, HomePageDto(provider: "P", page: 1, hasNext: false, lists: [
            HomePageListDto(name: "Top", isHorizontal: false, items: [result("A")]),
            HomePageListDto(name: "New", isHorizontal: false, items: [result("B")]),
            HomePageListDto(name: "Last", isHorizontal: false, items: [result("C")]),
        ]))
        await settle { store.state == .loaded }

        store.load(provider: "P", force: true)
        await settle { gate.isWaiting("P", 1) }
        gate.finish("P", 1, HomePageDto(provider: "P", page: 1, hasNext: false, lists: [
            HomePageListDto(name: "Top", isHorizontal: false, items: [result("D")]),
            HomePageListDto(name: "Last", isHorizontal: false, items: [result("E")]),
        ], outcome: "partial", failedSections: ["New", "Extra", "New"]))
        await settle { store.state == .loaded }
        XCTAssertEqual(store.rows.map(\.name), ["Top", "New", "Last"], "the earlier copy keeps its place")
        XCTAssertEqual(shown(store), ["D", "B", "E"])
        XCTAssertEqual(store.staleSections, ["New"])
        XCTAssertEqual(store.failedSections, ["Extra"], "a section with nothing to show is listed once")

        await store.flushSaved()
        let relaunched = DiscoverStore(loadHome: HomeGate().loader, savedPages: HomePageStore(file: file))
        await relaunched.showSaved(provider: "P")
        XCTAssertEqual(relaunched.rows.map(\.name), ["Top", "Last"], "only what the provider returned is saved")
    }

    func testSavedPagesKeepTheNewest20ProvidersAndNoCredentials() throws {
        let file = savedPagesFile()
        let store = HomePageStore(file: file)
        var item = result("A")
        item.posterHeaders = ["Referer": "https://example.com/", "Cookie": "session=fixture-secret"]
        var pages: [String: HomePageStore.Page] = [:]
        for index in 0..<25 {
            pages["P\(index)"] = HomePageStore.Page(providerName: "Provider \(index)", savedAt: Date(timeIntervalSince1970: Double(1_700_000_000 + index)),
                                                     lists: [HomePageListDto(name: "Top", isHorizontal: false, items: [item])])
        }
        store.write(pages)
        let read = store.read()
        XCTAssertEqual(Set(read.keys), Set((5..<25).map { "P\($0)" }))
        XCTAssertEqual(read["P24"]?.lists.first?.items.first?.posterHeaders, ["Referer": "https://example.com/"])
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("fixture-secret"))
        XCTAssertGreaterThan(store.sizeBytes(), 0)
        store.remove()
        XCTAssertTrue(store.read().isEmpty)
        XCTAssertEqual(store.sizeBytes(), 0)
    }

    // MARK: Details cache (audit A38)

    func testDetailsCacheIsAuthoritativeOnlyForItsGenerationAndFreshness() {
        var cache = DetailsCache()
        let key = DetailCoordinate.result(result("A"))
        let details = series([episode(1)])
        let first = DetailsCache.Generation(engine: 1, extensions: 1, settings: 0)
        let now = Date()
        cache.store(details, for: key, generation: first, now: now)
        XCTAssertEqual(cache.current(key, generation: first, now: now.addingTimeInterval(60))?.url, details.url)
        XCTAssertFalse(cache.isStale(key, generation: first, now: now))

        // Engine restart, extension replacement/enable change and provider
        // address/credential changes each invalidate the hit.
        for changed in [DetailsCache.Generation(engine: 2, extensions: 1, settings: 0),
                        .init(engine: 1, extensions: 2, settings: 0), .init(engine: 1, extensions: 1, settings: 1)] {
            XCTAssertNil(cache.current(key, generation: changed, now: now))
            XCTAssertTrue(cache.isStale(key, generation: changed, now: now))
        }
        // Age alone also ends authority; the copy stays available for display.
        XCTAssertNil(cache.current(key, generation: first, now: now.addingTimeInterval(DetailsCache.freshness)))
        XCTAssertNotNil(cache.snapshot(key))
        XCTAssertNil(cache.snapshot(.result(result("Missing"))))
        XCTAssertFalse(cache.isStale(.result(result("Missing")), generation: first))
    }

    func testDetailsCacheEvictsLeastRecentlyUsedAndKeepsOpenPages() {
        var cache = DetailsCache()
        let generation = DetailsCache.Generation(engine: 1, extensions: 1, settings: 0)
        let keys = (0..<DetailsCache.limit).map { DetailCoordinate.result(result("T\($0)")) }
        for key in keys { cache.store(series([episode(1)]), for: key, generation: generation) }
        // Touch the oldest so it is no longer the eviction candidate.
        XCTAssertNotNil(cache.current(keys[0], generation: generation))
        let open = keys[1]
        cache.store(series([episode(1)]), for: .result(result("New")), generation: generation, keeping: [open])
        XCTAssertEqual(cache.count, DetailsCache.limit)
        XCTAssertNotNil(cache.snapshot(keys[0]), "recently used")
        XCTAssertNotNil(cache.snapshot(open), "an open page keeps its entry")
        XCTAssertNil(cache.snapshot(keys[2]), "the least recently used closed page was evicted")
    }

    // MARK: Saved info pages (PERF-03)

    func testASavedInfoPageShowsAtOnceAndIsReplacedByTheLoadedOne() {
        var cache = DetailsCache()
        let key = DetailCoordinate.result(result("A"))
        let generation = DetailsCache.Generation(engine: 1, extensions: 1, settings: 0)
        let savedAt = Date().addingTimeInterval(-3_600)
        cache.restore(series([episode(1)], url: "u/saved"), for: key, savedAt: savedAt)
        XCTAssertEqual(cache.snapshot(key)?.url, "u/saved", "shown at once")
        XCTAssertNil(cache.current(key, generation: generation), "never authoritative: the page is loaded anyway")
        XCTAssertTrue(cache.isStale(key, generation: generation), "a usable engine revalidates it")
        XCTAssertEqual(cache.savedAt(key, generation: generation), savedAt)

        cache.store(series([episode(1), episode(2)], url: "u/loaded"), for: key, generation: generation)
        XCTAssertEqual(cache.current(key, generation: generation)?.url, "u/loaded")
        XCTAssertNil(cache.savedAt(key, generation: generation), "a current page is not marked")
        cache.restore(series([episode(1)], url: "u/saved"), for: key, savedAt: savedAt)
        XCTAssertEqual(cache.snapshot(key)?.url, "u/loaded", "a saved copy never replaces a loaded page")

        // A provider change marks the loaded page as not current.
        let changed = DetailsCache.Generation(engine: 1, extensions: 2, settings: 0)
        XCTAssertTrue(cache.isStale(key, generation: changed))
        XCTAssertNotNil(cache.savedAt(key, generation: changed))
    }

    private func detailsDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("details-pages-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testInfoPagesOnDiskSurviveARelaunchWithoutCredentials() throws {
        let directory = detailsDirectory()
        var details = series([episode(1)], url: "u/a")
        details.posterHeaders = ["Referer": "https://example.com/", "Cookie": "session=fixture-secret"]
        details.trailers = [TrailerDto(url: "https://example.com/t.m3u8", referer: nil, raw: false,
                                       headers: ["Authorization": "Bearer fixture-secret", "referer": "https://example.com/"])]
        var recommended = result("R")
        recommended.posterHeaders = ["Cookie": "fixture-secret"]
        details.recommendations = [recommended]
        let now = Date()
        DetailsPageStore(directory: directory).write(details, key: "k", now: now)

        let relaunched = DetailsPageStore(directory: directory)
        let page = try XCTUnwrap(relaunched.read("k", now: now.addingTimeInterval(60)))
        XCTAssertEqual(page.details.url, "u/a")
        XCTAssertEqual(page.details.episodes.count, 1)
        XCTAssertEqual(page.savedAt.timeIntervalSince1970, now.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(page.details.posterHeaders, ["Referer": "https://example.com/"])
        XCTAssertEqual(page.details.trailers?.first?.headers, ["referer": "https://example.com/"])
        XCTAssertNil(page.details.recommendations?.first?.posterHeaders)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        XCTAssertFalse(try String(contentsOf: files[0], encoding: .utf8).contains("fixture-secret"))
        XCTAssertFalse(files[0].lastPathComponent.contains("k."), "files are named by a digest of the title")
        XCTAssertNil(relaunched.read("other"))

        // Seven days after it was saved the copy is gone.
        XCTAssertNil(relaunched.read("k", now: now.addingTimeInterval(DetailsPageStore.maximumAge)))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).isEmpty)
    }

    func testInfoPagesOnDiskKeepTheirLimitsLeastRecentlyUsedFirst() throws {
        let directory = detailsDirectory()
        let store = DetailsPageStore(directory: directory, maximumPages: 3)
        let start = Date()
        for index in 0..<3 {
            store.write(series([episode(1)], url: "u/\(index)"), key: "k\(index)", now: start.addingTimeInterval(Double(index)))
        }
        // Reading k0 makes it the most recently used.
        XCTAssertNotNil(store.read("k0", now: start.addingTimeInterval(10)))
        store.write(series([episode(1)], url: "u/3"), key: "k3", now: start.addingTimeInterval(20))
        XCTAssertNotNil(store.read("k0", now: start.addingTimeInterval(21)))
        XCTAssertNil(store.read("k1", now: start.addingTimeInterval(21)), "the least recently used page went first")
        XCTAssertNotNil(store.read("k2", now: start.addingTimeInterval(21)))
        XCTAssertNotNil(store.read("k3", now: start.addingTimeInterval(21)))
        XCTAssertGreaterThan(store.sizeBytes(), 0)

        // The byte limit holds the same way.
        let small = DetailsPageStore(directory: detailsDirectory(), maximumBytes: 1)
        small.write(series([episode(1)]), key: "k", now: start)
        XCTAssertNil(small.read("k", now: start))

        store.removeAll()
        XCTAssertEqual(store.sizeBytes(), 0)
        XCTAssertNil(store.read("k0"))
        XCTAssertNil(DetailsPageStore(directory: nil).read("k0"), "isolated runs keep nothing")
    }

    func testCategoryMapping() {
        XCTAssertEqual(MediaCategory.of("TvSeries"), .series)
        XCTAssertEqual(MediaCategory.of("AnimeMovie"), .anime)
        XCTAssertEqual(MediaCategory.of("OVA"), .anime)
        XCTAssertEqual(MediaCategory.of("AsianDrama"), .asianDrama)
        XCTAssertEqual(MediaCategory.of("Live"), .live)
        XCTAssertEqual(MediaCategory.of("Podcast"), .other)
        XCTAssertEqual(MediaTypeDisplay.name(for: "AnimeMovie"), "Anime Movie")
    }

    // MARK: New episodes

    func testEpisodeCountIgnoresDubDuplicates() {
        let details = series([episode(1, audio: "sub"), episode(1, audio: "dub"), episode(2, audio: "sub")])
        XCTAssertEqual(LibraryStore.episodeCount(details), 2)
    }

    func testFirstCheckIsABaselineThenNewEpisodesBadge() throws {
        let store = LibraryStore(inMemory: true)
        let v1 = series([episode(1), episode(2)])
        try store.upsertLibraryEntry(details: v1, watchType: .watching)
        XCTAssertEqual(try store.recordEpisodeCheck(details: v1), 0)

        let v2 = series([episode(1), episode(2), episode(3), episode(4)])
        XCTAssertEqual(try store.recordEpisodeCheck(details: v2), 2)
        XCTAssertEqual(try store.resumeItem(for: v2)?.newEpisodeCount, 2)

        try store.acknowledgeEpisodes(details: v2)
        XCTAssertEqual(try store.resumeItem(for: v2)?.newEpisodeCount, 0)
        XCTAssertEqual(try store.resumeItem(for: v2)?.knownEpisodeCount, 4)
    }

    func testOnlyWatchingSeriesAreDueForChecks() throws {
        let store = LibraryStore(inMemory: true)
        try store.upsertLibraryEntry(details: series([episode(1)], url: "u/a"), watchType: .watching)
        try store.upsertLibraryEntry(details: series([episode(1)], url: "u/b"), watchType: .completed)
        let due = try store.titlesDueForEpisodeCheck(olderThan: 60, limit: 10)
        XCTAssertEqual(due.map(\.providerURL), ["u/a"])
        try store.recordEpisodeCheck(details: series([episode(1)], url: "u/a"))
        XCTAssertTrue(try store.titlesDueForEpisodeCheck(olderThan: 60, limit: 10).isEmpty)
    }

    func testEpisodeCheckCannotWriteAfterSwitchAwayAndBack() async throws {
        let store = LibraryStore(inMemory: true)
        let initial = series([episode(1)])
        try store.upsertLibraryEntry(details: initial, watchType: .watching)
        let original = try store.captureProfileOperation()
        let preferences = UserPreferences(defaults: AppEnvironment.scratchDefaults(UUID().uuidString)!)
        preferences.checkForNewEpisodes = true
        var pending: CheckedContinuation<DetailsDto, Error>?
        let checker = EpisodeUpdateChecker(library: store, preferences: preferences, spacing: .zero,
            authorization: { 0 }, loadDetails: { _, _ in
                try await withCheckedThrowingContinuation { pending = $0 }
            })
        let run = Task { await checker.runOnce(canCheck: { true }, engineGeneration: { 1 }, reportError: { XCTFail($0) }) }
        await waitForEpisodeRequest { pending != nil }
        try store.activateProfileStore(named: "fixture-other")
        XCTAssertFalse(store.owns(original))
        try store.activateProfileStore(named: nil)
        XCTAssertFalse(store.owns(original), "Returning to the same owner must not revive an operation")
        pending?.resume(returning: series([episode(1), episode(2)]))
        await run.value
        XCTAssertNil(try store.resumeItem(for: initial)?.lastEpisodeCheck)
        XCTAssertFalse(checker.isRunning)
    }

    func testEpisodeCheckRejectsEngineReplacementLockCycleAndCancellation() async throws {
        for invalidation in 0..<3 {
            let store = LibraryStore(inMemory: true)
            let initial = series([episode(1)])
            try store.upsertLibraryEntry(details: initial, watchType: .watching)
            let preferences = UserPreferences(defaults: AppEnvironment.scratchDefaults(UUID().uuidString)!)
            preferences.checkForNewEpisodes = true
            let state = EpisodeCheckAuthorization()
            var pending: CheckedContinuation<DetailsDto, Error>?
            let checker = EpisodeUpdateChecker(library: store, preferences: preferences, spacing: .zero,
                authorization: { state.authorization }, loadDetails: { _, _ in
                    try await withCheckedThrowingContinuation { pending = $0 }
                })
            let run = Task { await checker.runOnce(canCheck: { true }, engineGeneration: { state.engine }, reportError: { XCTFail($0) }) }
            await waitForEpisodeRequest { pending != nil }
            switch invalidation {
            case 0: state.engine += 1
            case 1: state.authorization = nil; state.authorization = 1
            default: checker.cancelCurrentRun()
            }
            pending?.resume(returning: series([episode(1), episode(2)]))
            await run.value
            XCTAssertNil(try store.resumeItem(for: initial)?.lastEpisodeCheck)
            XCTAssertFalse(checker.isRunning)
        }
    }

    func testEpisodeNotificationPermissionCannotPublishAfterProfileSwitch() async throws {
        let store = LibraryStore(inMemory: true)
        let initial = series([episode(1)])
        try store.upsertLibraryEntry(details: initial, watchType: .watching)
        store.mutationClock = { .distantPast }
        try store.recordEpisodeCheck(details: initial)
        let preferences = UserPreferences(defaults: AppEnvironment.scratchDefaults(UUID().uuidString)!)
        preferences.checkForNewEpisodes = true
        preferences.notifyNewEpisodes = true
        var permission: CheckedContinuation<Bool, Never>?
        var delivered = 0
        let updated = series([episode(1), episode(2)])
        let checker = EpisodeUpdateChecker(library: store, preferences: preferences, spacing: .zero,
            authorization: { 0 }, loadDetails: { _, _ in updated },
            requestNotificationAuthorization: { await withCheckedContinuation { permission = $0 } },
            deliverNotification: { _ in delivered += 1 })
        let run = Task { await checker.runOnce(canCheck: { true }, engineGeneration: { 1 }, reportError: { XCTFail($0) }) }
        await waitForEpisodeRequest { permission != nil }
        try store.activateProfileStore(named: "fixture-other")
        permission?.resume(returning: true)
        await run.value
        XCTAssertEqual(delivered, 0)
    }

    func testEpisodeCheckUsesCapturedTitleAndRejectsConcurrentBatch() async throws {
        let store = LibraryStore(inMemory: true)
        let initial = series([episode(1)])
        try store.upsertLibraryEntry(details: initial, watchType: .watching)
        let preferences = UserPreferences(defaults: AppEnvironment.scratchDefaults(UUID().uuidString)!)
        preferences.checkForNewEpisodes = true
        var pending: CheckedContinuation<DetailsDto, Error>?
        var requests = 0
        let checker = EpisodeUpdateChecker(library: store, preferences: preferences, spacing: .zero,
            authorization: { 0 }, loadDetails: { _, _ in
                requests += 1
                return try await withCheckedThrowingContinuation { pending = $0 }
            })
        let run = Task { await checker.runOnce(canCheck: { true }, engineGeneration: { 1 }, reportError: { XCTFail($0) }) }
        await waitForEpisodeRequest { pending != nil }
        await checker.runOnce(canCheck: { true }, engineGeneration: { 1 }, reportError: { XCTFail($0) })
        pending?.resume(returning: series([episode(1), episode(2)], url: "u/other"))
        await run.value
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(try store.resumeItem(for: initial)?.knownEpisodeCount, 2)
        XCTAssertNil(try store.resumeItem(for: series([], url: "u/other")))
    }

    @MainActor
    private final class EpisodeCheckAuthorization {
        var engine: UInt64 = 1
        var authorization: UInt64? = 0
    }

    private func waitForEpisodeRequest(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Episode fixture did not reach its suspension boundary")
    }

    func testResumeExactEpisodeWinsBeforeEarlierCoordinateMatch() throws {
        let wrong = episode(2, audio: "dub"), exact = episode(2, audio: "sub")
        let details = series([wrong, exact])
        XCTAssertEqual(try LibraryStore.resumeEpisode(in: details, data: exact.data, season: 1, episode: 2), exact)
        XCTAssertThrowsError(try LibraryStore.resumeEpisode(in: details, data: "missing", season: 1, episode: 2))
        XCTAssertThrowsError(try LibraryStore.resumeEpisode(in: series([episode(1)]), data: nil, season: nil, episode: nil))
        XCTAssertEqual(try LibraryStore.resumeEpisode(in: series([exact]), data: "rotated", season: 1, episode: 2), exact)
        XCTAssertThrowsError(try LibraryStore.resumeEpisode(in: series([]), data: exact.data, season: 1, episode: 2))
        // A rotated link falls back to coordinates only within the saved edition.
        XCTAssertEqual(try LibraryStore.resumeEpisode(in: details, data: "rotated", season: 1, episode: 2, audio: "sub"), exact)
        XCTAssertEqual(try LibraryStore.resumeEpisode(in: details, data: "rotated", season: 1, episode: 2, audio: "dub"), wrong)
        XCTAssertThrowsError(try LibraryStore.resumeEpisode(in: details, data: "rotated", season: 1, episode: 2))
        XCTAssertThrowsError(try LibraryStore.resumeEpisode(in: series([wrong]), data: "rotated", season: 1, episode: 2, audio: "sub"),
                             "the other edition is not the saved episode")
    }

    func testPendingResumeRejectsProfileSwitchAndStaleFailure() async throws {
        for returnsError in [false, true] {
            let store = LibraryStore(inMemory: true)
            let details = series([episode(1)])
            try store.recordProgress(details: details, episode: details.episodes[0], progressSeconds: 100, totalDurationSeconds: 1000)
            let item = try XCTUnwrap(store.resumeItem(for: details))
            let request = try store.resumeRequest(for: item)
            var pending: CheckedContinuation<DetailsDto, Error>?
            var plays = 0, errors = 0
            let run = Task { await store.resume(request: request, isAuthorized: { true },
                loadDetails: { _, _ in try await withCheckedThrowingContinuation { pending = $0 } },
                play: { _, _, _ in plays += 1 }, reportError: { _ in errors += 1 }) }
            await waitForEpisodeRequest { pending != nil }
            try store.activateProfileStore(named: "fixture-other")
            try store.activateProfileStore(named: nil)
            XCTAssertThrowsError(try store.resumeRequest(for: item), "Old displayed model ownership must not be recaptured")
            if returnsError { pending?.resume(throwing: URLError(.notConnectedToInternet)) }
            else { pending?.resume(returning: details) }
            await run.value
            XCTAssertEqual(plays, 0); XCTAssertEqual(errors, 0)
        }
    }

    func testResumeRejectsAuthorizationChangeCancellationAndPrivacyClear() async throws {
        for invalidation in 0..<3 {
            let store = LibraryStore(inMemory: true)
            let details = series([episode(1)])
            try store.recordProgress(details: details, episode: details.episodes[0], progressSeconds: 100, totalDurationSeconds: 1000)
            let request = try store.resumeRequest(for: XCTUnwrap(store.resumeItem(for: details)))
            let state = EpisodeCheckAuthorization()
            var pending: CheckedContinuation<DetailsDto, Error>?
            var plays = 0
            let run = Task { await store.resume(request: request, isAuthorized: { state.authorization == 0 },
                loadDetails: { _, _ in try await withCheckedThrowingContinuation { pending = $0 } },
                play: { _, _, _ in plays += 1 }, reportError: { XCTFail($0) }) }
            await waitForEpisodeRequest { pending != nil }
            switch invalidation {
            case 0: state.authorization = 1
            case 1: run.cancel()
            default: try store.removeProgress(id: request.itemID)
            }
            pending?.resume(returning: details)
            await run.value
            XCTAssertEqual(plays, 0)
        }
    }

    func testResumeUsesValueSnapshotAndReportsUnavailableEpisode() async throws {
        let store = LibraryStore(inMemory: true)
        let details = series([episode(1, audio: "sub")])
        try store.recordProgress(details: details, episode: details.episodes[0], progressSeconds: 100, totalDurationSeconds: 1000)
        let request = try store.resumeRequest(for: XCTUnwrap(store.resumeItem(for: details)))
        var played: EpisodeDto?, position: Double?, errors = 0
        await store.resume(request: request, isAuthorized: { true }, loadDetails: { _, _ in details },
            play: { _, episode, at in played = episode; position = at }, reportError: { XCTFail($0) })
        XCTAssertEqual(played, details.episodes[0]); XCTAssertEqual(position, 100)
        await store.resume(request: request, isAuthorized: { true }, loadDetails: { _, _ in self.series([]) },
            play: { _, _, _ in XCTFail("Missing episode entered movie playback") }, reportError: { _ in errors += 1 })
        XCTAssertEqual(errors, 1)
        let epoch = try store.captureProfileOperation()
        try store.setUserNote(details: details, note: "Independent edit")
        XCTAssertTrue(store.owns(epoch), "Unrelated metadata edits do not invalidate profile ownership")
    }

    func testCancellingPlaybackRequestClosesItsPendingResolution() async {
        let player = PlayerViewModel()
        var stream: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        player.linksStream = { _, _ in AsyncThrowingStream { stream = $0 } }
        defer { stream?.finish(); player.close() }
        let details = series([episode(1)])
        let run = Task { await player.play(details: details, episode: details.episodes[0], preferences: .shared) }
        await waitForEpisodeRequest { stream != nil }
        XCTAssertEqual(player.phase, .resolving)
        run.cancel()
        await run.value
        await waitForEpisodeRequest { player.phase == .idle }
        XCTAssertNil(player.error)
        XCTAssertNil(player.session)
    }

    func testCancelledOldPlaybackCannotCloseReplacementSession() async {
        let player = PlayerViewModel()
        var stream: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        player.linksStream = { _, _ in AsyncThrowingStream { stream = $0 } }
        defer { stream?.finish(); player.close() }
        let details = series([episode(1), episode(2)])
        let run = Task { await player.play(details: details, episode: details.episodes[0], preferences: .shared) }
        await waitForEpisodeRequest { stream != nil }
        run.cancel()
        player.playResolved(details: details, episode: details.episodes[1],
            links: [.init(url: "https://fixture.test/video", name: "fixture", source: "fixture", quality: 0, type: "video")],
            persistsProgress: false)
        await run.value
        for _ in 0..<4 { await Task.yield() }
        XCTAssertEqual(player.session?.episode, details.episodes[1])
        XCTAssertNotEqual(player.phase, .idle)
    }

    func testDownloadedResumeUsesUUIDAndFileWithoutProviderRequest() async throws {
        let store = LibraryStore(inMemory: true)
        let file = try localResumeFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (id, request) = try localResumeFixture(store: store, file: file, savedEpisode: episode(1))
        var played: DetailsDto?, position: Double?
        await store.resume(request: request, isAuthorized: { true },
            loadDetails: { _, _ in XCTFail("Local resume contacted a provider"); throw URLError(.notConnectedToInternet) },
            play: { details, episode, at in played = details; position = at; XCTAssertNil(episode) },
            reportError: { XCTFail($0) })
        XCTAssertEqual(played?.id, LibraryIdentity.localDownload(id))
        XCTAssertEqual(played?.localDownloadID, id)
        XCTAssertNil(played?.providerId)
        XCTAssertEqual(played?.url, file.path)
        XCTAssertEqual(position, 100)
    }

    func testDownloadedResumeRejectsMissingMismatchedIncompleteAndNonFileRecords() async throws {
        for failure in 0..<6 {
            let store = LibraryStore(inMemory: true)
            let file = try localResumeFile()
            defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            let (id, request) = try localResumeFixture(store: store, file: file)
            switch failure {
            case 0: try store.deleteDownloadRecord(id: id)
            case 1:
                try store.upsertDownloadRecord(id: id, title: "Local", episodeLabel: "", provider: "P",
                    episodeData: "", destinationPath: file.path + ".moved", statusRaw: 4)
            case 2:
                try store.upsertDownloadRecord(id: id, title: "Local", episodeLabel: "", provider: "P",
                    episodeData: "", destinationPath: file.path, statusRaw: 3)
            case 3: try FileManager.default.removeItem(at: file)
            case 4:
                try store.deleteDownloadRecord(id: id)
                try store.upsertDownloadRecord(id: UUID(), title: "Other", episodeLabel: "", provider: "P",
                    episodeData: "", destinationPath: file.path, statusRaw: 4)
            default:
                try FileManager.default.removeItem(at: file)
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            }
            var errors = 0
            await store.resume(request: request, isAuthorized: { true },
                loadDetails: { _, _ in XCTFail("Invalid local record contacted a provider"); throw URLError(.badURL) },
                play: { _, _, _ in XCTFail("Invalid local record started playback") },
                reportError: { _ in errors += 1 })
            XCTAssertEqual(errors, 1, "Invalid record must report an actionable error")
        }
    }

    func testProviderCannotClaimDownloadedPlaybackPrivileges() async throws {
        let store = LibraryStore(inMemory: true)
        let details = series([episode(1)])
        try store.recordProgress(details: details, episode: details.episodes[0], progressSeconds: 100, totalDurationSeconds: 1000)
        let request = try store.resumeRequest(for: XCTUnwrap(store.resumeItem(for: details)))
        let file = try localResumeFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let localStore = LibraryStore(inMemory: true)
        let (id, _) = try localResumeFixture(store: localStore, file: file)
        let forged = localStore.detailsPreview(for: try XCTUnwrap(localStore.item(id: LibraryIdentity.localDownload(id))))
        var errors = 0
        await store.resume(request: request, isAuthorized: { true }, loadDetails: { _, _ in forged },
            play: { _, _, _ in XCTFail("Provider response acquired local privileges") }, reportError: { _ in errors += 1 })
        XCTAssertEqual(errors, 1)
    }

    func testDownloadedContinueWatchingStartsAuthorizedLocalSessionWithoutEngine() async throws {
        let store = LibraryStore.shared
        let app = AppState.shared
        let previousError = app.transientError
        app.dismissTransientError()
        let file = try localResumeFile()
        let (id, _) = try localResumeFixture(store: store, file: file)
        defer {
            app.player.close()
            app.transientError = previousError
            store.cancelProfileOperations()
            try? store.removeDownloadedEntry(downloadID: id, provider: "P", url: file.path)
            try? store.deleteDownloadRecord(id: id)
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
        XCTAssertFalse(app.isEngineBootstrapped)
        store.startResume(item: try XCTUnwrap(store.item(id: LibraryIdentity.localDownload(id))), appState: app)
        await waitForEpisodeRequest { app.player.session != nil || app.transientError != nil }
        XCTAssertNil(app.transientError)
        XCTAssertEqual(app.player.session?.details.localDownloadID, id)
        XCTAssertEqual(app.player.loadRequest?.resource.origin, .authorizedLocal)
        XCTAssertEqual(app.player.loadRequest?.url, file.path)
        XCTAssertEqual(app.player.loadRequest?.startAt, 100)
    }

    func testRemoteMovieResumeStillUsesProviderAndSavedPosition() async throws {
        let store = LibraryStore(inMemory: true)
        let movie = DetailsDto(provider: "P", url: "https://fixture.test/movie", name: "Movie", type: "Movie",
            posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: nil,
            durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
            comingSoon: false, episodes: [], movieData: "opaque-provider-data")
        try store.recordProgress(details: movie, episode: nil, progressSeconds: 100, totalDurationSeconds: 1000)
        let request = try store.resumeRequest(for: XCTUnwrap(store.resumeItem(for: movie)))
        var requested = 0, played = 0
        await store.resume(request: request, isAuthorized: { true },
            loadDetails: { provider, url in
                requested += 1; XCTAssertEqual(provider, movie.provider); XCTAssertEqual(url, movie.url)
                return movie
            }, play: { details, episode, position in
                played += 1; XCTAssertEqual(details.id, movie.id); XCTAssertNil(episode); XCTAssertEqual(position, 100)
            }, reportError: { XCTFail($0) })
        XCTAssertEqual(requested, 1); XCTAssertEqual(played, 1)
    }

    private func localResumeFixture(store: LibraryStore, file: URL, savedEpisode: EpisodeDto? = nil) throws -> (UUID, LibraryStore.ResumeRequest) {
        let id = UUID()
        try store.upsertDownloadRecord(id: id, title: "Local", episodeLabel: "", provider: "P",
            episodeData: "", destinationPath: file.path, statusRaw: 4)
        try store.markDownloaded(downloadID: id, provider: "P", url: file.path, title: "Local")
        let item = try XCTUnwrap(store.item(id: LibraryIdentity.localDownload(id)))
        let details = store.detailsPreview(for: item)
        try store.recordProgress(details: details, episode: savedEpisode, progressSeconds: 100, totalDurationSeconds: 1000)
        return (id, try store.resumeRequest(for: XCTUnwrap(store.item(id: item.id))))
    }

    private func localResumeFile() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("local-resume-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("clip.wav")
        // Valid mono 8 kHz PCM WAV with sixteen silent samples. This fixture
        // checks routing/session ownership, not decoded playback quality.
        var bytes = Data([82,73,70,70,68,0,0,0,87,65,86,69,102,109,116,32,
            16,0,0,0,1,0,1,0,64,31,0,0,128,62,0,0,2,0,16,0,100,97,116,97,32,0,0,0])
        bytes.append(Data(repeating: 0, count: 32))
        try bytes.write(to: file)
        return file
    }

    // MARK: Notes, rating, bulk

    func testNotesAndRatingPersistAndClamp() throws {
        let store = LibraryStore(inMemory: true)
        let details = series([], url: "u/n")
        try store.setUserRating(details: details, rating: 9)
        try store.setUserNote(details: details, note: "  rewatch S2  ")
        XCTAssertEqual(try store.resumeItem(for: details)?.userRating, 5)
        XCTAssertEqual(try store.resumeItem(for: details)?.userNote, "rewatch S2")
        try store.setUserNote(details: details, note: "   ")
        XCTAssertNil(try store.resumeItem(for: details)?.userNote)
    }

    func testBulkStatusChangeAndRemove() throws {
        let store = LibraryStore(inMemory: true)
        let a = series([], url: "u/1"), b = series([], url: "u/2")
        try store.upsertLibraryEntry(details: a, watchType: .planToWatch)
        try store.upsertLibraryEntry(details: b, watchType: .planToWatch)
        let ids: Set<String> = [LibraryStore.itemID(for: a), LibraryStore.itemID(for: b)]
        try store.setWatchType(itemIDs: ids, watchType: .onHold)
        XCTAssertEqual(try store.items(withWatchType: .onHold).count, 2)
        try store.setWatchType(itemIDs: ids, watchType: nil)
        XCTAssertTrue(try store.allEntries().isEmpty)
    }

    func testRememberedFiltersApplyOnlyWhileATitleMatchesThem() {
        var options = LibraryViewOptions()
        options.category = MediaCategory.anime.rawValue
        options.provider = "Gone"
        let filters = LibraryView.activeFilters(options: options, categories: [.anime, .movies], providers: ["Here"])
        XCTAssertEqual(filters.category, .anime)
        XCTAssertNil(filters.provider, "no title of the collection comes from that source any more")
        options.provider = "Here"
        XCTAssertEqual(LibraryView.activeFilters(options: options, categories: [.movies], providers: ["Here"]).provider, "Here")
        XCTAssertNil(LibraryView.activeFilters(options: options, categories: [.movies], providers: ["Here"]).category)
    }

    func testLibrarySortAndNoteSearch() throws {
        let store = LibraryStore(inMemory: true)
        let a = series([], url: "u/alpha"), b = series([], url: "u/beta")
        try store.upsertLibraryEntry(details: a, watchType: .watching)
        try store.upsertLibraryEntry(details: b, watchType: .watching)
        try store.setUserRating(details: b, rating: 4)
        try store.setUserNote(details: a, note: "cozy mystery")
        let items = try store.items(withWatchType: .watching)
        XCTAssertEqual(LibraryView.filterAndSort(items, query: "", order: .rating).first?.providerURL, "u/beta")
        XCTAssertEqual(LibraryView.filterAndSort(items, query: "mystery", order: .alphabetical).map(\.providerURL), ["u/alpha"])
    }

    private func movie(_ url: String, year: Int?, provider: String = "P") -> DetailsDto {
        DetailsDto(provider: provider, url: url, name: url, type: "Movie", posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil,
                   plot: nil, year: year, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
                   comingSoon: false, episodes: [], movieData: nil)
    }

    private func makeHydrator(_ store: LibraryStore, backoff: ProviderBackoff = ProviderBackoff(),
                          tmdb: TMDbMetadataClient = TMDbMetadataClient(apiKey: ""),
                          now: @escaping () -> Date = Date.init, locked: Bool = false,
                          loadDetails: @escaping @MainActor (String, String) async throws -> DetailsDto) -> LibraryMetadataHydrator {
        LibraryMetadataHydrator(library: store, backoff: backoff, tmdb: tmdb, spacing: .zero, tmdbSpacing: .zero, now: now,
                                authorization: { locked ? nil : 0 }, loadDetails: loadDetails)
    }

    func testHydratorFillsEveryTitleOnceAndRetriesFailuresLater() async throws {
        let store = LibraryStore(inMemory: true)
        var clock = Date(timeIntervalSince1970: 2_000_000_000)
        store.mutationClock = { clock }
        try store.upsertLibraryEntry(details: movie("u/dated", year: 2001), watchType: .watching)
        try store.upsertLibraryEntry(details: movie("u/undated", year: nil), watchType: .watching)
        try store.upsertLibraryEntry(details: movie("u/flaky", year: nil), watchType: .completed)
        XCTAssertEqual(Set(try store.titlesNeedingMetadata(includeTMDb: false).map(\.url)), ["u/dated", "u/undated", "u/flaky"],
                       "every title gets the provider's full facts once, not only those missing a year")

        var requested: [String] = []
        var failFlaky = true
        let make = {
            self.makeHydrator(store, now: { clock }) { _, url in
                requested.append(url)
                if url == "u/flaky", failFlaky { throw URLError(.timedOut) }
                // A payload naming another title must not redirect the write.
                return self.movie("u/someone-else", year: url == "u/dated" ? 2001 : 2019)
            }
        }
        let first = make()
        let worked = await first.runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        XCTAssertEqual(worked, 3)
        XCTAssertEqual(Set(requested), ["u/dated", "u/undated", "u/flaky"])
        let items = try store.items(withWatchType: .watching)
        XCTAssertEqual(items.first { $0.providerURL == "u/undated" }?.releaseYear, 2019)
        XCTAssertNil(items.first { $0.providerURL == "u/someone-else" })
        XCTAssertEqual(LibraryView.filterAndSort(items, query: "", order: .releaseYear).map(\.providerURL), ["u/undated", "u/dated"])

        requested.removeAll()
        await first.runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        XCTAssertTrue(requested.isEmpty, "done titles are never asked again; a failed one waits")

        // After the wait, and after a relaunch, only the failed title is asked again.
        clock = clock.addingTimeInterval(11 * 60)
        failFlaky = false
        await make().runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        XCTAssertEqual(requested, ["u/flaky"])
        XCTAssertEqual(try store.items(withWatchType: .completed).first?.releaseYear, 2019)
        XCTAssertTrue(try store.titlesNeedingMetadata(includeTMDb: false).isEmpty)
        XCTAssertFalse(first.isRunning)
    }

    func testLibraryTitlesAreCountedByProviderForTheEngine() throws {
        let store = LibraryStore(inMemory: true)
        try store.upsertLibraryEntry(details: movie("u/a", year: 2001, provider: "Alpha"), watchType: .watching)
        try store.upsertLibraryEntry(details: movie("u/b", year: 2002, provider: "Alpha"), watchType: .completed)
        try store.upsertLibraryEntry(details: movie("u/c", year: 2003, provider: "Beta"), watchType: .planToWatch)
        XCTAssertEqual(try store.libraryTitlesByProvider(), ["Alpha": 2, "Beta": 1])
    }

    func testLibraryCountsAreMarkedSentOnlyOnceTheEngineTakesThem() async throws {
        let store = LibraryStore(inMemory: true)
        let details = movie("u/a", year: 2001, provider: "Alpha")
        try store.upsertLibraryEntry(details: details, watchType: .watching)
        WorkerWarmthReport.engineStarted()
        var sent: [[String: Int]] = []
        var accepts = false
        let send: ([String: Int]) async -> Bool = { counts in sent.append(counts); return accepts }

        await WorkerWarmthReport.sendIfChanged(library: store, send: send)
        await WorkerWarmthReport.sendIfChanged(library: store, send: send)
        XCTAssertEqual(sent, [["Alpha": 1], ["Alpha": 1]], "a send the engine didn't take is tried again")

        accepts = true
        await WorkerWarmthReport.sendIfChanged(library: store, send: send)
        await WorkerWarmthReport.sendIfChanged(library: store, send: send)
        XCTAssertEqual(sent.count, 3, "unchanged counts the engine has are not sent again")

        try store.removeFromLibrary(details: details)
        await WorkerWarmthReport.sendIfChanged(library: store, send: send)
        await WorkerWarmthReport.sendIfChanged(library: store, send: send)
        XCTAssertEqual(sent.last, [:], "an emptied library is sent, so the engine forgets the old counts")
        XCTAssertEqual(sent.count, 4)
        WorkerWarmthReport.engineStarted()
    }

    func testHydratorShowsWhatOneRunLearnedTogether() async throws {
        let store = LibraryStore(inMemory: true)
        for index in 0..<5 {
            try store.upsertLibraryEntry(details: movie("u/title-\(index)", year: nil), watchType: .watching)
        }
        let before = store.version
        let hydrator = makeHydrator(store) { _, url in self.movie(url, year: 2020) }
        let worked = await hydrator.runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        XCTAssertEqual(worked, 5)
        XCTAssertEqual(store.version, before + 1, "five titles learned a year: one library change, not five")
        XCTAssertTrue(try store.items(withWatchType: .watching).allSatisfy { $0.releaseYear == 2020 })

        let quiet = store.version
        await makeHydrator(store) { _, url in self.movie(url, year: 2020) }.runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        XCTAssertEqual(store.version, quiet, "a run that learned nothing changes nothing on screen")
    }

    func testFailedTitlesWaitLongerEachTime() throws {
        let store = LibraryStore(inMemory: true)
        var clock = Date(timeIntervalSince1970: 2_000_000_000)
        store.mutationClock = { clock }
        try store.upsertLibraryEntry(details: movie("u/x", year: nil), watchType: .watching)
        let id = try XCTUnwrap(store.titlesNeedingMetadata(includeTMDb: false).first?.id)
        for (failure, minutes) in [(1, 10), (2, 60), (3, 360), (4, 1440), (5, 4320), (6, 4320)] {
            try store.recordMetadataFailure(itemID: id)
            clock = clock.addingTimeInterval(Double(minutes) * 60 - 30)
            XCTAssertTrue(try store.titlesNeedingMetadata(includeTMDb: false, now: clock).isEmpty, "failure \(failure)")
            clock = clock.addingTimeInterval(60)
            XCTAssertEqual(try store.titlesNeedingMetadata(includeTMDb: false, now: clock).first?.failures, failure)
        }
    }

    func testAnUnavailableProviderIsAskedOncePerSession() async throws {
        let store = LibraryStore(inMemory: true)
        try store.upsertLibraryEntry(details: movie("u/a", year: nil, provider: "Gone"), watchType: .watching)
        try store.upsertLibraryEntry(details: movie("u/b", year: nil, provider: "Gone"), watchType: .watching)
        try store.upsertLibraryEntry(details: movie("u/c", year: nil), watchType: .watching)
        var requested: [String] = []
        let hydrator = makeHydrator(store) { provider, url in
            requested.append(url)
            if provider == "Gone" { throw DaemonClient.DaemonError.http(statusCode: 422, detail: "provider unavailable") }
            return self.movie(url, year: 2020)
        }
        await hydrator.runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        XCTAssertEqual(requested.filter { $0 != "u/c" }.count, 1, "the second title of a missing provider is not asked")
        XCTAssertTrue(requested.contains("u/c"))
        XCTAssertEqual(hydrator.unavailableProviders, ["Gone"])
        requested.removeAll()
        await hydrator.runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        XCTAssertTrue(requested.isEmpty)
        XCTAssertEqual(try store.titlesNeedingMetadata(includeTMDb: false).count, 2,
                       "no failure is recorded: the titles are tried again once the provider is back")
        hydrator.resetAttempts()
        await hydrator.runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        XCTAssertEqual(requested.count, 1)
    }

    func testHydratorDoesNothingWhileLockedOrUnusable() async throws {
        let store = LibraryStore(inMemory: true)
        try store.upsertLibraryEntry(details: series([], url: "u/x"), watchType: .watching)
        var requests = 0
        let load: @MainActor (String, String) async throws -> DetailsDto = { _, _ in
            requests += 1; return self.series([], url: "u/x")
        }
        await makeHydrator(store, locked: true, loadDetails: load).runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        await makeHydrator(store, loadDetails: load).runOnce(online: { false }, canUseProviders: { true }, engineGeneration: { 1 })
        await makeHydrator(store, loadDetails: load).runOnce(canUseProviders: { false }, engineGeneration: { 1 })
        XCTAssertEqual(requests, 0)
    }

    func testTMDbFillsDatesDuringPlaybackOnceProviderFactsAreIn() async throws {
        let store = LibraryStore(inMemory: true)
        try store.upsertLibraryEntry(details: movie("u/opened", year: 1995), watchType: .watching)
        try store.upsertLibraryEntry(details: movie("u/pending", year: 1999), watchType: .watching)
        try store.acknowledgeEpisodes(details: movie("u/opened", year: 1995))
        let stub = TMDbStub([
            "/3/search/movie": #"{"results":[{"id":949,"title":"u/opened","release_date":"1995-12-15"}]}"#,
            "/3/movie/949": #"{"release_date":"1995-12-15","runtime":170,"imdb_id":"tt0113277"}"#,
        ])
        var providerRequests = 0
        let hydrator = makeHydrator(store, tmdb: TMDbMetadataClient(apiKey: "k", fetch: stub.fetch)) { _, url in
            providerRequests += 1; return self.movie(url, year: nil)
        }
        // Playing: no provider requests, but TMDB is asked for the title whose
        // provider facts are in; the other waits for its provider.
        await hydrator.runOnce(canUseProviders: { false }, engineGeneration: { 1 })
        XCTAssertEqual(providerRequests, 0)
        XCTAssertEqual(stub.paths, ["/3/search/movie", "/3/movie/949"])
        let opened = try XCTUnwrap(try store.items(withWatchType: .watching).first { $0.providerURL == "u/opened" })
        XCTAssertEqual(opened.releaseDate, TitleMetadata.date(year: 1995, month: 12, day: 15))
        XCTAssertEqual(opened.runtimeMinutes, 170)
        XCTAssertEqual(opened.tmdbID, 949)
        XCTAssertEqual(opened.imdbID, "tt0113277")
        XCTAssertEqual(opened.releaseYear, 1995, "TMDB never changes the provider's year")
        XCTAssertNotNil(opened.tmdbCheckedAt)
        XCTAssertEqual(try store.titlesNeedingMetadata(includeTMDb: true).map(\.url), ["u/pending"])
    }

    func testARefusedTMDbKeyStopsTMDbForTheSession() async throws {
        let store = LibraryStore(inMemory: true)
        try store.upsertLibraryEntry(details: movie("u/a", year: 2000), watchType: .watching)
        try store.upsertLibraryEntry(details: movie("u/b", year: 2001), watchType: .watching)
        try store.acknowledgeEpisodes(details: movie("u/a", year: 2000))
        try store.acknowledgeEpisodes(details: movie("u/b", year: 2001))
        let stub = TMDbStub([:], status: 401)
        let hydrator = makeHydrator(store, tmdb: TMDbMetadataClient(apiKey: "bad", fetch: stub.fetch)) { _, _ in
            XCTFail("provider facts are already in"); return self.movie("u/a", year: nil)
        }
        await hydrator.runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        XCTAssertEqual(stub.paths.count, 1)
        XCTAssertTrue(hydrator.tmdbDisabled)
        await hydrator.runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        XCTAssertEqual(stub.paths.count, 1)
        XCTAssertEqual(try store.titlesNeedingMetadata(includeTMDb: true).count, 2, "nothing is marked as checked")
    }

    // MARK: ENG-05: background back-off after DNS failures

    private func dnsFailure() -> DaemonClient.DaemonError {
        .operationFailure(OperationFailureDto(code: "dns_failure", stage: "details", requestId: "r-1",
            publicMessage: "The provider's site address couldn't be found.", retryable: true, installationId: nil,
            providerId: "P", redactedCause: nil, remoteStatus: nil, elapsedMs: 0))
    }

    func testProviderBackoffIsOneHourThenSixThenTwentyFour() {
        var now = Date(timeIntervalSince1970: 1_000_000)
        let backoff = ProviderBackoff(now: { now })
        func failThenExpectPause(hours: TimeInterval, line: UInt = #line) {
            backoff.recordFailure("P", error: dnsFailure())
            let start = now
            now = start.addingTimeInterval(hours * 3600 - 60)
            XCTAssertTrue(backoff.isPaused("P"), "still paused a minute before \(hours) h", line: line)
            now = start.addingTimeInterval(hours * 3600 + 1)
            XCTAssertFalse(backoff.isPaused("P"), "asked again after \(hours) h", line: line)
        }
        XCTAssertFalse(backoff.isPaused("P"))
        failThenExpectPause(hours: 1)
        failThenExpectPause(hours: 6)
        failThenExpectPause(hours: 24)
        failThenExpectPause(hours: 24) // the pause stays at a day
        XCTAssertFalse(backoff.isPaused("Q"), "per provider")

        backoff.recordFailure("P", error: DaemonClient.DaemonError.extensionFailure(code: "provider_no_data", message: "x"))
        XCTAssertFalse(backoff.isPaused("P"), "only a DNS failure pauses")
        backoff.recordSuccess("P")
        failThenExpectPause(hours: 1) // an answer starts the schedule over
    }

    func testEpisodeCheckLeavesAProviderAloneAfterADNSFailure() async throws {
        let store = LibraryStore(inMemory: true)
        try store.upsertLibraryEntry(details: series([episode(1)], url: "u/a"), watchType: .watching)
        try store.upsertLibraryEntry(details: series([episode(1)], url: "u/b"), watchType: .watching)
        let preferences = UserPreferences(defaults: AppEnvironment.scratchDefaults(UUID().uuidString)!)
        preferences.checkForNewEpisodes = true
        let backoff = ProviderBackoff()
        var requests = 0
        let checker = EpisodeUpdateChecker(library: store, preferences: preferences, backoff: backoff, spacing: .zero,
            authorization: { 0 }, loadDetails: { _, _ in
                requests += 1
                throw self.dnsFailure()
            })
        await checker.runOnce(canCheck: { true }, engineGeneration: { 1 }, reportError: { XCTFail($0) })
        XCTAssertEqual(requests, 1, "the second title of a provider whose site doesn't resolve is not asked")
        XCTAssertTrue(backoff.isPaused("P"))
        XCTAssertTrue(try store.titlesDueForEpisodeCheck(olderThan: 60, limit: 10).isEmpty,
                      "both titles wait for the next check instead of crowding out others")
    }

    func testHydratorLeavesAProviderAloneAfterADNSFailure() async throws {
        let store = LibraryStore(inMemory: true)
        try store.upsertLibraryEntry(details: series([], url: "u/x"), watchType: .watching)
        try store.upsertLibraryEntry(details: series([], url: "u/y"), watchType: .watching)
        let backoff = ProviderBackoff()
        var requests = 0
        let hydrator = makeHydrator(store, backoff: backoff) { _, _ in
            requests += 1
            throw self.dnsFailure()
        }
        await hydrator.runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(backoff.isPaused("P"))
        await hydrator.runOnce(canUseProviders: { true }, engineGeneration: { 1 })
        XCTAssertEqual(requests, 1, "the paused provider's titles wait")
    }

    func testLibrarySortsByReleaseYearAndDirection() throws {
        let store = LibraryStore(inMemory: true)
        func movie(_ url: String, year: Int?) -> DetailsDto {
            DetailsDto(provider: "P", url: url, name: url, type: "Movie", posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil,
                       plot: nil, year: year, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
                       comingSoon: false, episodes: [], movieData: nil)
        }
        try store.upsertLibraryEntry(details: movie("u/old", year: 1999), watchType: .watching)
        try store.upsertLibraryEntry(details: movie("u/unknown", year: nil), watchType: .watching)
        try store.upsertLibraryEntry(details: movie("u/new", year: 2024), watchType: .watching)
        var items = try store.items(withWatchType: .watching)
        XCTAssertEqual(LibraryView.filterAndSort(items, query: "", order: .releaseYear).map(\.providerURL), ["u/new", "u/old", "u/unknown"])
        XCTAssertEqual(LibraryView.filterAndSort(items, query: "", order: .releaseYear, reversed: true).map(\.providerURL),
                       ["u/old", "u/new", "u/unknown"], "titles without a year stay last")
        XCTAssertEqual(LibraryView.filterAndSort(items, query: "", order: .alphabetical, reversed: true).map(\.providerURL),
                       ["u/unknown", "u/old", "u/new"])
        XCTAssertEqual(LibraryView.filterAndSort(items, query: "", order: .dateAdded).first?.providerURL, "u/new")
        XCTAssertEqual(LibraryView.filterAndSort(items, query: "", order: .dateAdded, reversed: true).first?.providerURL, "u/old")

        // Opening the title later fills in a year it was filed without.
        try store.acknowledgeEpisodes(details: movie("u/unknown", year: 2030))
        items = try store.items(withWatchType: .watching)
        XCTAssertEqual(LibraryView.filterAndSort(items, query: "", order: .releaseYear).first?.providerURL, "u/unknown")
    }

    func testCustomOrderIsSavedPerCollectionAndNewTitlesLead() throws {
        let store = LibraryStore(inMemory: true)
        let a = series([], url: "u/a"), b = series([], url: "u/b"), c = series([], url: "u/c")
        for details in [a, b, c] { try store.upsertLibraryEntry(details: details, watchType: .planToWatch) }
        func ids(_ collection: LibraryCollection, _ items: [StoredMediaItem]) -> [String] {
            var options = LibraryViewOptions()
            options.sort = .custom
            return LibraryView.arranged(items, options: options, collection: collection).map(\.providerURL)
        }
        let shown = try store.items(withWatchType: .planToWatch).map(\.id)
        let idA = LibraryStore.itemID(for: a), idC = LibraryStore.itemID(for: c)
        let order = try XCTUnwrap(LibraryView.reordered(shown, moving: shown[2], onto: shown[0]))
        XCTAssertEqual(order, [shown[2], shown[0], shown[1]])
        XCTAssertEqual(LibraryView.reordered(shown, moving: shown[0], onto: shown[2]), [shown[1], shown[2], shown[0]])
        XCTAssertNil(LibraryView.reordered(shown, moving: idC, onto: idC))
        let activity = try store.items(withWatchType: .planToWatch).map(\.lastUpdated)
        try store.setCustomOrder(itemIDs: [idC, idA, LibraryStore.itemID(for: b)], favorites: false)
        XCTAssertEqual(ids(.planToWatch, try store.items(withWatchType: .planToWatch)), ["u/c", "u/a", "u/b"])
        XCTAssertEqual(try store.items(withWatchType: .planToWatch).map(\.lastUpdated), activity, "arranging is not activity")

        // A title added afterwards has no place yet and leads.
        let d = series([], url: "u/d")
        try store.upsertLibraryEntry(details: d, watchType: .planToWatch)
        XCTAssertEqual(ids(.planToWatch, try store.items(withWatchType: .planToWatch)), ["u/d", "u/c", "u/a", "u/b"])

        // Favorites keep their own arrangement; moving collections forgets the old place.
        try store.toggleFavorite(details: a)
        try store.toggleFavorite(details: b)
        try store.setCustomOrder(itemIDs: [LibraryStore.itemID(for: b), idA], favorites: true)
        XCTAssertEqual(ids(.favorites, try store.favorites), ["u/b", "u/a"])
        XCTAssertEqual(ids(.planToWatch, try store.items(withWatchType: .planToWatch)), ["u/d", "u/c", "u/a", "u/b"])
        try store.upsertLibraryEntry(details: a, watchType: .watching)
        XCTAssertNil(try store.items(withWatchType: .watching).first?.sortPosition)
        XCTAssertEqual(ids(.favorites, try store.favorites), ["u/b", "u/a"])
    }

    func testAReplacedCustomOrderCanBePutBack() throws {
        let store = LibraryStore(inMemory: true)
        let a = series([], url: "u/a"), b = series([], url: "u/b"), c = series([], url: "u/c")
        for details in [a, b, c] { try store.upsertLibraryEntry(details: details, watchType: .planToWatch) }
        let (idA, idB, idC) = (LibraryStore.itemID(for: a), LibraryStore.itemID(for: b), LibraryStore.itemID(for: c))
        XCTAssertTrue(try store.customPositions(favorites: false).isEmpty)
        try store.setCustomOrder(itemIDs: [idC, idA], favorites: false)
        let before = try store.customPositions(favorites: false)
        XCTAssertEqual(before, [idC: 0, idA: 1], "a title without a place is left out")
        XCTAssertTrue(try store.customPositions(favorites: true).isEmpty)

        try store.setCustomOrder(itemIDs: [idA, idB, idC], favorites: false)
        try store.restoreCustomPositions(before, for: [idA, idB, idC], favorites: false)
        XCTAssertEqual(try store.customPositions(favorites: false), before)
        XCTAssertNil(try store.item(id: idB)?.sortPosition, "it had no place before either")
    }

    func testTakingTitlesOutOfFavoritesKeepsTheirStatus() throws {
        let store = LibraryStore(inMemory: true)
        let watching = series([], url: "u/watching"), only = series([], url: "u/only"), other = series([], url: "u/other")
        try store.upsertLibraryEntry(details: watching, watchType: .watching)
        for details in [watching, only, other] { try store.toggleFavorite(details: details) }
        let version = store.version
        try store.setFavorite(itemIDs: [LibraryStore.itemID(for: watching), LibraryStore.itemID(for: only), "unknown"], isFavorite: false)
        XCTAssertEqual(store.version, version + 1, "one save for all of them")
        XCTAssertEqual(try store.favorites.map(\.providerURL), ["u/other"])
        XCTAssertEqual(try store.watchType(details: watching), .watching)
        try store.setFavorite(itemIDs: [LibraryStore.itemID(for: other)], isFavorite: true)
        XCTAssertEqual(store.version, version + 1, "already one: nothing to save")
        try store.setFavorite(itemIDs: [LibraryStore.itemID(for: only)], isFavorite: true)
        XCTAssertEqual(Set(try store.favorites.map(\.providerURL)), ["u/other", "u/only"])
    }

    func testLibraryViewOptionsAndHomeShelfPersist() throws {
        let suite = AppEnvironment.scratchDefaults(UUID().uuidString)!
        let preferences = UserPreferences(defaults: suite)
        XCTAssertEqual(preferences.homeShelf, .collection(.planToWatch))
        XCTAssertNil(preferences.libraryViewOptions[LibraryCollection.watching.rawValue])
        preferences.homeShelf = .collection(.completed)
        var options = LibraryViewOptions()
        options.sort = .releaseYear
        options.displayMode = .gallery
        options.reversed = true
        options.category = MediaCategory.anime.rawValue
        options.provider = "P"
        preferences.libraryViewOptions[LibraryCollection.watching.rawValue] = options

        let reloaded = UserPreferences(defaults: suite)
        XCTAssertEqual(reloaded.homeShelf, .collection(.completed))
        reloaded.homeShelf = .collection(.favorites)
        XCTAssertEqual(UserPreferences(defaults: suite).homeShelf, .collection(.favorites))
        reloaded.homeShelf = .page(id: "P1")
        XCTAssertEqual(UserPreferences(defaults: suite).homeShelf, .page(id: "P1"))
        // Earlier versions stored a WatchType raw value; unknown values fall back.
        suite.set(WatchType.onHold.rawValue, forKey: "homeShelf")
        XCTAssertEqual(UserPreferences(defaults: suite).homeShelf, .collection(.onHold))
        suite.set("page:", forKey: "homeShelf")
        XCTAssertEqual(UserPreferences(defaults: suite).homeShelf, .default)
        XCTAssertEqual(reloaded.libraryViewOptions[LibraryCollection.watching.rawValue], options)
        XCTAssertNil(reloaded.libraryViewOptions[LibraryCollection.favorites.rawValue], "each collection keeps its own")

        // A sort this build does not know falls back instead of dropping everything.
        suite.set(Data(#"{"watching":{"sort":"future","reversed":true,"provider":"P"}}"#.utf8), forKey: "libraryViewOptions")
        let tolerant = UserPreferences(defaults: suite).libraryViewOptions["watching"]
        XCTAssertEqual(tolerant?.sort, .recentActivity)
        XCTAssertEqual(tolerant?.reversed, true)
        XCTAssertEqual(tolerant?.provider, "P")
    }

    // MARK: History

    func testHistoryGroupsByDayMostRecentFirst() {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!
        func row(_ id: String, _ date: Date) -> HistoryView.Row {
            HistoryView.Row(id: id, itemID: id, title: id, posterURL: nil, provider: "P", providerID: nil, providerURL: "u", label: nil, fraction: nil, watched: false, updatedAt: date)
        }
        let groups = HistoryView.groupedByDay([row("a", now), row("b", now), row("c", yesterday)], calendar: calendar)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].rows.map(\.id), ["a", "b"])
        XCTAssertEqual(groups[1].rows.map(\.id), ["c"])
    }

    func testPreviewForSearchResultCarriesIdentity() {
        let preview = LibraryStore.shared.detailsPreview(for: result("X", provider: "Prov", type: "Anime"))
        XCTAssertEqual(LibraryStore.itemID(for: preview), "Prov|u/X")
        XCTAssertEqual(preview.type, "Anime")
    }
}


/// Holds each homepage request until the test releases it.
@MainActor
private final class HomeGate {
    private var waiting: [String: [CheckedContinuation<HomePageDto, Error>]] = [:]
    nonisolated var loader: DiscoverStore.HomeLoader {
        { [self] provider, page in
            try await withCheckedThrowingContinuation { continuation in
                Task { @MainActor in self.waiting["\(provider)#\(page)", default: []].append(continuation) }
            }
        }
    }
    func isWaiting(_ provider: String, _ page: Int) -> Bool { !(waiting["\(provider)#\(page)"] ?? []).isEmpty }
    func finish(_ provider: String, _ page: Int, _ home: HomePageDto) {
        guard var queue = waiting["\(provider)#\(page)"], !queue.isEmpty else { return XCTFail("no pending \(provider) page \(page)") }
        queue.removeFirst().resume(returning: home)
        waiting["\(provider)#\(page)"] = queue
    }
    func fail(_ provider: String, _ page: Int) {
        guard var queue = waiting["\(provider)#\(page)"], !queue.isEmpty else { return XCTFail("no pending \(provider) page \(page)") }
        queue.removeFirst().resume(throwing: URLError(.timedOut))
        waiting["\(provider)#\(page)"] = queue
    }
}
