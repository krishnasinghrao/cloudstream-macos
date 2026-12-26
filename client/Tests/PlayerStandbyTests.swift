import XCTest
@testable import CloudStream

/// Room for a second player, without one: what the model asks for, and the
/// second one's reports.
@MainActor
final class FakeStage: PlayerStage {
    weak var player: PlayerViewModel?
    let first = FakeTransport()
    private(set) var second: FakeTransport?
    var requests: [StreamLoadRequest] = []
    var drops = 0
    var takeovers = 0

    init(_ player: PlayerViewModel) {
        self.player = player
        player.stage = self
        player.videoView = first
    }

    func prepareStandby(_ request: StreamLoadRequest) -> (any PlayerTransport)? {
        requests.append(request)
        second = FakeTransport()
        return second
    }

    func dropStandby() {
        drops += 1
        second = nil
    }

    /// Kept, since the model holds the playing one weakly.
    private var playing: FakeTransport?

    func bringStandbyForward(for request: StreamLoadRequest, telling reports: [PlayerReport]) {
        takeovers += 1
        playing = second
        second = nil
        player?.videoView = playing
        for report in reports {
            switch report {
            case .opened: player?.handleStreamOpened()
            case .restarted: player?.handlePlaybackRestart()
            case .qualities(let ladder, let quality, let rate): player?.handleQualities(ladder, playing: quality, rate: rate)
            case .property("time-pos", let value): player?.handleProgress(elapsed: value.doubleValue ?? 0, duration: 1440)
            default: break
            }
        }
    }

    /// The second player shows its first picture.
    func showSecond() {
        player?.handleStandby(.opened)
        player?.handleStandby(.restarted)
    }
}

/// Sources that change without a gap: a second one gets ready behind the
/// first and takes over (docs/adr/0032-standby-player.md).
@MainActor
final class PlayerStandbyTests: XCTestCase {
    private var savedAction = StallAction.switchAutomatically
    private var savedLearning = true

    override func setUp() async throws {
        savedAction = UserPreferences.shared.stallAction
        savedLearning = UserPreferences.shared.learnSourceRanking
        UserPreferences.shared.stallAction = .switchAutomatically
        UserPreferences.shared.learnSourceRanking = false
    }

    override func tearDown() async throws {
        UserPreferences.shared.stallAction = savedAction
        UserPreferences.shared.learnSourceRanking = savedLearning
    }

    private let episode = EpisodeDto(data: "standby-1", name: "One", season: 1, episode: 1, posterUrl: nil, description: nil, score: nil, date: nil,
                                     runTimeMinutes: 24, audio: nil)

    private func series() -> DetailsDto {
        DetailsDto(provider: "standby-test", url: "u/standby", name: "Standby", type: "TvSeries", posterUrl: nil, backgroundPosterUrl: nil,
                   logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
                   comingSoon: false, episodes: [episode], movieData: nil)
    }

    private func link(_ name: String, quality: Int = 1080) -> StreamLinkDto {
        StreamLinkDto(url: "https://\(name).example/v.mp4", name: name, source: "src-\(name)", quality: quality, type: "VIDEO")
    }

    private func start(_ links: [StreamLinkDto], companionAfter: Duration = .milliseconds(30), persists: Bool = false) -> (PlayerViewModel, FakeStage) {
        let vm = PlayerViewModel()
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.connectionSpeed = ConnectionSpeed()
        vm.giveUp.companionAfter = companionAfter
        vm.playResolved(details: series(), episode: episode, links: links, persistsProgress: persists)
        return (vm, FakeStage(vm))
    }

    private func settle(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<300 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("it never came to that")
    }

    // MARK: At the start

