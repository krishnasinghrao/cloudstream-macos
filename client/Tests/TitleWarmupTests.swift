import XCTest
@testable import CloudStream

/// PERF-11: the open show's extension is started and kept running while its
/// page is open and for a while after, one show at a time.
@MainActor
final class TitleWarmupTests: XCTestCase {
    private var warmed: [String] = []
    private var pinned: [String] = []
    private var unpinned: [String] = []
    private var pinCount = 0
    private let warmup = TitleWarmup.shared
    private var saved: (linger: Duration, warm: @MainActor (String) async -> Void,
                        pin: @MainActor (String) async throws -> String?, unpin: @MainActor (String) async -> Void)!
    private var savedLinks: (stream: @MainActor (String, String) -> AsyncThrowingStream<LinksStreamEventDto, Error>, lifetime: Duration,
                              dwell: Duration)!
    private var savedLookup: (lookUp: @Sendable (String) async -> Void, preferred: @MainActor (StreamLinkDto, DetailsDto) -> Bool)!
    private var searches: [String] = []

    override func setUp() async throws {
        saved = (warmup.linger, warmup.warmWorker, warmup.pinWorker, warmup.unpinWorker)
        warmup.reset()
        warmup.warmWorker = { [weak self] in self?.warmed.append($0) }
        warmup.pinWorker = { [weak self] provider in
            guard let self else { return nil }
            self.pinCount += 1
            self.pinned.append(provider)
            return "pin-\(self.pinCount)"
        }
        warmup.unpinWorker = { [weak self] in self?.unpinned.append($0) }
        warmup.linger = .milliseconds(150)
        savedLinks = (warmup.linksStream, warmup.earlyLifetime, warmup.dwell)
        warmup.dwell = .zero
        savedLookup = (warmup.lookUpAddress, warmup.isPreferred)
        warmup.lookUpAddress = { _ in }
        warmup.linksStream = { [weak self] _, data in
            self?.searches.append(data)
            return AsyncThrowingStream { _ in }
        }
    }

    override func tearDown() async throws {
        warmup.reset()
        (warmup.linger, warmup.warmWorker, warmup.pinWorker, warmup.unpinWorker) = saved
        (warmup.linksStream, warmup.earlyLifetime, warmup.dwell) = savedLinks
        (warmup.lookUpAddress, warmup.isPreferred) = savedLookup
    }

    private func show(_ provider: String, url: String = "u/show", type: String = "TvSeries", comingSoon: Bool = false) -> DetailsDto {
        DetailsDto(provider: provider, url: url, name: "Show", type: type, posterUrl: nil, backgroundPosterUrl: nil,
                   logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
                   comingSoon: comingSoon, episodes: [], movieData: nil)
    }

