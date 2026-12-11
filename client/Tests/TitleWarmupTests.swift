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
    private var savedLinks: (stream: @MainActor (String, String) -> AsyncThrowingStream<LinksStreamEventDto, Error>, lifetime: Duration)!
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
        savedLinks = (warmup.linksStream, warmup.earlyLifetime)
        warmup.linksStream = { [weak self] _, data in
            self?.searches.append(data)
            return AsyncThrowingStream { _ in }
        }
    }

    override func tearDown() async throws {
        warmup.reset()
        (warmup.linger, warmup.warmWorker, warmup.pinWorker, warmup.unpinWorker) = saved
        (warmup.linksStream, warmup.earlyLifetime) = savedLinks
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

    func testLiveTitlesTitlesNotOutAndMissingDataAreNotSearched() {
        warmup.findLinksEarly(show("alpha", type: "Live"), data: "channel")
        warmup.findLinksEarly(show("alpha", comingSoon: true), data: "ep-1")
        warmup.findLinksEarly(show("alpha"), data: nil)
        warmup.findLinksEarly(show("alpha"), data: "")
        XCTAssertTrue(searches.isEmpty)
    }
}
