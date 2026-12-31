import XCTest
@testable import CloudStream

/// The links of what was pressed are searched for beside its page's load.
@MainActor
final class TitleWarmupTests: XCTestCase {
    private let warmup = TitleWarmup()
    private var searches: [String] = []
    private var stopped: [String] = []

    override func setUp() async throws {
        warmup.linksStream = { [weak self] _, data in
            self?.searches.append(data)
            return AsyncThrowingStream { continuation in
                continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.stopped.append(data) } }
            }
        }
    }

    private func take(_ provider: String = "alpha", url: String = "u/show", _ data: String?) -> PrefetchFeed? {
        warmup.takeEarlyLinks(provider: provider, detailsURL: url, data: data)
    }

    private func settle(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "the search did not reach the expected state")
    }

    func testThePlayerTakesTheSearchOnce() {
        XCTAssertNotNil(warmup.startSearch(provider: "alpha", detailsURL: "u/show", data: "ep-3"))
        XCTAssertEqual(searches, ["ep-3"])
        let feed = take("ep-3")
        XCTAssertNotNil(feed)
        XCTAssertNil(take("ep-3"), "taken once")
        feed?.cancel()
    }

    func testAnotherEpisodeOrSourceStopsTheSearch() async {
        for (provider, url, data) in [("alpha", "u/show", "ep-4"), ("beta", "u/show", "ep-3"), ("alpha", "u/other", "ep-3")] {
            stopped = []
            _ = warmup.startSearch(provider: "alpha", detailsURL: "u/show", data: "ep-3")
            XCTAssertNil(take(provider, url: url, data))
            XCTAssertNil(take("ep-3"), "two searches never run for one play")
            await settle { stopped == ["ep-3"] }
        }
    }

    func testThePlayerFindsItUnderThePagesOwnAddress() {
        let token = warmup.startSearch(provider: "Alpha", detailsURL: "http://one.test/show", data: "ep-3")
        warmup.pageLoaded(nil, details: DetailsDto(provider: "x", url: "x", name: "x", type: "Movie"))
        warmup.pageLoaded(token, details: DetailsDto(provider: "Alpha", providerId: "alpha", url: "https://two.test/show", name: "Show", type: "TvSeries"))
        let feed = take(url: "https://two.test/show", "ep-3")
        XCTAssertNotNil(feed)
        feed?.cancel()
    }

    func testAPressThatPlaysNothingEndsItsOwnSearchOnly() async {
        let first = warmup.startSearch(provider: "alpha", detailsURL: "u/show", data: "ep-3")
        let second = warmup.startSearch(provider: "alpha", detailsURL: "u/show", data: "ep-4")
        await settle { stopped == ["ep-3"] }
        warmup.end(first)
        warmup.end(nil)
        XCTAssertEqual(stopped, ["ep-3"], "the newer press goes on")
        warmup.end(second)
        await settle { stopped == ["ep-3", "ep-4"] }
        XCTAssertNil(take("ep-4"))
    }

    func testALockStopsItAndWithoutDataNothingIsAsked() async {
        XCTAssertNil(warmup.startSearch(provider: "alpha", detailsURL: "u/show", data: nil))
        XCTAssertNil(warmup.startSearch(provider: "alpha", detailsURL: "u/show", data: ""))
        XCTAssertTrue(searches.isEmpty)
        _ = warmup.startSearch(provider: "alpha", detailsURL: "u/show", data: "ep-3")
        warmup.reset()
        await settle { stopped == ["ep-3"] }
        XCTAssertNil(take("ep-3"))
    }
}