    func testASilentSourceGetsCompanyAndTheFirstPicturePlays() async {
        let (vm, stage) = start([link("a"), link("low", quality: 480), link("b")])
        defer { vm.close() }
        let first = vm.loadRequest?.id
        await settle { stage.requests.count == 1 }
        XCTAssertEqual(stage.requests[0].url, link("b").url, "the same quality first")
        XCTAssertTrue(stage.requests[0].loading.standsBy)
        XCTAssertFalse(stage.requests[0].loading.startsExactly)
        XCTAssertEqual(vm.loadRequest?.id, first, "the first one goes on")

        stage.showSecond()
        XCTAssertEqual(stage.takeovers, 1)
        XCTAssertEqual(vm.activeLink?.name, "b")
        XCTAssertEqual(vm.phase, .ready)
        XCTAssertEqual(vm.loadRequest?.id, stage.requests[0].id)
        XCTAssertEqual((vm.videoView as? FakeTransport)?.playing, true, "it was paused behind the first one")
        XCTAssertEqual(vm.session?.links.map(\.name), ["a", "b", "low"], "what ranks between them is still untried")
        XCTAssertNil(vm.notice)
    }

    func testAFirstSourceThatShowsItsPictureKeepsPlaying() async {
        let (vm, stage) = start([link("a"), link("b")])
        defer { vm.close() }
        await settle { stage.requests.count == 1 }
        vm.handleStreamOpened()
        vm.handlePlaybackRestart()
        XCTAssertNil(vm.standby)
        XCTAssertEqual(stage.drops, 1)
        XCTAssertEqual(vm.activeLink?.name, "a")
    }

    func testAnOpenedSourceGetsNoCompany() async {
        let (vm, stage) = start([link("a"), link("b")])
        defer { vm.close() }
        vm.handleStreamOpened()
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(stage.requests.isEmpty)
    }

    func testASourceWhoseDataIsOnItsWayIsLeftAlone() async {
        let (vm, stage) = start([link("a"), link("b")], companionAfter: .milliseconds(60))
        defer { vm.close() }
        stage.first.receivedBytes = 3 << 20
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(stage.requests.isEmpty)
    }

    func testAnotherQualityWaitsUntilTheFirstSourceIsGivenUp() async {
        let (vm, stage) = start([link("a"), link("low", quality: 480)])
        defer { vm.close() }
        await settle { stage.requests.count == 1 }
        stage.showSecond()
        XCTAssertEqual(vm.activeLink?.name, "a", "a slow start in the right quality is better")
        vm.handlePlaybackError(reason: "silent_source")
        XCTAssertEqual(vm.activeLink?.name, "low")
        XCTAssertEqual(vm.phase, .ready, "at once: it was ready")
    }

