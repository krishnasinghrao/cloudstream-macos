import XCTest
@testable import CloudStream

/// Every start records where its time goes, from the play request
/// to the first frame, as offsets only.
@MainActor
final class StartTimelineTests: XCTestCase {
    private var savedPriority: [String] = []

    override func setUp() async throws {
        savedPriority = UserPreferences.shared.sourcePriority
        UserPreferences.shared.sourcePriority = []
    }

    override func tearDown() async throws {
        UserPreferences.shared.sourcePriority = savedPriority
    }

    private func episode(_ n: Int) -> EpisodeDto {
        EpisodeDto(data: "timeline-ep-\(n)", name: "Ep \(n)", season: 1, episode: n, posterUrl: nil, description: nil, score: nil,
                   date: nil, runTimeMinutes: 24, audio: nil)
    }

    private func series() -> DetailsDto {
        DetailsDto(provider: "timeline-test", url: "u/timeline", name: "Timeline", type: "TvSeries", posterUrl: nil,
                   backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [],
                   contentRating: nil, comingSoon: false, episodes: [episode(1), episode(2), episode(3)], movieData: nil)
    }

    private func link(_ name: String, quality: Int = 1080) -> StreamLinkDto {
        StreamLinkDto(url: "https://cdn.example/\(name).mp4", name: name, source: "src-\(name)", quality: quality, type: "video")
    }

