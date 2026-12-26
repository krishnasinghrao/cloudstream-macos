import XCTest
@testable import CloudStream

/// The first link of a start, the better ones that come after it, and picks in
/// the audio and quality menus, with links that arrive one by one.
@MainActor
final class PlayerStartChoiceTests: XCTestCase {
    private var saved: (StallAction, Bool, [String], Int, Bool)!

    override func setUp() async throws {
        let preferences = UserPreferences.shared
        saved = (preferences.stallAction, preferences.learnSourceRanking, preferences.preferredAudioLanguages, preferences.playbackMaxQuality,
                 preferences.rememberPlaybackPerTitle)
        (preferences.stallAction, preferences.learnSourceRanking, preferences.preferredAudioLanguages, preferences.playbackMaxQuality,
         preferences.rememberPlaybackPerTitle) = (.switchAutomatically, false, ["original", "en"], 0, false)
    }

    override func tearDown() async throws {
        let preferences = UserPreferences.shared
        (preferences.stallAction, preferences.learnSourceRanking, preferences.preferredAudioLanguages, preferences.playbackMaxQuality,
         preferences.rememberPlaybackPerTitle) = saved
    }

    private let episode = EpisodeDto(data: "choice-1", name: "One", season: 1, episode: 1, posterUrl: nil, description: nil, score: nil, date: nil,
                                     runTimeMinutes: 24, audio: nil)

    private func series() -> DetailsDto {
        DetailsDto(provider: "choice-test", url: "u/choice", name: "Choice", type: "TvSeries", posterUrl: nil, backgroundPosterUrl: nil,
                   logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
                   comingSoon: false, episodes: [episode], movieData: nil)
    }

    private var made = 0
    private func link(_ name: String, _ quality: Int, host: String = "one") -> StreamLinkDto {
        made += 1
        return StreamLinkDto(url: "https://\(host).example/\(made).mp4", name: name, source: name, quality: quality, type: "VIDEO")
    }

    /// A start whose search is told link by link.
    @MainActor
    private final class Start {
        let vm: PlayerViewModel
        let stage: FakeStage
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        var play: Task<Void, Never>?

        init(_ vm: PlayerViewModel) {
            self.vm = vm
            stage = FakeStage(vm)
        }

        func send(_ link: StreamLinkDto) { feed?.yield(LinksStreamEventDto(type: "link", link: link, subtitle: nil, error: nil)) }
        func finishSearch() { feed?.yield(LinksStreamEventDto(type: "done", link: nil, subtitle: nil, error: nil)) }

        /// The loading link's stream opens and its first picture is ready.
        func pictureIsReady() {
            vm.handleStreamOpened()
            vm.handlePlaybackRestart()
        }

        func close() {
            play?.cancel()
            vm.close()
        }
    }

    private func begin(_ limits: (inout StartGate.Limits) -> Void = { _ in }) async -> Start {
        let vm = PlayerViewModel()
        vm.showWindow = { _, _ in }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.connectionSpeed = ConnectionSpeed()
        vm.giveUp.companionAfter = .seconds(60)
        vm.giveUp.startGate.quiet = .milliseconds(40)
        limits(&vm.giveUp.startGate)
        let start = Start(vm)
        vm.linksStream = { _, _ in AsyncThrowingStream { start.feed = $0 } }
        start.play = Task { await vm.play(details: self.series(), episode: self.episode, preferences: .shared) }
        await settle { start.feed != nil }
        return start
    }

    private func settle(_ condition: @escaping @MainActor () -> Bool, line: UInt = #line) async {
        for _ in 0..<300 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("it never came to that", line: line)
    }

    private func pause(_ milliseconds: Int) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