    private func settle(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "warm-up did not reach the expected state")
    }

    func testOpeningAShowsPageStartsAndPinsItsExtension() async {
        warmup.pageOpened(show("alpha"))
        await settle { pinned == ["alpha"] }
        XCTAssertEqual(warmed, ["alpha"])
        XCTAssertEqual(warmup.heldProvider, "alpha")
    }

    func testThePinLastsALittleAfterThePageClosesThenGoes() async {
        warmup.pageOpened(show("alpha"))
        await settle { pinned.count == 1 }
        warmup.pageClosed(show("alpha"))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(unpinned.isEmpty, "still held right after closing")
        await settle { unpinned == ["pin-1"] }
        XCTAssertNil(warmup.heldProvider)
    }

    func testComingBackWithinTheLingerKeepsTheSamePin() async throws {
        warmup.pageOpened(show("alpha"))
        await settle { pinned.count == 1 }
        warmup.pageClosed(show("alpha"))
        warmup.pageOpened(show("alpha", url: "u/other-show"))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(pinned, ["alpha"], "no second pin")
        XCTAssertTrue(unpinned.isEmpty, "the linger was cancelled")
    }

    func testAnotherShowsPageTakesOverTheOnePin() async {
        warmup.pageOpened(show("alpha"))
        await settle { pinned.count == 1 }
        warmup.pageOpened(show("beta"))
        await settle { pinned == ["alpha", "beta"] }
        await settle { unpinned == ["pin-1"] }
        XCTAssertEqual(warmup.heldProvider, "beta", "one show at a time")
    }

    func testAPinThatArrivesAfterTheShowWasLetGoIsReleasedAtOnce() async {
        var release: CheckedContinuation<Void, Never>?
        warmup.pinWorker = { _ in
            await withCheckedContinuation { release = $0 }
            return "late-pin"
        }
        warmup.pageOpened(show("alpha"))
        await settle { release != nil }
        warmup.reset()
        release?.resume()
        await settle { unpinned == ["late-pin"] }
    }

    // MARK: Early links (PERF-12)

    func testTheEpisodeThePlayButtonWouldPlayIsSearchedOnceAndTakenOnce() {
        let page = show("alpha")
        warmup.findLinksEarly(page, data: "ep-3")
        warmup.findLinksEarly(page, data: "ep-3")
        XCTAssertEqual(searches, ["ep-3"], "one search for the same episode")
        XCTAssertNil(warmup.takeEarlyLinks(provider: "alpha", detailsURL: page.url, data: "ep-4"), "another episode")
        XCTAssertNil(warmup.takeEarlyLinks(provider: "beta", detailsURL: page.url, data: "ep-3"), "another source")
        XCTAssertNotNil(warmup.takeEarlyLinks(provider: "alpha", detailsURL: page.url, data: "ep-3"))
        XCTAssertNil(warmup.takeEarlyLinks(provider: "alpha", detailsURL: page.url, data: "ep-3"), "taken once")
    }

    func testANewEpisodeReplacesTheSearchAndClosingThePageStopsAnUntakenOne() {
        let page = show("alpha")
        warmup.findLinksEarly(page, data: "ep-3")
        warmup.findLinksEarly(page, data: "ep-4")
        XCTAssertEqual(searches, ["ep-3", "ep-4"])
        XCTAssertNil(warmup.takeEarlyLinks(provider: "alpha", detailsURL: page.url, data: "ep-3"))
        warmup.pageClosed(page)
        XCTAssertNil(warmup.takeEarlyLinks(provider: "alpha", detailsURL: page.url, data: "ep-4"), "stopped on close")
    }

    func testStaleEarlyLinksAreNotUsedAndAreSearchedAgain() async throws {
        warmup.earlyLifetime = .milliseconds(30)
        let page = show("alpha")
        warmup.findLinksEarly(page, data: "ep-3")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(warmup.takeEarlyLinks(provider: "alpha", detailsURL: page.url, data: "ep-3"), "links are tokens with a lifetime")
        warmup.findLinksEarly(page, data: "ep-3")
        XCTAssertEqual(searches, ["ep-3", "ep-3"])
    }

    func testAPageOnlyGlancedAtStartsNoSearch() async throws {
        warmup.dwell = .milliseconds(100)
        let page = show("alpha")
        warmup.findLinksEarly(page, data: "ep-3")
        warmup.pageClosed(page)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(searches.isEmpty, "closed before the dwell")
        warmup.findLinksEarly(page, data: "ep-3")
        warmup.findLinksEarly(page, data: "ep-3")
        XCTAssertTrue(searches.isEmpty, "not before the dwell")
        await settle { searches == ["ep-3"] }
        XCTAssertNotNil(warmup.takeEarlyLinks(provider: "alpha", detailsURL: page.url, data: "ep-3"))
        // Play pressed before the dwell: no search starts behind the player's own.
        warmup.findLinksEarly(page, data: "ep-4")
        XCTAssertNil(warmup.takeEarlyLinks(provider: "alpha", detailsURL: page.url, data: "ep-4"))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(searches, ["ep-3"])
    }

    func testLiveTitlesTitlesNotOutAndMissingDataAreNotSearched() {
        warmup.findLinksEarly(show("alpha", type: "Live"), data: "channel")
        warmup.findLinksEarly(show("alpha", comingSoon: true), data: "ep-1")
        warmup.findLinksEarly(show("alpha"), data: nil)
        warmup.findLinksEarly(show("alpha"), data: "")
        XCTAssertTrue(searches.isEmpty)
    }

    // MARK: Address lookup (PERF-13)

    private func streamLink(_ source: String, _ url: String, headers: [String: String] = [:]) -> StreamLinkDto {
        StreamLinkDto(url: url, name: source, source: source, quality: 1080, type: "video", headers: headers)
    }

    func testThePreferredSourcesHostIsLookedUpOnceWhenItsLinkArrives() async {
        let looked = LockedHosts()
        warmup.lookUpAddress = { await looked.add($0) }
        warmup.isPreferred = { link, _ in link.source == "wanted" }
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        warmup.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
        warmup.findLinksEarly(show("alpha"), data: "ep-1")
        feed?.yield(LinksStreamEventDto(type: "link", link: streamLink("other", "https://other.example/v.m3u8"), subtitle: nil, error: nil))
        feed?.yield(LinksStreamEventDto(type: "link", link: streamLink("wanted", "https://cdn.example/v.m3u8"), subtitle: nil, error: nil))
        feed?.yield(LinksStreamEventDto(type: "link", link: streamLink("wanted", "https://cdn2.example/v.m3u8"), subtitle: nil, error: nil))
        var hosts: [String] = []
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while hosts.isEmpty, ContinuousClock.now < deadline { hosts = await looked.hosts; try? await Task.sleep(for: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(50))
        hosts = await looked.hosts
        XCTAssertEqual(hosts, ["cdn.example"], "the first preferred link only, once")
    }

    func testOnlyStreamsThePlayerOpensItselfAreLookedUp() {
        XCTAssertEqual(TitleWarmup.lookupHost(streamLink("a", "https://cdn.example/v.mp4")), "cdn.example")
        XCTAssertNil(TitleWarmup.lookupHost(streamLink("a", "https://cdn.example/v.mp4", headers: ["Cookie": "s=1"])),
                     "a credentialed stream goes through the engine's relay and resolver")
        XCTAssertNil(TitleWarmup.lookupHost(streamLink("a", "http://127.0.0.1/v.mp4")), "an address needs no lookup")
        XCTAssertNil(TitleWarmup.lookupHost(streamLink("a", "http://[::1]/v.mp4")))
        XCTAssertNil(TitleWarmup.lookupHost(streamLink("a", "http://localhost/v.mp4")))
        XCTAssertNil(TitleWarmup.lookupHost(StreamLinkDto(url: "https://cdn.example/1.ts", name: "a", source: "a", quality: 0, type: "video",
                                                         isPlaylist: true, playlist: ["https://cdn.example/1.ts"])), "segment lists")
        XCTAssertNil(TitleWarmup.lookupHost(streamLink("a", "file:///tmp/v.mp4")))
    }
}

private actor LockedHosts {
    private(set) var hosts: [String] = []
    func add(_ host: String) { hosts.append(host) }
}
