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
/// first and takes over (docs/adr/0033-standby-player.md).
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
        vm.showWindow = { _, _ in }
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

    /// A stream in pieces, given 40 ms like any source and 600 when it is on
    /// its way.
    private func startStream(_ stream: StreamLinkDto, answered: Bool?) -> (PlayerViewModel, FakeStage) {
        let vm = PlayerViewModel()
        vm.showWindow = { _, _ in }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.giveUp.companionAfter = .milliseconds(20)
        vm.giveUp.companionAfterData = .milliseconds(400)
        vm.giveUp.silentSource = .milliseconds(40)
        vm.giveUp.silentStream = .milliseconds(600)
        vm.playResolved(details: series(), episode: episode, links: [stream, link("b")], persistsProgress: false)
        let stage = FakeStage(vm)
        stage.first.hasAnswered = answered
        return (vm, stage)
    }

    func testAStreamOnItsWayIsNeitherLeftNorGivenCompanySoon() async {
        for (type, address, answered) in [("DASH", "manifest", nil), ("VIDEO", "index.mpd", nil), ("M3U8", "index.m3u8", true)] as [(String, String, Bool?)] {
            let stream = StreamLinkDto(url: "https://a.example/\(address)", name: "a", source: "src-a", quality: 1080, type: type)
            let (vm, stage) = startStream(stream, answered: answered)
            try? await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(vm.activeLink?.name, "a", type)
            XCTAssertTrue(stage.requests.isEmpty, "\(type): a second load would only slow it down")
            await settle { stage.requests.count == 1 }
            XCTAssertEqual(vm.activeLink?.name, "a", type)
            await settle { vm.activeLink?.name == "b" }
            vm.close()
        }
    }

    func testAStreamWhoseHostNeverAnsweredIsLeftAsSoonAsAFile() async {
        let stream = StreamLinkDto(url: "https://a.example/index.m3u8", name: "a", source: "src-a", quality: 1080, type: "M3U8")
        let (vm, _) = startStream(stream, answered: false)
        defer { vm.close() }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(vm.activeLink?.name, "b")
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
        vm.showWindow = { _, _ in }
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

    /// Leaving a source that shows nothing used to leave no trace in the log.
    func testASourceTheUserLeftBeforeItsPictureIsLogged() {
        let (vm, stage) = start([link("a"), link("b")], companionAfter: .seconds(60))
        defer { vm.close() }
        stage.first.complaints = "http: HTTP error 403 Forbidden"
        vm.handleStreamOpened()
        vm.selectMirror(1)
        XCTAssertEqual(vm.lastLoadNote?.event, "player.left_waiting")
        XCTAssertEqual(vm.lastLoadNote?.fields["mirror"], "1")
        XCTAssertEqual(vm.lastLoadNote?.fields["opened"], "1")
        XCTAssertEqual(vm.lastLoadNote?.fields["kind"], "file")
        XCTAssertEqual(vm.lastLoadNote?.fields["said"], "http: HTTP error 403 Forbidden")
        vm.handlePlaybackRestart()
        XCTAssertEqual(vm.lastLoadNote?.event, "player.shown")
        XCTAssertEqual(vm.lastLoadNote?.fields["mirror"], "2")
        XCTAssertNotNil(vm.lastLoadNote?.fields["ms"].flatMap(Int.init))
    }

    func testASourceLeftForAnotherTitleIsLogged() async {
        let (vm, _) = start([link("a")])
        defer { vm.close() }
        await vm.play(details: series(), episode: episode, preferences: .shared, localMediaURL: URL(fileURLWithPath: "/tmp/no-such-video.mp4"))
        XCTAssertEqual(vm.lastLoadNote?.event, "player.left_waiting")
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
        vm.showWindow = { _, _ in }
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

    /// Another source would take from the same line.
    func testNothingLoadsBesideASourceThatStillSends() async {
        for (name, playing, sent, elsewhere, expected) in [
            ("three quarters of what it plays", 4_000_000, 375_000, 5_000_000, 0),
            ("a tenth, and others were fast", 4_000_000, 50_000, 5_000_000, 1),
            ("a tenth, and nothing here was faster", 4_000_000, 50_000, 100_000, 0),
        ] as [(String, Double, Double, Double, Int)] {
            let (vm, stage) = startStarving([link("a"), link("b")], long: .seconds(60))
            vm.connectionSpeed.record(host: "elsewhere.example", bytesPerSecond: elsewhere)
            vm.handleBitrate("video-bitrate", playing)
            vm.handleCacheSpeed(sent)
            vm.handleBuffering(true)
            try? await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(stage.requests.count, expected, name)
            vm.close()
        }
    }

    func testASourceThatDidNotGetReadyInTimeIsNotLoadedAgain() async {
        let (vm, stage) = startStarving([link("a"), link("b"), link("c")], long: .seconds(60))
        defer { vm.close() }
        vm.handleBuffering(true)
        await settle { stage.requests.count == 1 }
        vm.handleStandby(.engineFailed("no_second_player"))
        XCTAssertNil(vm.standby)
        vm.handleBuffering(false)
        vm.handleBuffering(true)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(stage.requests.count, 1)
        XCTAssertEqual(vm.activeLink?.name, "a")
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

    /// A host that stops sending: the player still says its last speed.
    func testAnotherSourceGetsReadyBeforeADeadOneRunsDry() async {
        let (vm, stage) = startStarving([link("a"), link("b")], prepare: .seconds(60), long: .seconds(60))
        defer { vm.close() }
        vm.handleBitrate("video-bitrate", 4_000_000)
        vm.handleCacheSpeed(3_000_000)
        vm.handleSeekableRanges([PlaybackRange(start: 290, end: 308)])
        vm.handleCacheEnd(309.4)
        vm.handleProgress(elapsed: 300.5, duration: 1440)
        XCTAssertTrue(stage.requests.isEmpty, "it loads faster than it plays")
        try? await Task.sleep(for: .seconds(3.1))
        vm.handleCacheEnd(309.4)
        vm.handleProgress(elapsed: 303.5, duration: 1440)
        XCTAssertEqual(stage.requests.count, 1)
        XCTAssertEqual(stage.requests.first?.startAt, 308, "where the first one will stop")
        stage.showSecond()
        vm.handleStandby(.property("demuxer-cache-state", .ranges([PlaybackRange(start: 308, end: 330)])))
        XCTAssertEqual(vm.activeLink?.name, "a", "there is still video in hand")
        vm.handleProgress(elapsed: 307.9, duration: 1440)
        vm.handleBuffering(true)
        XCTAssertEqual(vm.activeLink?.name, "b", "at once")
    }

    /// The part a jump can reach ends at a keyframe and may stand still for
    /// ten seconds while the video loads well.
    func testAHostThatSendsIsNotTakenForADeadOne() {
        let start = ContinuousClock.now
        var pace = DownloadPace()
        pace.noteIdle(false, now: start)
        pace.noteSpeed(1_000_000, now: start)
        for second in 0..<8 { pace.noteCacheEnd(300 + Double(second), now: start + .seconds(second)) }
        XCTAssertEqual(pace.averageRate(now: start + .seconds(9)) ?? 0, 1_000_000, accuracy: 1)
        XCTAssertEqual(pace.averageRate(now: start + .seconds(11)), 0)
        // After a jump, and after a rest, the wait starts over.
        pace.noteJump(now: start + .seconds(11))
        XCTAssertNotEqual(pace.averageRate(now: start + .seconds(13)), 0)
        pace.noteIdle(true, now: start + .seconds(12))
        XCTAssertNotEqual(pace.averageRate(now: start + .seconds(60)), 0, "a full buffer rests")
        pace.noteIdle(false, now: start + .seconds(60))
        XCTAssertNotEqual(pace.averageRate(now: start + .seconds(62)), 0)
        XCTAssertEqual(pace.averageRate(now: start + .seconds(64)), 0)
    }

    func testDoNothingChosenMeanwhileKeepsTheSource() async {
        let (vm, stage) = startStarving([link("a"), link("b")])
        defer { vm.close() }
        vm.handleBuffering(true)
        await settle { stage.requests.count == 1 }
        UserPreferences.shared.stallAction = .never
        stage.showSecond()
        XCTAssertNil(vm.standby)
        XCTAssertEqual(vm.activeLink?.name, "a")
    }

    /// A short notice in the video's place, or one that is over at once.
    func testASourceThatEndsWhileItGetsReadyIsNone() async {
        let (vm, stage) = startStarving([link("a"), link("b"), link("c")], long: .seconds(60))
        defer { vm.close() }
        vm.handleBuffering(true)
        await settle { stage.requests.count == 1 }
        vm.handleStandby(.property("duration", .double(12)))
        XCTAssertNil(vm.standby)
        vm.handleBuffering(false)
        vm.handleBuffering(true)
        await settle { stage.requests.count == 2 }
        XCTAssertEqual(stage.requests[1].url, link("c").url)
        vm.handleStandby(.endOfFile)
        XCTAssertNil(vm.standby)
        XCTAssertEqual(vm.elapsed, 300)
    }

    func testATrailerEndsWhatGotReady() async {
        let (vm, stage) = startStarving([link("a"), link("b")])
        defer { vm.close() }
        vm.handleBuffering(true)
        await settle { stage.requests.count == 1 }
        vm.extractTrailer = { _, _ in throw CancellationError() }
        await vm.playTrailer(TrailerDto(url: "https://trailer.example/watch", referer: nil, raw: false, headers: [:]), for: series())
        XCTAssertNil(vm.standby)
        XCTAssertEqual(stage.takeovers, 0)
    }

    // MARK: What the user set meanwhile

    func testVolumeAndSpeedSetWhileASourceGetsReadyApplyToIt() async {
        let (vm, stage) = startStarving([link("a"), link("b")], long: .seconds(60))
        let volume = vm.volume
        defer {
            vm.setVolume(volume)
            vm.close()
        }
        vm.handleBuffering(true)
        await settle { stage.requests.count == 1 }
        vm.setVolume(35)
        vm.setMuted(true)
        vm.setSpeed(1.5)
        vm.setAspectRatio("4:3")
        stage.showSecond()
        vm.handleStandby(.property("demuxer-cache-state", .ranges([PlaybackRange(start: 300, end: 330)])))
        let playing = vm.videoView as? FakeTransport
        XCTAssertEqual(stage.takeovers, 1)
        XCTAssertEqual(playing?.volumes.last, 35)
        XCTAssertEqual(playing?.mutes.last, true)
        XCTAssertEqual(playing?.speeds.last, 1.5)
        XCTAssertEqual(playing?.aspectRatios.last, "4:3")
    }

    func testSubtitlesFoundMeanwhileReachBothPlayers() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("standby-\(UUID().uuidString).srt")
        try "1\n00:00:00,000 --> 00:00:01,000\nHi\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let (vm, stage) = start([link("a"), link("b")])
        defer { vm.close() }
        await settle { stage.requests.count == 1 }
        XCTAssertTrue(vm.addLocalSubtitleFile(file))
        XCTAssertEqual(stage.second?.addedSubtitles.count, 1)
        stage.showSecond()
        XCTAssertEqual(vm.loadRequest?.subtitles.count, 1, "a reload has them too")
    }

    func testATrackChosenMeanwhileIsTheOneThatGoesOn() async {
        let (vm, stage) = startStarving([link("a"), link("b")], long: .seconds(60))
        defer { vm.close() }
        let mine = [MpvTrack(id: 1, type: "audio", title: nil, lang: "en", codec: "aac"), MpvTrack(id: 2, type: "audio", title: nil, lang: "ja", codec: "aac"),
                    MpvTrack(id: 1, type: "sub", title: nil, lang: "en", codec: "subrip")]
        vm.updateTracks(mine)
        vm.selectAudioTrack(1)
        vm.handleBuffering(true)
        await settle { stage.requests.count == 1 }
        vm.handleStandby(.tracks([MpvTrack(id: 7, type: "audio", title: nil, lang: "ja", codec: "aac"),
                                  MpvTrack(id: 8, type: "audio", title: nil, lang: "en", codec: "aac", isSelected: true)]))
        XCTAssertEqual(stage.second?.selectedSounds, [])
        vm.selectAudioTrack(2)
        XCTAssertEqual(stage.second?.selectedSounds, [7])
        // The other source has the subtitles only a moment later.
        vm.selectSubtitleTrack(1)
        stage.showSecond()
        vm.handleStandby(.property("demuxer-cache-state", .ranges([PlaybackRange(start: 300, end: 330)])))
        XCTAssertEqual(stage.takeovers, 1)
        vm.updateTracks([MpvTrack(id: 5, type: "sub", title: nil, lang: "en", codec: "subrip")])
        XCTAssertEqual((vm.videoView as? FakeTransport)?.selectedSubtitles.last, 5)
    }

    func testAJumpWhileBothLoadIsKept() async {
        let (vm, stage) = start([link("a"), link("b")])
        defer { vm.close() }
        await settle { stage.requests.count == 1 }
        vm.seek(to: 600)
        stage.showSecond()
        XCTAssertEqual(vm.activeLink?.name, "b")
        XCTAssertEqual((vm.videoView as? FakeTransport)?.seeks.last, 600)
    }

    func testAPickThatLoadsAgainIsStillAPick() async {
        let (vm, stage) = start([link("a"), link("b"), link("c")], companionAfter: .milliseconds(40))
        defer { vm.close() }
        vm.rateLimitRetryDelay = .milliseconds(10)
        vm.selectMirror(1)
        let first = vm.loadRequest?.id
        vm.handlePlaybackError(reason: "loading_failed/http_429")
        await settle { vm.loadRequest?.id != first }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(vm.activeLink?.name, "b")
        XCTAssertTrue(stage.requests.isEmpty)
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

    func testAPickedQualityIsAskedForAgainAfterAJump() async {
        let (vm, stage) = startStream(playing: 1_900_000)
        defer { vm.close() }
        vm.selectQuality(8_000_000)
        XCTAssertEqual(stage.requests.count, 1)
        vm.seek(to: 700)
        XCTAssertNil(vm.standby)
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 700, duration: 1440)
        vm.handleCacheSpeed(4_000_000)
        XCTAssertEqual(stage.requests.count, 2)
        XCTAssertEqual(stage.requests.last?.loading.hls?.wanted, 8_000_000)
        XCTAssertEqual(stage.requests.last?.startAt ?? 0, 700, accuracy: 1)
        // It can't be had: the player chooses again, and doesn't ask for that one.
        vm.handleStandby(.failed("loading_failed/http_404"))
        XCTAssertNil(vm.pickedQuality)
        vm.handleCacheSpeed(4_000_000)
        XCTAssertEqual(stage.requests.count, 2)
    }

    /// They can't change their quality later, or may not be read ahead.
    func testLiveChannelsAndKeyedStreamsOpenAsThePlayerChooses() {
        let vm = PlayerViewModel()
        vm.showWindow = { _, _ in }
        defer { vm.close() }
        func stream(_ key: ClearKeyDto? = nil) -> StreamLinkDto {
            StreamLinkDto(url: "https://h.example/master.m3u8", name: "h", source: "src-h", quality: 1080, type: "M3U8", drm: key)
        }
        vm.playResolved(details: series(), episode: episode, links: [stream()], persistsProgress: false)
        XCTAssertNotNil(vm.loadRequest?.loading.hls)
        vm.playResolved(details: series(), episode: episode, links: [stream(ClearKeyDto(kid: nil, key: String(repeating: "ab", count: 16)))], persistsProgress: false)
        XCTAssertNil(vm.loadRequest?.loading.hls)
        let channel = DetailsDto(provider: "standby-test", url: "u/channel", name: "Channel", type: "Live", movieData: "c")
        vm.playResolved(details: channel, episode: nil, links: [stream()])
        XCTAssertTrue(vm.isLive)
        XCTAssertNil(vm.loadRequest?.loading.hls)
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