    func testAHostThatNeverAnsweredGivesWaySooner() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.giveUp.companionAfter = .milliseconds(20)
        vm.giveUp.unansweredSource = .milliseconds(120)
        vm.playResolved(details: series(), episode: episode, links: [link("a"), link("low", quality: 480)], persistsProgress: false)
        let stage = FakeStage(vm)
        stage.first.hasAnswered = false
        await settle { stage.requests.count == 1 }
        stage.showSecond()
        XCTAssertEqual(vm.activeLink?.name, "a")
        await settle { vm.activeLink?.name == "low" }
    }

    func testASourcePickedByHandGetsNoCompany() async {
        let (vm, stage) = start([link("a"), link("b"), link("c")], companionAfter: .milliseconds(40))
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.selectMirror(1)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(stage.requests.isEmpty)
        XCTAssertEqual(vm.activeLink?.name, "b")
    }

    func testAFailedFirstSourceHandsOverToTheOneOnItsWay() async {
        let (vm, stage) = start([link("a"), link("b"), link("c")])
        defer { vm.close() }
        await settle { stage.requests.count == 1 }
        let second = stage.requests[0].id
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(vm.loadRequest?.id, second, "it goes on loading, nothing starts over")
        XCTAssertEqual(vm.phase, .loading)
        XCTAssertNil(vm.standby)
    }

    func testACompanionThatFailsIsReplacedAFewTimesAtMost() async {
        let (vm, stage) = start(["a", "b", "c", "d", "e", "f"].map { link($0) })
        defer { vm.close() }
        await settle { stage.requests.count == 1 }
        for _ in 0..<5 { vm.handleStandby(.failed("loading_failed/http_404")) }
        XCTAssertEqual(stage.requests.map(\.url), ["b", "c", "d"].map { link($0).url })
        XCTAssertEqual(vm.activeLink?.name, "a")
    }

    func testABusySiteIsWaitedForAsLongAsItAsksWhileAnotherOneLoads() async {
        let (vm, stage) = start([link("a"), link("b")], companionAfter: .seconds(60))
        defer { vm.close() }
        vm.rateLimitRetryDelay = .milliseconds(10)
        vm.silentSourceDeadline = .milliseconds(100)
        stage.first.askedToWait = .milliseconds(300)
        let first = vm.loadRequest?.id
        vm.handlePlaybackError(reason: "loading_failed/http_429")
        XCTAssertEqual(stage.requests.count, 1, "another host at once")
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(vm.loadRequest?.id, first, "not before the time it asked for")
        await settle { vm.loadRequest?.id != first }
        XCTAssertEqual(vm.activeLink?.name, "a", "the same link again")
        XCTAssertNotNil(vm.standby, "and the other one goes on")
        stage.showSecond()
        XCTAssertEqual(vm.activeLink?.name, "b")
    }

    /// A link found ahead of time that the site now refuses: the same source
    /// plays as soon as it is found again, not after the whole search.
    func testARefusedLinkFoundAheadIsAskedForAgainAndPlaysAsSoonAsItComes() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        let two = EpisodeDto(data: "standby-2", name: "Two", season: 1, episode: 2, posterUrl: nil, description: nil, score: nil, date: nil, runTimeMinutes: 24, audio: nil)
        let show = DetailsDto(provider: "standby-test", url: "u/standby-refused", name: "S", type: "TvSeries", posterUrl: nil, backgroundPosterUrl: nil,
                              logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
                              comingSoon: false, episodes: [episode, two], movieData: nil)
        let again = StreamLinkDto(url: "https://next.example/fresh.mp4", name: "next", source: "src-next", quality: 1080, type: "VIDEO")
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        vm.linksStream = { _, _ in AsyncThrowingStream { _ in } }
        vm.freshLinksStream = { _, _, _ in AsyncThrowingStream { feed = $0 } }
        func event(_ link: StreamLinkDto) -> LinksStreamEventDto { LinksStreamEventDto(type: "link", link: link, subtitle: nil, error: nil) }
        vm.playResolved(details: show, episode: episode, links: [link("a")], persistsProgress: true)
        vm.handlePlaybackRestart()
        vm.prepareNextEpisode(data: two.data, links: [link("next"), link("other")])
        vm.playNextEpisode()
        await settle { vm.session?.episode == two && vm.phase == .loading }
        vm.handlePlaybackError(reason: "loading_failed/http_403")
        await settle { feed != nil }
        feed?.yield(event(link("elsewhere")))
        feed?.yield(event(again))
        await settle { vm.activeLink?.url == again.url }
        XCTAssertEqual(vm.phase, .loading, "while the search still runs")
        feed?.yield(event(link("late")))
        await settle { vm.session?.links.contains(self.link("late")) == true }
        feed?.finish()
        XCTAssertEqual(vm.activeLink?.url, again.url)
    }

    // MARK: While playing

    private func startStarving(_ links: [StreamLinkDto], prepare: Duration = .milliseconds(30), long: Duration = .milliseconds(200)) -> (PlayerViewModel, FakeStage) {
        let (vm, stage) = start(links, companionAfter: .seconds(60))
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 300, duration: 1440)
        vm.starvationPolicy = .init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: long, prepareTotal: .seconds(60), prepareLong: prepare)
        return (vm, stage)
    }

    func testAStarvedSourceIsLeftForOneThatIsReadyAtTheSamePlace() async {
        let (vm, stage) = startStarving([link("a"), link("b")])
        defer { vm.close() }
        vm.handleBuffering(true)
        await settle { stage.requests.count == 1 }
        XCTAssertEqual(stage.requests[0].startAt, 300)
        XCTAssertTrue(stage.requests[0].loading.startsExactly)
        XCTAssertEqual(vm.activeLink?.name, "a", "it only gets ready")
        stage.showSecond()
        XCTAssertEqual(vm.activeLink?.name, "a", "not before the limits")
        await settle { vm.activeLink?.name == "b" }
        XCTAssertEqual(stage.requests.count, 1)
        XCTAssertEqual(vm.phase, .ready, "without a new start")
        XCTAssertEqual(vm.loadRequest?.startAt, 300)
        XCTAssertNil(vm.notice, "the switch is silent")
        XCTAssertNil(vm.untriedLinkIndex, "the starved source counts as failed")
    }

    func testAProvenFasterSourceNeedNotWaitForTheLimits() async {
        let (vm, stage) = startStarving([link("a"), link("b")], long: .seconds(60))
        defer { vm.close() }
        vm.handleBuffering(true)
        await settle { stage.requests.count == 1 }
        stage.showSecond()
        vm.handleStandby(.property("demuxer-cache-state", .ranges([PlaybackRange(start: 300, end: 303)])))
        XCTAssertEqual(vm.activeLink?.name, "a", "three seconds prove little")
        vm.handleStandby(.property("demuxer-cache-state", .ranges([PlaybackRange(start: 300, end: 308)])))
        XCTAssertEqual(vm.activeLink?.name, "b")
    }

    func testASourceThatRecoversKeepsPlaying() async {
        let (vm, stage) = startStarving([link("a"), link("b")], long: .seconds(60))
        defer { vm.close() }
        vm.handleBuffering(true)
        await settle { stage.requests.count == 1 }
        vm.handleBuffering(false)
        vm.handleSeekableRanges([PlaybackRange(start: 290, end: 315)])
        XCTAssertNil(vm.standby)
        XCTAssertEqual(vm.activeLink?.name, "a")
    }

    func testDoNothingGetsNoOtherSourceReady() async {
        UserPreferences.shared.stallAction = .never
        let (vm, stage) = startStarving([link("a"), link("b")])
        defer { vm.close() }
        vm.handleBuffering(true)
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(stage.requests.isEmpty)
        XCTAssertEqual(vm.activeLink?.name, "a")
    }

    func testAJumpMakesWhatGotReadyUseless() async {
        let (vm, stage) = startStarving([link("a"), link("b")], long: .seconds(60))
        defer { vm.close() }
        vm.handleBuffering(true)
        await settle { stage.requests.count == 1 }
        vm.seek(to: 900)
        XCTAssertNil(vm.standby)
        XCTAssertEqual(stage.drops, 1)
    }

    // MARK: Qualities

    private let ladder = HLSLadder(playlist: """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=1900000,RESOLUTION=640x360
        low.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080
        high.m3u8
        """, from: URL(string: "https://h.example/master.m3u8")!)!

    private func startStream(playing: Int) -> (PlayerViewModel, FakeStage) {
        let stream = StreamLinkDto(url: "https://h.example/master.m3u8", name: "h", source: "src-h", quality: 1080, type: "M3U8")
        let (vm, stage) = start([stream, link("other")], companionAfter: .seconds(60))
        vm.rateSampling = .init(busyFor: .zero, span: .zero)
        vm.handleQualities(ladder, playing: playing, rate: nil)
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 100, duration: 1440)
        return (vm, stage)
    }

    func testAStreamGoesDownAQualityBeforeItRunsDry() async {
        let (vm, stage) = startStream(playing: 8_000_000)
        defer { vm.close() }
        vm.handleSeekableRanges([PlaybackRange(start: 90, end: 108)])
        vm.handleCacheIdle(false)
        XCTAssertEqual(vm.streamQualities.map(\.label), ["1080p", "360p"])
        // A change shows in the numbers only after five seconds.
        try? await Task.sleep(for: .seconds(5.1))
        vm.handleCacheSpeed(400_000)
        XCTAssertEqual(stage.requests.count, 1)
        XCTAssertEqual(stage.requests[0].loading.hls?.wanted, 1_900_000)
        XCTAssertEqual(stage.requests[0].url, vm.loadRequest?.url, "the same stream")
        XCTAssertEqual(stage.requests[0].startAt ?? 0, 104.8, accuracy: 0.5, "a little ahead, within what is in hand")
        XCTAssertEqual(stage.first.bufferPlans.last, .resting, "the line belongs to the new quality")
    }

    func testAQualityPickedByHandStays() async {
        let (vm, stage) = startStream(playing: 8_000_000)
        defer { vm.close() }
        vm.selectQuality(1_900_000)
        XCTAssertEqual(stage.requests.last?.loading.hls?.wanted, 1_900_000)
        vm.handleStandby(.qualities(ladder, playing: 1_900_000, rate: nil))
        vm.setPlaying(false)
        vm.handleProgress(elapsed: 100, duration: 1440)
        XCTAssertEqual(vm.pickedQuality, 1_900_000)
        vm.selectQuality(nil)
        XCTAssertNil(vm.pickedQuality)
        XCTAssertNil(vm.standby, "what got ready for the pick isn't needed")
    }

    // MARK: Meeting at one place

    private func source(at position: Double, _ purpose: StandbySource.Purpose = .rescue) -> StandbySource {
        let request = StreamLoadRequest(id: 1, resource: try! .remote("https://b.example/v.mp4"), headers: [:], subtitles: [], audioTracks: [], startAt: position)
        return StandbySource(request: request, link: link("b"), purpose: purpose)
    }

    func testTheSecondPictureComesToThePlaceOfTheFirst() {
        XCTAssertEqual(source(at: 100).meet(at: 100.1, isMoving: true, speed: 1), .takeOver)
        XCTAssertEqual(source(at: 104).meet(at: 100, isMoving: true, speed: 2), .wait(2))
        XCTAssertEqual(source(at: 100).meet(at: 103, isMoving: true, speed: 1), .jump(to: 104))
        XCTAssertEqual(source(at: 100).meet(at: 100.4, isMoving: false, speed: 1), .takeOver)
        XCTAssertEqual(source(at: 104).meet(at: 100, isMoving: false, speed: 1), .jump(to: 100), "nothing is left out")
        let (rescue, quality) = (source(at: 0), source(at: 0, .quality(1)))
        for _ in 0..<StandbySource.mostJumps {
            rescue.jump(to: 0)
            quality.jump(to: 0)
        }
        XCTAssertEqual(rescue.meet(at: 50, isMoving: true, speed: 1), .takeOver, "better than standing still")
        XCTAssertEqual(quality.meet(at: 50, isMoving: true, speed: 1), .giveUp)
    }

    func testWhatTheSecondPlayerSaidIsToldInOrder() {
        var log = PlayerReportLog()
        for report: PlayerReport in [.property("duration", .double(60)), .restarted, .property("pause", .flag(1)), .property("duration", .double(61)), .opened, .started] {
            log.add(report)
        }
        let told = log.replay.map { report -> String in
            switch report {
            case .started: "started"
            case .opened: "opened"
            case .restarted: "restarted"
            case .property(let name, let value): "\(name) \(value.doubleValue ?? -1)"
            default: "other"
            }
        }
        XCTAssertEqual(told, ["started", "opened", "duration 61.0", "restarted"], "the newest value, and never its own pause")
    }
}