    /// As reported on 26 December 2026: a 480p link with Russian words in its
    /// picture came first, and played.
    func testTheFirstLinkToArriveNoLongerWins() async {
        let start = await begin()
        defer { start.close() }
        start.send(link("Server MP4 Russian sub Audio", 480))
        await settle { start.vm.session != nil }
        XCTAssertEqual(start.vm.activeLink?.quality, 480, "it loads at once")
        XCTAssertTrue(start.vm.holdsPicture)
        XCTAssertEqual(start.stage.first.playing, false, "and waits with its picture")
        for (name, quality) in [("Server [N] MP4 (French Audio)", 1080), ("Server [N] MP4 (Original Audio)", 720), ("Server [N] MP4 (Original Audio)", 1080)] {
            start.send(link(name, quality))
        }
        await settle { start.vm.activeLink?.name == "Server [N] MP4 (Original Audio)" }
        XCTAssertEqual(start.vm.activeLink?.quality, 1080, "the best of those that came together")
        XCTAssertEqual(start.vm.loadRequest?.id, 2, "one change, not one for each")
        XCTAssertFalse(start.vm.holdsPicture)
        start.pictureIsReady()
        XCTAssertEqual(start.vm.phase, .ready)
        XCTAssertEqual(start.stage.first.playing, true)
        XCTAssertNil(start.vm.notice)
        XCTAssertEqual(start.vm.session?.links.map(\.quality), [1080, 720, 480, 1080], "the French one last")
    }

    func testAPoorPictureIsShownWhenNothingBetterComes() async {
        let start = await begin { $0.holdForAudio = .milliseconds(250) }
        defer { start.close() }
        start.send(link("Server (French Audio)", 1080))
        await settle { start.vm.session != nil }
        start.pictureIsReady()
        XCTAssertEqual(start.vm.phase, .loading, "held back")
        XCTAssertEqual(start.stage.first.playing, false)
        await settle { start.vm.phase == .ready }
        XCTAssertEqual(start.stage.first.playing, true)
        XCTAssertEqual(start.vm.loadRequest?.id, 1, "it never loaded again")
    }

    func testTheEndOfTheSearchShowsIt() async {
        let start = await begin { $0.holdForQuality = .seconds(30) }
        defer { start.close() }
        start.send(link("Server", 480))
        await settle { start.vm.session != nil }
        start.pictureIsReady()
        XCTAssertEqual(start.vm.phase, .loading)
        start.finishSearch()
        await settle { start.vm.phase == .ready }
        XCTAssertEqual(start.stage.first.playing, true)
    }

    /// A fresh engine reports the hold's own pause.
    func testTheHoldIsNoPauseOfTheUsers() async {
        let start = await begin { $0.holdForQuality = .seconds(30) }
        defer { start.close() }
        start.send(link("Server", 480))
        await settle { start.vm.session != nil }
        start.vm.handleEnginePause(true)
        XCTAssertTrue(start.vm.isPlaying)
        start.pictureIsReady()
        start.finishSearch()
        await settle { start.vm.phase == .ready }
        XCTAssertEqual(start.stage.first.playing, true)
    }

    func testAPauseWhileThePictureIsHeldStaysAPause() async {
        let start = await begin { $0.holdForQuality = .seconds(30) }
        defer { start.close() }
        start.send(link("Server", 480))
        await settle { start.vm.session != nil }
        start.vm.setPlaying(false)
        start.pictureIsReady()
        start.finishSearch()
        await settle { start.vm.phase == .ready }
        XCTAssertEqual(start.stage.first.playing, false)
        XCTAssertFalse(start.vm.isPlaying)
        start.vm.setPlaying(true)
        XCTAssertEqual(start.stage.first.playing, true)
    }

    /// 360p, then 480p, then 1080p: only one change was allowed before.
    func testStepByStepToTheBestOne() async {
        let start = await begin()
        defer { start.close() }
        for quality in [360, 480, 1080] {
            start.send(link("Server \(quality)", quality))
            await settle { start.vm.activeLink?.quality == quality }
        }
        XCTAssertEqual(start.vm.loadRequest?.id, 3)
        start.send(link("Server 2160", 2160))
        await settle { start.vm.session?.links.count == 4 }
        await pause(150)
        XCTAssertEqual(start.vm.activeLink?.quality, 1080, "no third one")
    }