    private func settle(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "player fixture did not reach the expected state")
    }

    func testAStageKeepsItsFirstTimeAndMissingStagesAreLeftOut() {
        let start = ContinuousClock.now
        var timeline = StartTimeline(path: .resolved, requestedAt: start)
        timeline.mark(.firstLink, at: start.advanced(by: .milliseconds(1200)))
        timeline.mark(.firstLink, at: start.advanced(by: .milliseconds(5000)))
        timeline.linksAtLoad = 2
        let fields = timeline.fields
        XCTAssertEqual(fields["first_link_ms"], "1200", "the first arrival counts")
        XCTAssertNil(fields["preferred_ms"], "a stage that did not happen is left out")
        XCTAssertEqual(fields["path"], "resolved")
        XCTAssertEqual(fields["links"], "2")
        XCTAssertEqual(Set(fields.keys), ["path", "links", "challenges", "mirror", "first_link_ms"],
                       "counts and timings only")
    }

    func testAResolvedStartRecordsEveryStageInOrder() async {
        UserPreferences.shared.sourcePriority = ["src-wanted"]
        let vm = PlayerViewModel()
        defer { vm.close() }
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        vm.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
        let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        defer { play.cancel() }
        await settle { feed != nil }
        func send(_ link: StreamLinkDto) { feed?.yield(LinksStreamEventDto(type: "link", link: link, subtitle: nil, error: nil)) }
        // Good enough to show at once: a poorer one's picture waits for better links.
        send(link("other", quality: 1080))
        await settle { vm.session != nil }
        try? await Task.sleep(for: .milliseconds(20))
        send(link("wanted", quality: 1080))
        await settle { vm.session?.links.count == 2 }
        vm.handleStreamStarted()
        vm.handleStreamOpened()
        vm.handlePlaybackRestart()

        let timeline = try? XCTUnwrap(vm.lastStartTimeline)
        XCTAssertEqual(timeline?.path, .resolved)
        // mpv's start-file can come before or after the preferred source
        // arrives (in the hosted test run it came first), so the preferred
        // link is checked on its own rather than in the sequence.
        let order: [StartTimeline.Stage] = [.linksRequested, .firstLink, .loadIssued, .streamStarted, .streamOpened, .firstFrame]
        let offsets = order.compactMap { timeline?.offset($0) }
        XCTAssertEqual(offsets.count, order.count, "every stage recorded: \(timeline?.fields ?? [:])")
        XCTAssertEqual(offsets, offsets.sorted(), "stages in the order they happened")
        XCTAssertLessThanOrEqual(timeline?.offset(.preferredLink) ?? .seconds(60), timeline?.offset(.streamOpened) ?? .zero,
                                 "the preferred source arrived before the stream opened")
        XCTAssertGreaterThanOrEqual(timeline?.offset(.preferredLink) ?? .zero,
                                    (timeline?.offset(.firstLink) ?? .zero) + .milliseconds(20),
                                    "the preferred source arrived after the first link")
        XCTAssertEqual(timeline?.linksAtLoad, 1, "playback started on the first link")
        XCTAssertEqual(timeline?.mirror, 1)
    }

    func testAPreparedEpisodeIsTimedAsPrepared() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.linksStream = { _, _ in AsyncThrowingStream { _ in } }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")], persistsProgress: false)
        vm.handlePlaybackRestart()
        XCTAssertNil(vm.lastStartTimeline, "links handed in directly are not a timed start")
        vm.prepareNextEpisode(data: episode(2).data, links: [link("next")])
        vm.playNextEpisode()
        await settle { vm.session?.episode == self.episode(2) }
        vm.handlePlaybackRestart()
        XCTAssertEqual(vm.lastStartTimeline?.path, .prepared)
        XCTAssertNotNil(vm.lastStartTimeline?.offset(.firstLink))
        XCTAssertNil(vm.lastStartTimeline?.offset(.linksRequested), "nothing was requested")
    }

    func testAStartClosedBeforeItsFirstFrameIsNotLogged() async {
        let vm = PlayerViewModel()
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        vm.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
        let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        await settle { feed != nil }
        feed?.yield(LinksStreamEventDto(type: "link", link: link("a"), subtitle: nil, error: nil))
        await settle { vm.session != nil }
        vm.close()
        play.cancel()
        vm.handlePlaybackRestart()
        XCTAssertNil(vm.lastStartTimeline)
    }

    func testAStartClosedBeforeItsFirstFrameIsLoggedAsClosedOnce() async {
        let vm = PlayerViewModel()
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        vm.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
        let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        await settle { feed != nil }
        feed?.yield(LinksStreamEventDto(type: "link", link: link("a"), subtitle: nil, error: nil))
        await settle { vm.session != nil }
        vm.close()
        play.cancel()

        let ended = try? XCTUnwrap(vm.lastEndedStart)
        XCTAssertEqual(ended?.outcome, "closed")
        XCTAssertEqual(ended?.fields["path"], "resolved")
        XCTAssertNotNil(ended?.fields["links_ms"], "the stages it reached are kept")
        XCTAssertNil(ended?.fields["frame_ms"], "it never showed a frame")
        XCTAssertNotNil(ended?.fields["ms"].flatMap(Int.init), "how long it ran before it ended")
        XCTAssertEqual(ended?.fields["mirror"], "1")
        XCTAssertNil(ended?.fields["retried"])
    }

    func testAFailedStartIsLoggedAsFailedAndNotAgainWhenClosed() async {
        let vm = PlayerViewModel()
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        vm.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
        let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        await settle { feed != nil }
        feed?.yield(LinksStreamEventDto(type: "error", link: nil, subtitle: nil, error: "nothing found"))
        await settle { vm.phase == .failed }
        XCTAssertEqual(vm.lastEndedStart?.outcome, "failed")
        XCTAssertNil(vm.lastEndedStart?.fields["load_ms"], "no stream was handed to the player")
        vm.close()
        play.cancel()
        XCTAssertEqual(vm.lastEndedStart?.outcome, "failed", "one start, logged once")
    }

    func testAPlayThatReplacesAStartBeforeItsFrameLogsTheOldOneAsReplaced() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var feeds = 0
        vm.linksStream = { _, _ in feeds += 1; return AsyncThrowingStream { _ in } }
        let first = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        await settle { feeds == 1 }
        let second = Task { await vm.play(details: self.series(), episode: self.episode(2), preferences: .shared) }
        await settle { feeds == 2 }
        XCTAssertEqual(vm.lastEndedStart?.outcome, "replaced")
        first.cancel()
        second.cancel()
    }

    func testAPlayAfterAFailureIsMarkedRetriedAtItsFirstFrame() {
        var timeline = StartTimeline(path: .resolved)
        XCTAssertNil(timeline.fields["retried"])
        timeline.ended = true
        XCTAssertEqual(timeline.fields["retried"], "1")
    }

    func testChallengesAreClassedByWhetherTheHostPassedBeforeNeverByName() {
        XCTAssertEqual(WebViewSolverService.hostClass("a.example", passed: []), "new")
        XCTAssertEqual(WebViewSolverService.hostClass("a.example", passed: ["a.example"]), "passed_before")
    }
}
