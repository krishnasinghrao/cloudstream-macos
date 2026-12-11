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
    }

    override func tearDown() async throws {
        warmup.reset()
        (warmup.linger, warmup.warmWorker, warmup.pinWorker, warmup.unpinWorker) = saved
    }

    private func show(_ provider: String, url: String = "u/show") -> DetailsDto {
        DetailsDto(provider: provider, url: url, name: "Show", type: "TvSeries", posterUrl: nil, backgroundPosterUrl: nil,
                   logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
                   comingSoon: false, episodes: [], movieData: nil)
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
}