    func testABetterLinkGetsReadyBehindAnOpenedOne() async {
        let start = await begin { $0.holdForAudio = .seconds(30) }
        defer { start.close() }
        start.send(link("Server (French Audio)", 1080))
        await settle { start.vm.session != nil }
        start.pictureIsReady()
        let better = link("Server (Original Audio)", 1080)
        start.send(better)
        await settle { start.stage.requests.count == 1 }
        XCTAssertEqual(start.stage.requests[0].url, better.url)
        XCTAssertEqual(start.vm.phase, .loading, "the French picture is still held")
        start.stage.showSecond()
        XCTAssertEqual(start.vm.activeLink?.url, better.url)
        XCTAssertEqual(start.vm.phase, .ready)
        XCTAssertEqual((start.vm.videoView as? FakeTransport)?.playing, true)
        XCTAssertEqual(start.vm.session?.links.map(\.name), ["Server (Original Audio)", "Server (French Audio)"], "the first one stays as a mirror")
        XCTAssertEqual(start.vm.session?.selectedLinkIndex, 0)
    }

    // MARK: After the first picture

    /// A 480p link plays, with enough video in hand.
    private func playing(_ name: String = "Server", _ quality: Int = 480) async -> Start {
        let start = await begin { $0.holdForQuality = .zero; $0.holdForAudio = .zero }
        start.send(link(name, quality))
        await settle { start.vm.session != nil }
        start.pictureIsReady()
        start.vm.handleProgress(elapsed: 2, duration: 1440)
        start.vm.handleSeekableRanges([PlaybackRange(start: 0, end: 30)])
        XCTAssertEqual(start.vm.phase, .ready)
        return start
    }

    func testABetterLinkTakesOverOnceItHasProvenFaster() async {
        let start = await playing()
        defer { start.close() }
        start.send(link("Other", 1080, host: "two"))
        await settle { start.stage.requests.count == 1 }
        XCTAssertEqual(start.vm.standby?.purpose, .upgrade)
        start.stage.showSecond()
        XCTAssertEqual(start.vm.activeLink?.quality, 480, "a picture alone proves nothing")
        let place = start.vm.standby?.position ?? 0
        start.vm.handleProgress(elapsed: place, duration: 1440)
        start.vm.handleStandby(.property("demuxer-cache-state", .ranges([PlaybackRange(start: place, end: place + 40)])))
        await settle { start.vm.activeLink?.quality == 1080 }
        XCTAssertEqual(start.stage.takeovers, 1)
        XCTAssertEqual(start.vm.session?.links.map(\.quality), [1080, 480])
        start.send(link("Third", 2160, host: "three"))
        await settle { start.vm.session?.links.count == 3 }
        await pause(150)
        XCTAssertEqual(start.stage.requests.count, 1, "once")
    }

    func testNoChangeAfterAPickOrUnderDoNothing() async {
        let picked = await playing()
        defer { picked.close() }
        picked.vm.keepPlayingSource()
        picked.send(link("Other", 1080, host: "two"))
        await settle { picked.vm.session?.links.count == 2 }
        await pause(150)
        XCTAssertTrue(picked.stage.requests.isEmpty)

        UserPreferences.shared.stallAction = .never
        let still = await playing()
        defer { still.close() }
        still.send(link("Other", 1080, host: "two"))
        await settle { still.vm.session?.links.count == 2 }
        await pause(150)
        XCTAssertTrue(still.stage.requests.isEmpty)
    }

    func testNoChangeOnceItHasPlayedForAWhile() async {
        let start = await begin { $0.holdForQuality = .zero; $0.lateWindow = .milliseconds(100) }
        defer { start.close() }
        start.send(link("Server", 480))
        await settle { start.vm.session != nil }
        start.pictureIsReady()
        start.vm.handleProgress(elapsed: 2, duration: 1440)
        start.vm.handleSeekableRanges([PlaybackRange(start: 0, end: 30)])
        await pause(200)
        start.send(link("Other", 1080, host: "two"))
        await settle { start.vm.session?.links.count == 2 }
        await pause(150)
        XCTAssertTrue(start.stage.requests.isEmpty)
    }

    // MARK: Failures

    func testAnotherLanguageAfterAFailureIsSaid() {
        let vm = PlayerViewModel()
        vm.showWindow = { _, _ in }
        defer { vm.close() }
        vm.playResolved(details: series(), episode: episode,
                        links: [link("Server (French Audio)", 1080), link("Server (Original Audio)", 1080), link("Server (Original Audio)", 480, host: "two")],
                        persistsProgress: false)
        XCTAssertEqual(vm.session?.links.map(\.quality), [1080, 480, 1080])
        vm.handlePlaybackError(reason: "loading_failed/http_404")
        XCTAssertEqual(vm.activeLink?.quality, 480, "the same sound in a lower quality first")
        XCTAssertNil(vm.notice)
        vm.handlePlaybackError(reason: "loading_failed/http_404")
        XCTAssertEqual(vm.activeLink?.name, "Server (French Audio)")
        XCTAssertEqual(vm.notice?.contains("French"), true, "\(String(describing: vm.notice))")
    }

    // MARK: Menus

    private func session(_ links: [StreamLinkDto]) -> PlayerViewModel {
        let vm = PlayerViewModel()
        vm.showWindow = { _, _ in }
        vm.playResolved(details: series(), episode: episode, links: links, persistsProgress: false)
        vm.handlePlaybackRestart()
        return vm
    }

    func testPickingASoundKeepsTheQualityAndPickingAQualityKeepsTheSound() {
        let vm = session([link("Server (Original Audio)", 1080), link("Server (Original Audio)", 480), link("Server (French Audio)", 1080), link("Server (French Audio)", 480)])
        defer { vm.close() }
        XCTAssertEqual(vm.linkMenu.sounds.map(\.title), ["Original", LinkMenu.name(ofLanguage: "fr")])
        vm.selectQuality(LinkMenu.Quality.link(480))
        XCTAssertEqual(vm.activeLink?.name, "Server (Original Audio)")
        XCTAssertEqual(vm.activeLink?.quality, 480)
        XCTAssertEqual(vm.linkMenu.quality, .link(480))
        vm.handlePlaybackRestart()
        vm.selectSound(.version(.init(audio: .language("fr"))))
        XCTAssertEqual(vm.activeLink?.name, "Server (French Audio)")
        XCTAssertEqual(vm.activeLink?.quality, 480)
        vm.handlePlaybackRestart()
        vm.selectQuality(LinkMenu.Quality.automatic)
        XCTAssertEqual(vm.activeLink?.quality, 1080)
        XCTAssertEqual(vm.activeLink?.name, "Server (French Audio)", "the sound stays")
        XCTAssertEqual(vm.linkMenu.quality, .automatic)
        XCTAssertFalse(vm.isSourcePicked)
    }

    func testPickingTheQualityThatPlaysOnlyKeepsIt() {
        let vm = session([link("Server", 1080), link("Other", 480)])
        defer { vm.close() }
        let load = vm.loadRequest?.id
        vm.selectQuality(LinkMenu.Quality.link(1080))
        XCTAssertEqual(vm.loadRequest?.id, load, "no reload")
        XCTAssertEqual(vm.linkMenu.quality, .link(1080))
        vm.selectQuality(LinkMenu.Quality.automatic)
        XCTAssertEqual(vm.loadRequest?.id, load)
        XCTAssertEqual(vm.linkMenu.quality, .automatic)
    }
}
