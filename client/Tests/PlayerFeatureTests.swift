import XCTest
@testable import CloudStream

/// Records transport intents so PlayerViewModel logic runs without mpv.
@MainActor
final class FakeTransport: PlayerTransport {
    var seeks: [Double] = []
    var speeds: [Double] = []
    var delays: [Double] = []
    var selectedSubtitles: [Int64] = []
    var screenshots: [URL] = []
    var frameSteps: [Bool] = []
    var playing: Bool?

    func setPlaying(_ play: Bool) { playing = play }
    func togglePlayPause() {}
    func seek(by seconds: Double) {}
    func seek(to seconds: Double) { seeks.append(seconds) }
    func setSubtitleDelay(_ seconds: Double) { delays.append(seconds) }
    func setSpeed(_ speed: Double) { speeds.append(speed) }
    func toggleMute() {}
    var volumes: [Double] = []
    var mutes: [Bool] = []
    var selectedSounds: [Int64] = []
    func setVolume(_ volume: Double) { volumes.append(volume) }
    func setMuted(_ muted: Bool) { mutes.append(muted) }
    func selectAudioTrack(_ id: Int64) { selectedSounds.append(id) }
    func selectSubtitleTrack(_ id: Int64) { selectedSubtitles.append(id) }
    func setSubtitleStyle(fontSize: Double?, outlineWidth: Double?, textColor: String?, backgroundColor: String?) {}
    func setSubtitleLayout(font: String?, bold: Bool?, shadowOffset: Double?, position: Int?) {}
    var aspectRatios: [String] = []
    func setAspectRatio(_ ratio: String) { aspectRatios.append(ratio) }
    func setFillsScreen(_ fills: Bool) {}
    var addedSubtitles: [PlaybackSubtitle] = []
    func addSubtitles(_ subtitles: [PlaybackSubtitle]) { addedSubtitles += subtitles }
    func takeScreenshot(to url: URL) { screenshots.append(url) }
    var stills: [URL] = []
    func takeStill(to url: URL) { stills.append(url) }
    func frameStep(forward: Bool) { frameSteps.append(forward) }
    var queued: [String] = []
    var queueCancels = 0
    var queuedHeaders: [[String: String]] = []
    func queueNext(url: String, headers: [String: String], isFile: Bool) { queued.append(url); queuedHeaders.append(headers) }
    func cancelQueuedNext() { queueCancels += 1 }
    func shutdown() {}
    var bufferPlans: [StreamFit.BufferPlan] = []
    func setBufferPlan(_ plan: StreamFit.BufferPlan) { bufferPlans.append(plan) }
    var hasAnswered: Bool?
    var receivedBytes: Int64 = 0
    var complaints: String?
    var askedToWait: Duration?
}

/// Skip, Up Next and trailer isolation,
/// exercised through the view model with a fake engine.
@MainActor
final class PlayerFeatureTests: XCTestCase {
    private var savedCountdown = 10
    private var savedContinuous = true
    private var savedStallAction = StallAction.switchAutomatically
    private var savedLearning = true

    override func setUp() async throws {
        savedCountdown = UserPreferences.shared.nextEpisodeCountdown
        savedContinuous = UserPreferences.shared.continuousPlayback
        savedStallAction = UserPreferences.shared.stallAction
        // Rates one test's plays measure must not judge the next test's stalls.
        ConnectionSpeed.shared.reset()
        // What one test's plays teach the shared store must not reorder the
        // next test's links; SourceLearningTests covers learning.
        savedLearning = UserPreferences.shared.learnSourceRanking
        UserPreferences.shared.learnSourceRanking = false
        UserPreferences.shared.nextEpisodeCountdown = 10
        UserPreferences.shared.continuousPlayback = true
        UserPreferences.shared.stallAction = .switchAutomatically
    }

    override func tearDown() async throws {
        UserPreferences.shared.nextEpisodeCountdown = savedCountdown
        UserPreferences.shared.continuousPlayback = savedContinuous
        UserPreferences.shared.stallAction = savedStallAction
        UserPreferences.shared.learnSourceRanking = savedLearning
    }

    private func episode(_ n: Int) -> EpisodeDto {
        EpisodeDto(data: "feature-ep-\(n)", name: "Ep \(n)", season: 1, episode: n, posterUrl: nil, description: nil, score: nil, date: nil, runTimeMinutes: 24, audio: nil)
    }

    private func series(url: String = "u/feature") -> DetailsDto {
        DetailsDto(provider: "feature-test", url: url, name: "Feature", type: "TvSeries", posterUrl: nil, backgroundPosterUrl: nil,
                   logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
                   comingSoon: false, episodes: [episode(1), episode(2)], movieData: nil)
    }

    private func start(persists: Bool = true, url: String = "u/feature") -> (PlayerViewModel, FakeTransport) {
        let vm = PlayerViewModel()
        let fake = FakeTransport()
        vm.playResolved(
            details: series(url: url),
            episode: episode(1),
            links: [StreamLinkDto(url: "https://cdn/a.mp4", name: "A", source: "a", quality: 1080, type: "video")],
            persistsProgress: persists,
        )
        vm.videoView = fake
        return (vm, fake)
    }

    private func startWithMirrors() -> (PlayerViewModel, FakeTransport) {
        let vm = PlayerViewModel()
        vm.showWindow = { _, _ in }
        let fake = FakeTransport()
        vm.playResolved(details: series(), episode: episode(1), links: [
            StreamLinkDto(url: "https://cdn/a.mp4", name: "A", source: "a", quality: 1080, type: "video"),
            StreamLinkDto(url: "https://cdn/b.mp4", name: "B", source: "b", quality: 720, type: "video"),
        ], persistsProgress: false)
        vm.videoView = fake
        vm.handlePlaybackRestart() // loaded: phase .ready
        return (vm, fake)
    }

    func testNextEpisodeIsQueuedNearTheEndAndUsedWhenItsLinkLoads() async throws {
        let (vm, fake) = start(persists: true, url: "u/preload-\(UUID().uuidString)")
        defer { vm.close() }
        let nextLink = StreamLinkDto(url: "https://cdn/ep2.mp4", name: "A", source: "a", quality: 1080, type: "video")
        vm.handleProgress(elapsed: 100, duration: 1440)
        vm.prepareNextEpisode(data: episode(2).data, links: [nextLink])
        XCTAssertTrue(fake.queued.isEmpty, "not queued before the last five minutes")
        vm.handleProgress(elapsed: 1400, duration: 1440)
        XCTAssertEqual(fake.queued, ["https://cdn/ep2.mp4"])
        vm.handleProgress(elapsed: 1000, duration: 1440)
        XCTAssertEqual(fake.queueCancels, 1, "seeking back out of the window drops it")
        XCTAssertNil(vm.queuedNext)
        vm.handleProgress(elapsed: 1420, duration: 1440)
        XCTAssertEqual(fake.queued.count, 2, "re-queued when the window is entered again")

        vm.playResolved(details: series(), episode: episode(2), links: [nextLink])
        XCTAssertEqual(vm.loadRequest?.usesQueuedNext, true, "the preloaded entry is switched to")
        XCTAssertNil(vm.queuedNext)
    }

    func testPreloadOpensTheNextLinkWithItsOwnHeaders() {
        let (vm, fake) = start(persists: true, url: "u/preload-h-\(UUID().uuidString)")
        defer { vm.close() }
        vm.handleProgress(elapsed: 1400, duration: 1440)
        vm.prepareNextEpisode(data: episode(2).data, links: [
            StreamLinkDto(url: "https://cdn/ep2.mp4", name: "A", source: "a", quality: 1080, type: "video", headers: ["Referer": "https://other"]),
        ])
        XCTAssertEqual(fake.queued, ["https://cdn/ep2.mp4"])
        XCTAssertEqual(fake.queuedHeaders, [["Referer": "https://other"]])
    }

    /// On-demand video leaves a source only when it starves.
    private func startStarving(_ policy: PlayerViewModel.StarvationPolicy) -> (PlayerViewModel, FakeTransport) {
        let (vm, fake) = startWithMirrors()
        vm.isOnline = { true }
        vm.starvationPolicy = policy
        return (vm, fake)
    }

    func testShortStallsDoNotSwitchButSustainedStarvationDoes() async throws {
        let (vm, _) = startStarving(.init(settle: .zero, starvedTotal: .milliseconds(600), window: .seconds(60), long: .seconds(60)))
        defer { vm.close() }
        for _ in 0..<3 {
            vm.handleBuffering(true)
            try await Task.sleep(for: .milliseconds(40))
            vm.handleBuffering(false)
        }
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0, "three short stalls are not starvation")
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1, "stalled past the total within the window")
        XCTAssertNil(vm.notice, "the switch is silent")
    }

    func testOneLongStallSwitchesMirror() async throws {
        let (vm, _) = startStarving(.init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(100)))
        defer { vm.close() }
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1)
    }

    func testBufferingRightAfterASeekIsNotStarvation() async throws {
        let (vm, _) = startStarving(.init(settle: .milliseconds(300), starvedTotal: .milliseconds(100), window: .seconds(60), long: .seconds(60)))
        defer { vm.close() }
        try await Task.sleep(for: .milliseconds(400)) // the load's settle time is over
        vm.seek(to: 300)
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(200))
        vm.handleBuffering(false)
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0, "the underrun after a seek does not count")
        try await Task.sleep(for: .milliseconds(400))
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1, "the same stall away from the seek does")
    }

    func testStarvationDoesNotSwitchOfflineOrWhileTheStreamKeepsUp() async throws {
        let policy = PlayerViewModel.StarvationPolicy(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(100))
        let (offline, _) = startStarving(policy)
        defer { offline.close() }
        offline.isOnline = { false }
        offline.handleBuffering(true)

        let (keepingUp, _) = startStarving(policy)
        defer { keepingUp.close() }
        keepingUp.handleBitrate("video-bitrate", 4_000_000)
        keepingUp.handleBitrate("audio-bitrate", 128_000)
        keepingUp.handleCacheSpeed(1_000_000) // 8 Mbit/s for a 4.1 Mbit/s stream
        keepingUp.handleBuffering(true)

        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(offline.session?.selectedLinkIndex, 0, "offline, every source would starve")
        XCTAssertEqual(keepingUp.session?.selectedLinkIndex, 0, "the download outpaces the stream: it catches up")
    }

    func testDoNothingNeverSwitches() async throws {
        UserPreferences.shared.stallAction = .never
        let (vm, _) = startStarving(.init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(100)))
        defer { vm.close() }
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0)
        XCTAssertNil(vm.notice)
    }

    /// The player no longer asks before leaving a source that keeps
    /// buffering: Switch Automatically is the default, and a saved "Ask"
    /// from an earlier version reads as it.
    func testAStarvedSourceIsLeftWithoutAskingByDefault() async throws {
        for saved in [nil, "ask"] {
            let suite = "stall-default-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            if let saved { defaults.set(saved, forKey: "stallAction") }
            XCTAssertEqual(UserPreferences(defaults: defaults).stallAction, .switchAutomatically, saved ?? "nothing saved")
        }
        XCTAssertEqual(StallAction.allCases, [.switchAutomatically, .never])

        // setUp leaves the default, .switchAutomatically, in place.
        let (vm, _) = startStarving(.init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(100)))
        defer { vm.close() }
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1, "switched on its own")
        XCTAssertNil(vm.notice)
    }

    func testAfterTwoStarvedSourcesTheConnectionIsBlamed() async throws {
        let vm = PlayerViewModel()
        vm.showWindow = { _, _ in }
        let fake = FakeTransport()
        defer { vm.close() }
        vm.playResolved(details: series(), episode: episode(1), links: ["a", "b", "c", "d"].map { link($0) }, persistsProgress: false)
        vm.videoView = fake
        vm.isOnline = { true }
        vm.starvationPolicy = .init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(80))
        for expected in [1, 2, 2] {
            vm.handlePlaybackRestart()
            vm.handleBuffering(true)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(vm.session?.selectedLinkIndex, expected)
        }
        XCTAssertNil(vm.notice, "the slow connection is logged, not announced")
    }

    /// F-001: an earlier fast rate from another host says another source
    /// would keep up; after two starved sources the line has plainly slowed,
    /// and hopping on through every source only adds waits.
    func testAfterTwoStarvedSourcesAnOldFastRateNoLongerSendsItOn() async throws {
        let vm = PlayerViewModel()
        vm.showWindow = { _, _ in }
        let fake = FakeTransport()
        defer { vm.close() }
        vm.playResolved(details: series(), episode: episode(1), links: ["a", "b", "c", "d"].map { link($0) }, persistsProgress: false)
        vm.videoView = fake
        vm.isOnline = { true }
        vm.starvationPolicy = .init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(80))
        let speed = ConnectionSpeed()
        speed.record(host: "elsewhere.example", bytesPerSecond: 5_000_000) // 40 Mbit/s, measured earlier
        vm.connectionSpeed = speed
        for expected in [1, 2, 2] {
            vm.handlePlaybackRestart()
            vm.handleBitrate("video-bitrate", 12_000_000)
            vm.handleCacheSpeed(500_000) // 4 Mbit/s: "this source is slow"
            vm.handleBuffering(true)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(vm.session?.selectedLinkIndex, expected)
        }
    }

    /// F-010: mpv reports a rate only when it changes. A download that
    /// stopped reads as stopped, not as the mean of its last reports.
    func testADownloadThatStoppedIsNotKeepingUp() async throws {
        let (vm, _) = startStarving(.init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(150)))
        defer { vm.close() }
        vm.handleBitrate("video-bitrate", 4_000_000)
        vm.handleCacheSpeed(1_000_000) // 8 Mbit/s for a 4 Mbit/s stream
        vm.handleCacheSpeed(0) // then nothing more arrives
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1, "starved, not catching up")
    }

    func testAStarvedSourceIsLeftForAnotherHostWhenThereIsOne() {
        func hostLink(_ url: String) -> StreamLinkDto { StreamLinkDto(url: url, name: url, source: "s", quality: 1080, type: "video") }
        let links = [hostLink("https://one.example/a"), hostLink("https://one.example/b"), hostLink("https://two.example/c")]
        XCTAssertEqual(SourceChoice.afterStarving(in: links, current: 0), 2)
        XCTAssertEqual(SourceChoice.afterStarving(in: Array(links.prefix(2)), current: 0), 1, "else simply the next one")
        XCTAssertNil(SourceChoice.afterStarving(in: links, current: 2))
    }

    // MARK: A stream that breaks off mid-file is not the end

    func testAnEndFarFromTheDurationIsPremature() {
        XCTAssertTrue(PlayerViewModel.isPrematureEnd(elapsed: 576, duration: 1440))
        XCTAssertTrue(PlayerViewModel.isPrematureEnd(elapsed: 1390, duration: 1440))
        XCTAssertFalse(PlayerViewModel.isPrematureEnd(elapsed: 1400, duration: 1440), "within the last 3 % (43.2 s)")
        XCTAssertTrue(PlayerViewModel.isPrematureEnd(elapsed: 565, duration: 600))
        XCTAssertFalse(PlayerViewModel.isPrematureEnd(elapsed: 575, duration: 600), "within the last 30 s, more than 3 %")
        XCTAssertFalse(PlayerViewModel.isPrematureEnd(elapsed: 7000, duration: 7200), "within the last 3 %")
        XCTAssertTrue(PlayerViewModel.isPrematureEnd(elapsed: 6900, duration: 7200))
        XCTAssertFalse(PlayerViewModel.isPrematureEnd(elapsed: 100, duration: 0), "unknown duration")
    }

    func testAStreamThatBreaksOffMidFileIsReloadedWhereItStopped() {
        let (vm, _) = start()
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 576, duration: 1440)
        let before = vm.loadRequest?.id ?? 0
        vm.handleEndOfFile()
        XCTAssertEqual(vm.phase, .loading, "reloaded, neither advanced nor closed")
        XCTAssertGreaterThan(vm.loadRequest?.id ?? 0, before)
        XCTAssertEqual(vm.loadRequest?.startAt, 576)
        XCTAssertEqual(vm.session?.episode?.data, episode(1).data)
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0, "the same link first")
        XCTAssertNil(vm.notice, "the reload is silent")
    }

    func testAReloadThatGetsNoFurtherMeansTheFileEndsThere() {
        let (vm, _) = start()
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 576, duration: 1440)
        vm.handleEndOfFile()
        vm.handlePlaybackRestart() // the reload plays…
        vm.handleProgress(elapsed: 577, duration: 1440)
        vm.handleEndOfFile() // …and ends at once
        XCTAssertEqual(vm.phase, .resolving, "treated as the real end: the next episode starts")
    }

    func testAReloadThatBreaksOffAgainMovesToTheNextMirror() {
        let (vm, _) = startWithMirrors()
        defer { vm.close() }
        vm.handleProgress(elapsed: 600, duration: 1440)
        vm.handleEndOfFile()
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0)
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 630, duration: 1440)
        vm.handleEndOfFile()
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1)
        XCTAssertEqual(vm.loadRequest?.startAt, 630)
    }

    func testTheRealEndAndAnUnknownDurationAdvanceAsBefore() {
        let (nearEnd, _) = start()
        defer { nearEnd.close() }
        nearEnd.handlePlaybackRestart()
        nearEnd.handleProgress(elapsed: 1420, duration: 1440)
        nearEnd.handleEndOfFile()
        XCTAssertEqual(nearEnd.phase, .resolving)

        let (unknown, _) = start()
        defer { unknown.close() }
        unknown.handlePlaybackRestart()
        unknown.handleProgress(elapsed: 100, duration: 0)
        unknown.handleEndOfFile()
        XCTAssertEqual(unknown.phase, .resolving)
    }

    // MARK: Fresh links when the session's links have expired

    private func freshLink(_ name: String) -> StreamLinkDto {
        StreamLinkDto(url: "https://cdn/fresh-\(name).mp4", name: name, source: "fresh", quality: 1080, type: "video")
    }

    func testWhenEveryMirrorFailsFreshLinksPlayWhereItStopped() async {
        let (vm, _) = start()
        defer { vm.close() }
        var requests: [String] = []
        vm.freshLinks = { provider, data, budget in
            requests.append(data)
            XCTAssertGreaterThan(budget, 0)
            return LinksResponseDto(provider: provider, links: [self.freshLink("1")], subtitles: [])
        }
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 300, duration: 1440)
        vm.handlePlaybackError() // the only mirror failed
        XCTAssertEqual(vm.phase, .resolving)
        XCTAssertNil(vm.error)
        XCTAssertNil(vm.notice, "fresh links are fetched without a word")
        await settle { vm.phase == .loading }
        XCTAssertEqual(requests, [episode(1).data])
        XCTAssertEqual(vm.activeLink?.url, freshLink("1").url)
        XCTAssertEqual(vm.loadRequest?.startAt, 300)
        XCTAssertEqual(vm.session?.links.count, 2, "the failed link keeps its place before the fresh one")
    }

    func testARefreshThatFindsNothingShowsTheError() async {
        let (vm, _) = start()
        defer { vm.close() }
        vm.freshLinks = { provider, _, _ in LinksResponseDto(provider: provider, links: [], subtitles: []) }
        vm.handlePlaybackRestart()
        vm.handlePlaybackError()
        await settle { vm.phase == .failed }
        XCTAssertEqual(vm.errorDetail?.contains("All 1 mirrors failed"), true, vm.errorDetail ?? "no error")
        XCTAssertEqual(vm.error, "This video can't play right now.", "the card shows one plain line")
    }

    func testOneAutomaticRefreshPerFailureAndRetryAsksAgain() async {
        let (vm, _) = start()
        defer { vm.close() }
        var refreshes = 0
        vm.freshLinks = { provider, _, _ in
            refreshes += 1
            return LinksResponseDto(provider: provider, links: [self.freshLink(String(refreshes))], subtitles: [])
        }
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 300, duration: 1440)
        vm.handlePlaybackError()
        await settle { vm.phase == .loading }
        XCTAssertEqual(refreshes, 1)
        // The fresh link fails too, 20 s later: the same failure, no second refresh.
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 320, duration: 1440)
        vm.handlePlaybackError()
        XCTAssertEqual(vm.phase, .failed)
        XCTAssertEqual(refreshes, 1)
        // The user's Retry asks once more.
        vm.retryPlayback()
        await settle { vm.phase == .loading }
        XCTAssertEqual(refreshes, 2)
        // A minute of playback later, a failure is a new one.
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 400, duration: 1440)
        vm.handlePlaybackError()
        await settle { vm.phase == .loading && refreshes == 3 }
    }

    func testAFailedReloadAfterAPrematureEndGetsFreshLinksBeforeOtherMirrors() async {
        let vm = PlayerViewModel()
        let fake = FakeTransport()
        defer { vm.close() }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a"), link("b")])
        vm.videoView = fake
        vm.freshLinks = { provider, _, _ in LinksResponseDto(provider: provider, links: [self.freshLink("1")], subtitles: []) }
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 600, duration: 1440)
        vm.handleEndOfFile() // reloads a at 600
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0)
        vm.handlePlaybackError() // the reload cannot load: its address expired
        await settle { vm.phase == .loading && vm.activeLink?.url == self.freshLink("1").url }
        XCTAssertEqual(vm.loadRequest?.startAt, 600)
        XCTAssertEqual(vm.session?.links.last?.name, "b", "the other mirror stays, after the fresh one")
    }

    /// Trailers and local files never reach the source list.
    func testOnlyProviderSessionsAddToTheSourceList() async throws {
        let preferences = UserPreferences.shared
        let saved = preferences.knownSources
        defer { preferences.knownSources = saved }
        preferences.knownSources = []

        let trailer = PlayerViewModel()
        trailer.playResolved(details: series(url: "u/sources-trailer"), episode: nil,
                             links: [StreamLinkDto(url: "https://cdn/trailer.mp4", name: "Trailer", source: "trailer", quality: 0, type: "video")],
                             persistsProgress: false, label: "Trailer")
        XCTAssertNotNil(trailer.session)
        trailer.close()

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sources-\(UUID().uuidString).mp4")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let local = PlayerViewModel()
        await local.play(details: series(url: "u/sources-local"), episode: episode(1), preferences: .shared, localMediaURL: file)
        XCTAssertNotNil(local.session?.localResource)
        local.close()
        XCTAssertEqual(preferences.knownSources, [], "trailers and local files add nothing")

        let (vm, _) = start(persists: true, url: "u/sources-\(UUID().uuidString)")
        vm.close()
        XCTAssertEqual(preferences.knownSources.map(\.key), ["a"])
        XCTAssertEqual(preferences.knownSources.first?.providerIDs, ["feature-test"])
    }

    func testALongPauseFetchesFreshLinksWithoutReloading() async {
        let (vm, _) = start()
        defer { vm.close() }
        vm.pauseRefreshDelay = .milliseconds(50)
        var refreshes = 0
        vm.freshLinks = { provider, _, _ in
            refreshes += 1
            return LinksResponseDto(provider: provider, links: [self.freshLink("1")], subtitles: [])
        }
        vm.handlePlaybackRestart()
        let playing = vm.loadRequest?.id
        vm.setPlaying(false)
        // The window's own video view, which the test does not pause, can
        // report itself playing as it starts: pause again whenever it does.
        await settle {
            if vm.isPlaying { vm.setPlaying(false) }
            return vm.session?.links.count == 2
        }
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(vm.session?.links.last?.url, freshLink("1").url, "first among the untried mirrors")
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0, "the current link stays")
        XCTAssertEqual(vm.loadRequest?.id, playing, "nothing reloads behind the pause")
        XCTAssertEqual(vm.phase, .ready)
    }

    func testABriefPauseOrAKeptAliveLinkFetchesNothing() async {
        var refreshes = 0
        let (brief, _) = start()
        defer { brief.close() }
        brief.pauseRefreshDelay = .milliseconds(100)
        brief.freshLinks = { provider, _, _ in refreshes += 1; return LinksResponseDto(provider: provider, links: [], subtitles: []) }
        brief.handlePlaybackRestart()
        brief.setPlaying(false)
        brief.setPlaying(true)

        let kept = PlayerViewModel()
        let fake = FakeTransport()
        defer { kept.close() }
        kept.startVerifier = { _, _ in "job" }
        kept.stopVerifier = { _ in }
        kept.pauseRefreshDelay = .milliseconds(50)
        kept.freshLinks = { provider, _, _ in refreshes += 1; return LinksResponseDto(provider: provider, links: [], subtitles: []) }
        kept.playResolved(details: series(), episode: episode(1), links: [link("a", verifier: "extractor-data")])
        kept.videoView = fake
        kept.handlePlaybackRestart()
        kept.setPlaying(false)

        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(refreshes, 0, "resumed in time; a verifier keeps the other link alive")
    }

    // MARK: Prefetched links are still fresh when they are used

    func testPreparedLinksAreWithinTheirLifetimeAtTheEnd() {
        let lifetime = Double(PlayerViewModel.preparedEpisodeLifetime.components.seconds)
        for minutes in [24.0, 45.0] {
            let duration = minutes * 60
            let start = PlayerViewModel.prefetchStart(duration: duration, upNextStart: duration - 10, creditsStart: nil)
            XCTAssertLessThanOrEqual(duration - start, lifetime, "\(minutes) min: fresh at the end")
            XCTAssertGreaterThanOrEqual(duration - start, 240, "\(minutes) min: time to find and open it first")
        }
        XCTAssertEqual(PlayerViewModel.prefetchStart(duration: 600, upNextStart: 590, creditsStart: nil), 480, "a short episode keeps 80 %")
        XCTAssertEqual(PlayerViewModel.prefetchStart(duration: 2700, upNextStart: 2350, creditsStart: 2350), 2350, "Up Next at the credits comes first")
        XCTAssertEqual(PlayerViewModel.prefetchStart(duration: 2700, upNextStart: nil, creditsStart: 2300), 2300, "so do credits with the countdown off")
        XCTAssertEqual(PlayerViewModel.prefetchStart(duration: 2700, upNextStart: nil, creditsStart: 1000), 2400, "credits before half-way are ignored")
    }

    private func nextEpisodeResponse(_ provider: String, _ url: String) -> LinksResponseDto {
        LinksResponseDto(provider: provider, links: [StreamLinkDto(url: url, name: "A", source: "a", quality: 1080, type: "video")], subtitles: [])
    }

    func testALongSubtitleListLeavesRoomForTheUsersOwnFileAndLanguage() {
        let savedLanguages = UserPreferences.shared.preferredSubtitleLanguages
        UserPreferences.shared.preferredSubtitleLanguages = ["hu"]
        defer { UserPreferences.shared.preferredSubtitleLanguages = savedLanguages }
        let vm = PlayerViewModel()
        defer { vm.close() }
        let subtitles = (0..<30).map {
            SubtitleDto(url: "https://subs/\($0).srt", language: $0 == 25 ? "Hungarian" : "fr", label: nil, mimeType: nil)
        }
        vm.playResolved(details: series(), episode: episode(1),
                        links: [StreamLinkDto(url: "https://cdn/a.mp4", name: "A", source: "a", quality: 1080, type: "video")],
                        subtitles: subtitles, persistsProgress: false)
        XCTAssertEqual(vm.loadRequest?.subtitles.count, SubtitleSelection.cap)
        XCTAssertEqual(vm.loadRequest?.subtitles.first?.resource.url, "https://subs/25.srt")
        XCTAssertTrue(vm.addLocalSubtitleFile(URL(fileURLWithPath: "/tmp/mine.srt")))
        XCTAssertEqual(vm.loadRequest?.subtitles.last?.resource.url, "/tmp/mine.srt")
    }

    func testThePrefetchComesInTheLastFiveMinutesAndIsQueued() async {
        let (vm, _) = start(persists: true, url: "u/prefetch-\(UUID().uuidString)")
        defer { vm.close() }
        var fetched: [String] = []
        vm.prefetchStream = { provider, data in
            fetched.append(data)
            return linkEvents(self.nextEpisodeResponse(provider, "https://cdn/ep2.mp4"))
        }
        vm.handleProgress(elapsed: 2160, duration: 2700) // 80 % of 45 minutes: eight minutes before the end
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(fetched.isEmpty, "too early")
        vm.handleProgress(elapsed: 2450, duration: 2700)
        await settle { !fetched.isEmpty }
        // The links are prepared after the fetch returns, and the window's own
        // video view also reports progress and can take the fake's place: keep
        // the clock in the preload window and check the model's queue.
        await settle {
            vm.handleProgress(elapsed: 2640, duration: 2700)
            return vm.queuedNext != nil
        }
        XCTAssertEqual(fetched, [episode(2).data], "fetched once")
        XCTAssertEqual(vm.queuedNext?.url, "https://cdn/ep2.mp4", "still fresh when the preload queues it")
        vm.handleProgress(elapsed: 2300, duration: 2700)
        XCTAssertNil(vm.queuedNext, "seeking back out of the window still drops it")
    }

    func testLinksThatExpiredBeforeThePreloadAreFetchedAgainOnce() async {
        let (vm, _) = start(persists: true, url: "u/renew-\(UUID().uuidString)")
        defer { vm.close() }
        var fetched = 0
        vm.prefetchStream = { [weak vm] provider, _ in
            fetched += 1
            // The first links expire at once (a long pause before the
            // preload); the renewed ones get the usual lifetime.
            vm?.preparedLifetime = fetched == 1 ? .zero : PlayerViewModel.preparedEpisodeLifetime
            return linkEvents(self.nextEpisodeResponse(provider, "https://cdn/ep2-\(fetched).mp4"))
        }
        vm.handleProgress(elapsed: 1300, duration: 1440)
        await settle { fetched == 1 }
        // As above: keep the clock in the preload window and check the model's queue.
        await settle {
            vm.handleProgress(elapsed: 1380, duration: 1440)
            return vm.queuedNext != nil
        }
        XCTAssertEqual(fetched, 2, "fetched again in the background at the preload")
        XCTAssertEqual(vm.queuedNext?.url, "https://cdn/ep2-2.mp4", "the fresh links are queued")
        vm.handleProgress(elapsed: 1390, duration: 1440)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(fetched, 2, "once per episode")
    }

    func testBufferingWhileLoadingIsNotAStallAndFailoverIsSilent() {
        let (vm, _) = startStarving(.init(settle: .zero, starvedTotal: .zero, window: .seconds(60), long: .seconds(60)))
        defer { vm.close() }
        vm.handlePlaybackError() // mirror A failed
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1)
        XCTAssertNil(vm.notice, "the next source is tried without a word")
        vm.handleBuffering(true); vm.handleBuffering(false) // still loading B
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1)
    }

    func testAUsableFirstLinkStartsWithoutTheGracePeriod() {
        // Any source not avoided, at or below the quality cap.
        let link = StreamLinkDto(url: "https://cdn/x", name: "Fast 1080p", source: "Fast", quality: 1080, type: "video")
        let none = SourcePreferences.none
        XCTAssertTrue(SourceChoice.startsImmediately(link, remembered: nil, preferences: none))
        XCTAssertTrue(SourceChoice.startsImmediately(link, remembered: RememberedSource(key: "other", quality: nil), preferences: none),
                      "the remembered source replaces it if it arrives before the first frame")
        XCTAssertTrue(SourceChoice.startsImmediately(link, remembered: RememberedSource(key: "fast", quality: 720), preferences: none))
        var capped = SourcePreferences()
        capped.maxQuality = 720
        XCTAssertFalse(SourceChoice.startsImmediately(link, remembered: nil, preferences: capped), "above the cap")
        let hd = StreamLinkDto(url: "https://cdn/y", name: "Fast 720p", source: "Fast", quality: 720, type: "video")
        let unknown = StreamLinkDto(url: "https://cdn/u", name: "Fast", source: "Fast", quality: 0, type: "video")
        XCTAssertTrue(SourceChoice.startsImmediately(hd, remembered: nil, preferences: capped))
        XCTAssertTrue(SourceChoice.startsImmediately(unknown, remembered: nil, preferences: capped), "an unknown quality is not above the cap")
        var avoided = SourcePreferences()
        avoided.avoided = ["fast"]
        XCTAssertFalse(SourceChoice.startsImmediately(link, remembered: nil, preferences: avoided), "an avoided source waits")
        // The title's own pick and the first-priority source start at once
        // whatever the cap or the avoided list says.
        XCTAssertTrue(SourceChoice.startsImmediately(link, remembered: RememberedSource(key: "fast", quality: 1080), preferences: capped))
        XCTAssertTrue(SourceChoice.startsImmediately(link, remembered: RememberedSource(key: "fast", quality: nil), preferences: avoided))
        var preferred = capped
        preferred.priority = ["fast"]
        XCTAssertTrue(SourceChoice.startsImmediately(link, remembered: nil, preferences: preferred))
        let dolbyVision = StreamLinkDto(url: "https://cdn/z", name: "Fast 1080p DV", source: "Fast", quality: 1080, type: "video")
        XCTAssertFalse(SourceChoice.startsImmediately(dolbyVision, remembered: nil, preferences: none), "every other stream ranks above it")
    }

    func testSkipIntroChapterJumpsToItsEnd() {
        let (vm, fake) = start()
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 10, duration: 1440)
        vm.updateChapters([
            MpvChapter(index: 0, title: "Cold Open", time: 0),
            MpvChapter(index: 1, title: "Opening", time: 60),
            MpvChapter(index: 2, title: "Part A", time: 150),
        ])
        XCTAssertNil(vm.activeSkip)
        vm.handleProgress(elapsed: 90, duration: 1440)
        XCTAssertEqual(vm.activeSkip?.kind, .intro)
        vm.skipActiveSegment()
        XCTAssertEqual(fake.seeks.last, 150)
        XCTAssertNil(vm.activeSkip)
    }

    func testUpNextAppearsDismissesAndReturnsAfterSeekBack() {
        let (vm, _) = start()
        defer { vm.close() }
        vm.handleProgress(elapsed: 1000, duration: 1440)
        XCTAssertNil(vm.upNext)
        vm.handleProgress(elapsed: 1432, duration: 1440)
        XCTAssertEqual(vm.upNext?.episode, episode(2))
        XCTAssertEqual(vm.upNextRemaining, 10)

        vm.dismissUpNext()
        XCTAssertNil(vm.upNext)
        vm.handleProgress(elapsed: 1434, duration: 1440)
        XCTAssertNil(vm.upNext, "a dismissed countdown stays dismissed for this episode")
    }

    func testSeekingBackCancelsCountdownWithoutDismissing() {
        let (vm, _) = start()
        defer { vm.close() }
        vm.handleProgress(elapsed: 1432, duration: 1440)
        XCTAssertNotNil(vm.upNext)
        vm.handleProgress(elapsed: 500, duration: 1440)
        XCTAssertNil(vm.upNext)
        vm.handleProgress(elapsed: 1433, duration: 1440)
        XCTAssertNotNil(vm.upNext)
    }

    func testCountdownOffMeansNoCard() {
        UserPreferences.shared.nextEpisodeCountdown = 0
        let (vm, _) = start()
        defer { vm.close() }
        vm.handleProgress(elapsed: 1439, duration: 1440)
        XCTAssertNil(vm.upNext)
    }

    func testSleepAtEndOfEpisodeSuppressesUpNext() {
        let (vm, _) = start()
        defer { vm.close() }
        vm.setSleepAtEndOfEpisode()
        vm.handleProgress(elapsed: 1435, duration: 1440)
        XCTAssertNil(vm.upNext)
        XCTAssertEqual(vm.sleepTimer, .endOfEpisode)
    }

    func testTrailersNeverTouchHistoryOrUpNext() throws {
        let (vm, _) = start(persists: false, url: "u/trailer-only")
        vm.handleProgress(elapsed: 1435, duration: 1440)
        XCTAssertNil(vm.upNext)
        vm.close()
        XCTAssertNil(try LibraryStore.shared.resumeItem(for: series(url: "u/trailer-only")), "trailer playback must not create a library entry")
    }

    // MARK: Engine outcomes, load deadline and keep-alive

    /// The window is closed and presented again in every order the player
    /// can produce (same run-loop turn, after a failure, across a layout
    /// pass). With the video-view handle observed, re-attaching it during
    /// SwiftUI's update pass made AppKit raise "more Update Constraints in
    /// Window passes than there are views" here; the test host fails the run
    /// on that fault.
    func testPlayerWindowSurvivesRepeatedCloseAndPresentInEveryOrder() async {
        let vm = PlayerViewModel()
        vm.loadDeadline = .milliseconds(30)
        for round in 0..<12 {
            vm.playResolved(details: series(), episode: episode(1), links: [link("a\(round)")], persistsProgress: false)
            switch round % 4 {
            case 0:
                // Same run-loop turn: the closed window's teardown has not been flushed.
                vm.close()
                vm.playResolved(details: series(), episode: episode(1), links: [link("b\(round)")], persistsProgress: false)
                XCTAssertEqual(vm.loadRequest?.url, link("b\(round)").url)
            case 1:
                // Fail in place, then start again over the error state.
                await settle { vm.phase == .failed }
                vm.playResolved(details: series(), episode: episode(1), links: [link("c\(round)")], persistsProgress: false)
                XCTAssertNil(vm.error)
            case 2:
                // Let a layout pass run with the window on screen first.
                try? await Task.sleep(for: .milliseconds(20))
                vm.windowController?.setVideoAspectRatio(NSSize(width: 1920, height: round == 2 ? 800 : 1080))
            default:
                vm.handlePlaybackRestart()
                vm.showNotice("notice \(round)")
            }
            vm.close()
            if round % 3 == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertFalse(vm.isActive)
    }

    private func link(_ name: String, quality: Int = 1080, verifier: String? = nil) -> StreamLinkDto {
        StreamLinkDto(url: "https://cdn/\(name).mp4", name: name, source: "src-\(name)", quality: quality, type: "video", extractorData: verifier)
    }

    private func settle(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "player fixture did not reach the expected state")
    }

    func testRejectedSeekStopsWaitingAndScreenshotIsAnnouncedOnlyWhenTheFileExists() throws {
        let (vm, fake) = start()
        defer { vm.close() }
        vm.handleProgress(elapsed: 10, duration: 1440)
        vm.seek(to: 600)
        vm.handleProgress(elapsed: 11, duration: 1440)
        XCTAssertEqual(vm.elapsed, 600, "pre-seek ticks are held back while the seek is pending")
        vm.handleCommandReply(MpvCommandReply(kind: .seek, error: "unsupported"))
        XCTAssertEqual(vm.notice, "This stream couldn’t seek to that position.")
        vm.handleProgress(elapsed: 12, duration: 1440)
        XCTAssertEqual(vm.elapsed, 12, "a rejected seek no longer blocks the real clock")
        vm.handleCommandReply(MpvCommandReply(kind: .seek, error: nil))
        vm.handleCommandReply(MpvCommandReply(kind: .other, error: "ignored"))

        vm.takeScreenshot()
        let target = try XCTUnwrap(fake.screenshots.last)
        XCTAssertNotEqual(vm.notice?.hasPrefix("Screenshot saved"), true, "nothing is announced before the engine answers")
        vm.handleCommandReply(MpvCommandReply(kind: .screenshot, error: nil, url: target))
        XCTAssertEqual(vm.notice, "Couldn’t save the screenshot.", "a success reply without a file is not a saved screenshot")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: target)
        defer { try? FileManager.default.removeItem(at: target) }
        vm.handleCommandReply(MpvCommandReply(kind: .screenshot, error: nil, url: target))
        XCTAssertEqual(vm.notice?.hasPrefix("Screenshot saved to"), true)
        vm.handleCommandReply(MpvCommandReply(kind: .screenshot, error: "write failed", url: target))
        XCTAssertEqual(vm.notice, "Couldn’t save the screenshot.")
        XCTAssertEqual(MpvCommandReply.Kind(rawValue: MpvCommandReply.tag(.screenshot, sequence: 9) & 0xff), .screenshot)
    }

    func testEngineStartFailureEndsLoadingWithoutBurningMirrors() {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a"), link("b")], persistsProgress: false)
        XCTAssertEqual(vm.phase, .loading)
        vm.handleEngineFailure("the video renderer could not be created")
        XCTAssertEqual(vm.phase, .failed)
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0, "another mirror cannot fix an engine that did not start")
        XCTAssertEqual(vm.errorDetail?.contains("couldn’t start"), true)
        // Try Again loads the same source: the engine, not the source, failed.
        vm.retryPlayback()
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0)
        XCTAssertNil(vm.error)
    }

    func testLoadThatNeverStartsFailsOverThenReportsARecoverableError() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.loadDeadline = .milliseconds(40)
        vm.playResolved(details: series(), episode: episode(1), links: [link("a"), link("b")], persistsProgress: false)
        await settle { vm.session?.selectedLinkIndex == 1 }
        XCTAssertEqual(vm.phase, .loading, "the second mirror gets its own attempt")
        await settle { vm.phase == .failed }
        XCTAssertEqual(vm.errorDetail?.contains("mirrors failed"), true)

        // A load that does start is left alone by the deadline.
        vm.playResolved(details: series(), episode: episode(1), links: [link("c")], persistsProgress: false)
        vm.handlePlaybackRestart()
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(vm.phase, .ready)
    }

    /// A mirror that sends nothing gives way to the next one long
    /// before the load deadline; one whose stream opened, or the last one,
    /// is left to the deadline.
    func testASilentMirrorGivesWayToTheNextLongBeforeTheLoadDeadline() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.loadDeadline = .seconds(30)
        vm.silentSourceDeadline = .milliseconds(40)
        vm.playResolved(details: series(), episode: episode(1), links: [link("a"), link("b"), link("c")], persistsProgress: false)
        await settle { vm.session?.selectedLinkIndex == 1 }
        // The second one's stream opens: it is slow, not silent.
        vm.handleStreamOpened()
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1, "an opened stream is not given up on early")
        XCTAssertEqual(vm.phase, .loading)

        vm.playResolved(details: series(), episode: episode(1), links: [link("only")], persistsProgress: false)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(vm.phase, .loading, "the last mirror keeps the full deadline")
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0)
    }

    /// Splitting a file into 4 MiB requests is for googlevideo, which slows
    /// one long request down. Other hosts answered 32 requests in a row with
    /// "too many requests", and the download ended there.
    func testOnlyGooglevideoIsReadInPieces() throws {
        for url in ["https://cdn.example/film.mkv", "https://cdn.example/r?u=https%3A%2F%2Fx.googlevideo.com%2Fv",
                    "https://googlevideo.com.example/v.mp4", "http://127.0.0.1:5000/media/relay/a"] {
            XCTAssertFalse(MetalVideoView.httpStreamOptions(for: url).contains("request_size"), url)
        }
        let video = "https://rr3---sn-abc.googlevideo.com/videoplayback?id=1"
        XCTAssertTrue(MetalVideoView.httpStreamOptions(for: video).contains("request_size=4194304"))
        let split = try PlaybackResource.split(video: video, orderedAudio: [AudioTrackDto(url: video + "&itag=140", label: nil, language: nil)])
        XCTAssertTrue(MetalVideoView.httpStreamOptions(for: split.url).contains("request_size=4194304"), "a merged stream names its parts")
        for options in [MetalVideoView.httpStreamOptions, MetalVideoView.splitHTTPStreamOptions] {
            XCTAssertTrue(options.contains("protocol_whitelist"), "every form keeps the protocol confinement")
        }
    }

    /// 25 Dec 2026 log: a stalled 4K stream had reported 768 kbit/s, its
    /// sound alone, so a source sending 2 Mbit/s "kept up" and was kept.
    func testABitrateWithoutTheVideoSaysNothingAboutTheSource() async throws {
        let (vm, fake) = startStarving(.init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(100)))
        defer { vm.close() }
        vm.connectionSpeed = ConnectionSpeed()
        vm.handleBitrate("audio-bitrate", 768_000)
        vm.handleCacheSpeed(248_302)
        XCTAssertTrue(fake.bufferPlans.isEmpty)
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1, "the starved source is left")
    }

    /// A silent last mirror keeps loading while fresh links are fetched
    /// behind it; they take over the start if it still has not opened,
    /// long before the load deadline (the 12 Dec 2026 log's 94 s start).
    func testASilentLastMirrorGetsFreshLinksBehindItLongBeforeTheLoadDeadline() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var requests = 0
        vm.loadDeadline = .seconds(30)
        vm.silentSourceDeadline = .milliseconds(40)
        vm.freshLinks = { provider, _, _ in
            requests += 1
            return LinksResponseDto(provider: provider, links: [self.link("only"), self.freshLink("1")], subtitles: [])
        }
        vm.playResolved(details: series(), episode: episode(1), links: [link("only")], persistsProgress: true)
        await settle { vm.activeLink?.url == self.freshLink("1").url }
        XCTAssertEqual(vm.phase, .loading, "the start moved on to the fresh link")
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(vm.session?.links.filter { $0.url == self.link("only").url }.count, 1, "the silent link is not queued again")

        // A last mirror whose stream opened is left loading; fresh links only join as mirrors.
        requests = 0
        vm.playResolved(details: series(), episode: episode(2), links: [link("slow")], persistsProgress: true)
        await settle { vm.phase == .loading && vm.activeLink?.url == self.link("slow").url }
        vm.handleStreamOpened()
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(requests, 0, "an opened stream is slow, not silent")
        XCTAssertEqual(vm.activeLink?.url, link("slow").url)
    }

    /// A silent last mirror that fails, or reaches its load deadline, while
    /// fresh links are already on their way waits for them: the running
    /// refresh is neither thrown away nor asked for a second time.
    func testALastMirrorThatFailsWhileFreshLinksAreOnTheirWayWaitsForThem() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        var requests = 0
        vm.loadDeadline = .milliseconds(150)
        vm.silentSourceDeadline = .milliseconds(30)
        vm.freshLinks = { provider, _, _ in
            requests += 1
            try? await Task.sleep(for: .milliseconds(500))
            return LinksResponseDto(provider: provider, links: [self.freshLink("1")], subtitles: [])
        }
        vm.playResolved(details: series(), episode: episode(1), links: [link("only")], persistsProgress: true)
        await settle { vm.phase == .resolving }
        XCTAssertEqual(requests, 1, "the load deadline waits for the refresh already running")
        await settle { vm.activeLink?.url == self.freshLink("1").url }
        XCTAssertEqual(vm.phase, .loading)
        XCTAssertEqual(requests, 1)
    }

    /// F-009: just after waking, a failed silent last mirror is loaded once
    /// more. When that retry fails too, the refresh already running behind
    /// the mirror still decides the start: it is not lost or asked twice.
    func testASilentLastMirrorRetriedAfterWakingStillWaitsForItsRefresh() async throws {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.isOnline = { true }
        var settled = false
        vm.networkSettled = { settled }
        vm.wakeRetryDelay = .milliseconds(10)
        vm.loadDeadline = .seconds(30)
        vm.silentSourceDeadline = .milliseconds(30)
        var requests = 0
        vm.freshLinks = { provider, _, _ in
            requests += 1
            try? await Task.sleep(for: .milliseconds(400))
            return LinksResponseDto(provider: provider, links: [self.freshLink("1")], subtitles: [])
        }
        vm.playResolved(details: series(), episode: episode(1), links: [link("only")], persistsProgress: true)
        await settle { requests == 1 }
        let first = vm.loadRequest?.id
        vm.handlePlaybackError(reason: "loading_failed")
        await settle { vm.loadRequest?.id != first }
        XCTAssertEqual(vm.activeLink?.url, link("only").url, "the same mirror once more after waking")
        settled = true
        vm.handlePlaybackError(reason: "loading_failed")
        await settle { vm.activeLink?.url == self.freshLink("1").url }
        XCTAssertEqual(vm.phase, .loading)
        XCTAssertEqual(requests, 1, "the refresh already running, not a second one")
    }

    /// Fresh links fetched behind a silent last mirror that come back empty
    /// were this failure's refresh: the load deadline ends the start then,
    /// instead of asking the provider again.
    func testAnEmptyRefreshBehindASilentLastMirrorIsNotRepeatedAtTheDeadline() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        var requests = 0
        vm.loadDeadline = .milliseconds(200)
        vm.silentSourceDeadline = .milliseconds(30)
        vm.freshLinks = { provider, _, _ in
            requests += 1
            return LinksResponseDto(provider: provider, links: [], subtitles: [])
        }
        vm.playResolved(details: series(), episode: episode(1), links: [link("only")], persistsProgress: true)
        await settle { vm.phase == .failed }
        XCTAssertEqual(requests, 1, "one refresh for this failure")
    }

    /// A last mirror that opens while fresh links are on their way keeps
    /// loading; the links only join as mirrors behind it.
    func testFreshLinksThatArriveAfterTheSilentMirrorOpenedOnlyJoinAsMirrors() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        var requests = 0
        vm.loadDeadline = .seconds(30)
        vm.silentSourceDeadline = .milliseconds(30)
        vm.freshLinks = { provider, _, _ in
            requests += 1
            try? await Task.sleep(for: .milliseconds(200))
            return LinksResponseDto(provider: provider, links: [self.freshLink("1")], subtitles: [])
        }
        vm.playResolved(details: series(), episode: episode(1), links: [link("slow")], persistsProgress: true)
        await settle { requests == 1 }
        vm.handleStreamOpened()
        await settle { vm.session?.links.contains { $0.url == self.freshLink("1").url } == true }
        XCTAssertEqual(vm.activeLink?.url, link("slow").url, "the opened stream keeps loading")
        XCTAssertEqual(vm.phase, .loading)
    }

    /// A prepared episode whose link the site now refuses gets
    /// fresh links at once, not the other mirrors fetched at the same time;
    /// a link resolved just now walks its mirrors as before.
    func testAPreparedLinkTheSiteRefusesIsFetchedAgainNotItsStaleMirrors() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var requests: [String] = []
        vm.linksStream = { _, _ in AsyncThrowingStream { _ in } }
        vm.freshLinks = { provider, data, _ in
            requests.append(data)
            return LinksResponseDto(provider: provider, links: [self.freshLink("1")], subtitles: [])
        }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")], persistsProgress: false)
        vm.handlePlaybackRestart()
        vm.prepareNextEpisode(data: episode(2).data, links: [link("next"), link("next-mirror")])
        vm.playNextEpisode()
        await settle { vm.session?.episode == self.episode(2) && vm.phase == .loading }
        vm.handlePlaybackError(reason: "loading_failed/http_403")
        XCTAssertNil(vm.error)
        await settle { vm.activeLink?.url == self.freshLink("1").url }
        XCTAssertEqual(requests, [episode(2).data])

        // Resolved links that fail walk to the next mirror as before.
        vm.playResolved(details: series(), episode: episode(1), links: [link("b"), link("c")], persistsProgress: false)
        vm.handlePlaybackError(reason: "loading_failed/http_403")
        XCTAssertEqual(vm.activeLink?.name, "c")
        XCTAssertEqual(requests.count, 1)
    }

    /// Offline, a failed load neither walks the mirrors nor asks
    /// for fresh links, and a new start says so at once.
    func testOfflineAFailedLoadKeepsItsPlaceAndAStartSaysSoAtOnce() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var searches = 0
        vm.freshLinks = { provider, _, _ in searches += 1; return LinksResponseDto(provider: provider, links: [], subtitles: []) }
        vm.linksStream = { _, _ in searches += 1; return AsyncThrowingStream { _ in } }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a"), link("b")], persistsProgress: false)
        vm.isOnline = { false }
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(vm.phase, .failed)
        XCTAssertEqual(vm.error, "You're offline.")
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0, "no mirror was given up on")
        await vm.play(details: series(), episode: episode(2), preferences: .shared)
        XCTAssertEqual(vm.error, "You're offline.")
        XCTAssertEqual(searches, 0, "nothing was searched for")
    }

    /// Just after waking from sleep, a failed load tries the same
    /// mirror once more before moving on.
    func testJustAfterWakingAFailedLoadRetriesTheSameMirrorOnce() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.isOnline = { true }
        vm.networkSettled = { false }
        vm.wakeRetryDelay = .milliseconds(20)
        vm.playResolved(details: series(), episode: episode(1), links: [link("a"), link("b")], persistsProgress: false)
        let firstLoad = vm.loadRequest?.id
        vm.handlePlaybackError(reason: "loading_failed")
        await settle { vm.loadRequest?.id != firstLoad }
        XCTAssertEqual(vm.activeLink?.name, "a", "the same mirror again")
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(vm.activeLink?.name, "b", "then on as usual")
    }

    /// When the user's first-choice source was not among the
    /// links, the start carries on without a word on screen, whether or not
    /// the source was there. The log keeps it (player.usual_source_missing).
    func testAMissingUsualSourceShowsNoNotice() async {
        let preferences = UserPreferences.shared
        let saved = preferences.sourcePriority
        defer { preferences.sourcePriority = saved }
        preferences.sourcePriority = ["src-usual"]
        for offered in [["src-other"], ["src-other", "src-usual"]] {
            let vm = PlayerViewModel()
            var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
            vm.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
            let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: preferences) }
            await settle { feed != nil }
            for source in offered {
                let candidate = StreamLinkDto(url: "https://cdn.example/\(source).m3u8", name: source, source: source, quality: 1080, type: "video")
                feed?.yield(LinksStreamEventDto(type: "link", link: candidate, subtitle: nil, error: nil))
            }
            await settle { vm.phase == .loading }
            vm.handlePlaybackRestart()
            feed?.yield(LinksStreamEventDto(type: "done", link: nil, subtitle: nil, error: nil))
            await play.value
            XCTAssertEqual(vm.phase, .ready)
            XCTAssertNil(vm.notice, "offered \(offered): the player says nothing about sources")
            vm.close()
        }
    }

    func testVerifierFollowsTheActiveLinkAndIsReleasedOnEveryExit() async {
        let vm = PlayerViewModel()
        var started: [String] = [], stopped: [String] = []
        vm.startVerifier = { source, data in started.append("\(source)|\(data)"); return "job-\(started.count)" }
        vm.stopVerifier = { stopped.append($0) }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a", verifier: "keep-a"), link("b"), link("c", verifier: "keep-c")])
        await settle { started == ["src-a|keep-a"] }

        // Mirror switch to a link without keep-alive data: the old job stops, none starts.
        vm.failover(to: 1)
        await settle { stopped == ["job-1"] }
        XCTAssertEqual(started.count, 1)
        // A mirror that needs one gets its own.
        vm.failover(to: 2)
        await settle { started.count == 2 }
        XCTAssertEqual(started.last, "src-c|keep-c")
        vm.close()
        await settle { stopped == ["job-1", "job-2"] }
    }

    func testEngineRestartRestartsTheKeepAliveWithoutStoppingTheOldJob() async {
        // The old engine's job is gone; a new one starts on the new engine.
        let vm = PlayerViewModel()
        var started: [String] = [], stopped: [String] = []
        vm.startVerifier = { source, data in started.append("\(source)|\(data)"); return "job-\(started.count)" }
        vm.stopVerifier = { stopped.append($0) }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a", verifier: "keep-a")])
        await settle { started.count == 1 }
        vm.engineReconnected()
        await settle { started.count == 2 }
        XCTAssertEqual(started, ["src-a|keep-a", "src-a|keep-a"])
        XCTAssertTrue(stopped.isEmpty, "no stop is sent for a job the old engine took with it")
        vm.close()
        await settle { stopped == ["job-2"] }

        // A link without keep-alive data starts nothing.
        let plain = PlayerViewModel()
        var plainStarts = 0
        plain.startVerifier = { _, _ in plainStarts += 1; return "x" }
        plain.stopVerifier = { _ in }
        plain.playResolved(details: series(), episode: episode(1), links: [link("b")])
        plain.engineReconnected()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(plainStarts, 0)
        plain.close()
    }

    // MARK: The player keeps its provider's worker running

    func testThePlayerPinsItsProvidersWorkerUntilItCloses() async {
        let vm = PlayerViewModel()
        var pinned: [String] = [], unpinned: [String] = []
        vm.pinWorker = { provider in pinned.append(provider); return "pin-\(pinned.count)" }
        vm.unpinWorker = { unpinned.append($0) }
        vm.linksStream = { _, _ in AsyncThrowingStream { _ in } }
        let first = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        await settle { pinned == ["feature-test"] }
        let second = Task { await vm.play(details: self.series(), episode: self.episode(2), preferences: .shared) }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(pinned.count, 1, "the next episode of the same provider keeps the pin")
        vm.engineReconnected()
        await settle { pinned.count == 2 }
        XCTAssertTrue(unpinned.isEmpty, "the old engine took its pin with it")
        vm.close()
        await settle { unpinned == ["pin-2"] }
        first.cancel(); second.cancel()
    }

    func testAPinThatAnswersAfterTheWindowClosedIsReleased() async {
        let vm = PlayerViewModel()
        var release: CheckedContinuation<Void, Never>?
        var unpinned: [String] = []
        vm.pinWorker = { _ in
            await withCheckedContinuation { release = $0 }
            return "late-pin"
        }
        vm.unpinWorker = { unpinned.append($0) }
        vm.linksStream = { _, _ in AsyncThrowingStream { _ in } }
        let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        await settle { release != nil }
        vm.close()
        release?.resume()
        await settle { unpinned == ["late-pin"] }
        play.cancel()
    }

    func testPeriodicProgressFailuresAreReportedOncePerSession() async throws {
        // Each failed periodic write is logged; the banner appears once per session.
        struct Fault: Error, LocalizedError { var errorDescription: String? { "disk unavailable" } }
        let store = LibraryStore.shared
        store.persistenceFault = { boundary in if boundary == .mutationCommit { throw Fault() } }
        defer { store.persistenceFault = nil; AppState.shared.dismissTransientError() }
        let vm = PlayerViewModel()
        vm.startVerifier = { _, _ in nil }
        vm.stopVerifier = { _ in }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")])
        AppState.shared.dismissTransientError()
        var shown = 0
        for step in 1...4 {
            vm.handleProgress(elapsed: Double(step) * (PlayerViewModel.progressPersistInterval + 1), duration: 3000)
            if AppState.shared.transientError != nil { shown += 1; AppState.shared.dismissTransientError() }
        }
        XCTAssertEqual(shown, 1, "four failed periodic saves, one banner")
        store.persistenceFault = nil
        vm.close()
    }

    func testTrailersNeverStartAKeepAlive() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var started = 0
        vm.startVerifier = { _, _ in started += 1; return "job" }
        vm.stopVerifier = { _ in }
        vm.playResolved(details: series(), episode: nil, links: [link("t", verifier: "keep-t")], persistsProgress: false)
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(started, 0)
    }

    func testLateVerifierStartIsStoppedInsteadOfJoiningTheNewSession() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var stopped: [String] = []
        var pending: CheckedContinuation<String?, Error>?
        vm.startVerifier = { _, data in
            if data == "slow" { return try await withCheckedThrowingContinuation { pending = $0 } }
            return "job-fast"
        }
        vm.stopVerifier = { stopped.append($0) }
        vm.playResolved(details: series(), episode: episode(1), links: [link("slow", verifier: "slow"), link("fast", verifier: "fast")])
        await settle { pending != nil }
        vm.failover(to: 1)
        await settle { vm.session?.selectedLinkIndex == 1 }
        pending?.resume(returning: "job-late")
        await settle { stopped.contains("job-late") }
        vm.close()
        await settle { stopped.contains("job-fast") }
        XCTAssertEqual(Set(stopped), ["job-late", "job-fast"], "each started job is stopped exactly once")
        XCTAssertEqual(stopped.count, 2)
    }

    func testVerifierFailureRetriesWithinBoundsThenGivesUpQuietly() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var attempts = 0
        vm.verifierRetryDelays = [.milliseconds(5), .milliseconds(5)]
        vm.startVerifier = { _, _ in attempts += 1; throw URLError(.timedOut) }
        vm.stopVerifier = { _ in XCTFail("nothing was started") }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a", verifier: "keep")])
        await settle { attempts == 3 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(attempts, 3, "bounded: the first attempt plus two retries")
        XCTAssertNil(vm.notice, "logged, not announced")
        XCTAssertNotEqual(vm.phase, .failed, "playback itself is not failed by the keep-alive")
    }

    /// G saves a clean frame without stopping playback; the engine's reply
    /// files it in Unsorted with the title, episode and moment (ADR-0024).
    func testSavedStillIsFiledInUnsortedWithItsMoment() async throws {
        let (vm, fake) = start()
        defer { vm.close() }
        vm.handleProgress(elapsed: 754, duration: 1440)
        vm.saveStill()
        let failed = try XCTUnwrap(fake.stills.last, "the still goes to the engine, not the screenshot folder")
        vm.handleCommandReply(MpvCommandReply(kind: .still, error: "write failed", url: failed))
        XCTAssertEqual(vm.notice, "Couldn’t save the still.")
        XCTAssertNil(vm.savedStillID)

        vm.saveStill()
        XCTAssertEqual(fake.stills.count, 2)
        let target = try XCTUnwrap(fake.stills.last)
        XCTAssertTrue(fake.screenshots.isEmpty)
        XCTAssertEqual(target.pathExtension, "png")
        try GalleryFixture.png(width: 240, height: 100).write(to: target)
        vm.handleCommandReply(MpvCommandReply(kind: .still, error: nil, url: target))
        await settle { vm.savedStillID != nil }
        let id = try XCTUnwrap(vm.savedStillID)
        let store = LibraryStore.shared
        defer { try? store.deleteGalleryStill(id: id) }
        XCTAssertEqual(vm.notice, "Still saved to the Gallery")
        let still = try XCTUnwrap(store.galleryStill(id: id))
        XCTAssertEqual(still.title, "Feature")
        XCTAssertEqual(still.episodeLabel, "S1 · E1")
        XCTAssertEqual(still.timestamp, "12:34")
        XCTAssertEqual(still.pixelWidth, 240)
        XCTAssertEqual(still.pixelHeight, 100)
        XCTAssertTrue(still.canPlayFromHere)
        XCTAssertTrue(try store.galleryStills(in: .unsorted).contains { $0.id == id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.stillThumbnailURL(id: id).path))
        XCTAssertEqual(MpvCommandReply.Kind(rawValue: MpvCommandReply.tag(.still, sequence: 3) & 0xff), .still)
    }

    /// G pressed just before the player closes: once
    /// mpv's core is gone, a written frame is filed and a missing one is
    /// dropped, and a late reply files nothing twice.
    func testAStillAskedForAsThePlayerClosesIsFiledOrDropped() async throws {
        let (vm, fake) = start()
        defer { vm.close() }
        vm.handleProgress(elapsed: 61, duration: 1440)
        vm.saveStill()
        let written = try XCTUnwrap(fake.stills.last)
        try GalleryFixture.png(width: 240, height: 100).write(to: written)
        vm.saveStill()
        let lost = try XCTUnwrap(fake.stills.last)
        XCTAssertNotEqual(written, lost)

        vm.settleUnansweredStills(fromView: ObjectIdentifier(fake))
        let store = LibraryStore.shared
        let writtenID = written.deletingPathExtension().lastPathComponent
        let lostID = lost.deletingPathExtension().lastPathComponent
        await settle { (try? store.galleryStill(id: writtenID)) != nil }
        defer { try? store.deleteGalleryStill(id: writtenID) }
        XCTAssertNotNil(try store.galleryStill(id: writtenID), "a frame mpv wrote before closing is filed")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(try store.galleryStill(id: lostID), "a frame never written is not filed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lost.path))

        vm.handleCommandReply(MpvCommandReply(kind: .still, error: nil, url: written))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(try store.galleryStills(in: .all).filter { $0.id == writtenID }.count, 1, "a late reply files nothing twice")
        vm.settleUnansweredStills(fromView: ObjectIdentifier(fake))
        XCTAssertEqual(try store.galleryStills(in: .all).filter { $0.id == writtenID }.count, 1)
    }

    func testScreenshotAndFrameStepReachTheEngine() {
        let (vm, fake) = start()
        defer { vm.close() }
        vm.frameStep(forward: true)
        vm.frameStep(forward: false)
        XCTAssertEqual(fake.frameSteps, [true, false])
        vm.takeScreenshot()
        XCTAssertEqual(fake.screenshots.count, 1)
        XCTAssertEqual(fake.screenshots.first?.pathExtension, "png")
    }

    // MARK: Stream fit: one speed model for buffering, switching and quality

    /// The verdict a stall is judged by, from a 10 Mbit/s line to 1 Gbit/s.
    func testAStreamTellsASlowSourceFromASlowConnection() {
        // A 60 Mbit/s 4K stream from a source giving 16 Mbit/s.
        XCTAssertEqual(StreamFit(bitrate: 60e6, sourceRate: 2e6, networkRate: 5e6).verdict, .connectionSlow,
                       "on 40 Mbit/s nothing can carry it")
        XCTAssertEqual(StreamFit(bitrate: 60e6, sourceRate: 2e6, networkRate: 125e6).verdict, .sourceSlow,
                       "on 1 Gbit/s another source can")
        XCTAssertEqual(StreamFit(bitrate: 60e6, sourceRate: 10e6, networkRate: nil).verdict, .keepingUp)
        XCTAssertEqual(StreamFit(bitrate: 8e6, sourceRate: 0.5e6, networkRate: 1.25e6).verdict, .sourceSlow,
                       "a 1080p stream fits 10 Mbit/s")
        XCTAssertEqual(StreamFit(bitrate: 60e6, sourceRate: 2e6, networkRate: nil).verdict, .unknown, "no other host measured")
        XCTAssertEqual(StreamFit(bitrate: nil, sourceRate: 2e6, networkRate: 5e6).verdict, .unknown)
    }

    /// The buffer is sized from seconds of video, never below the standard
    /// 128 MiB: a fast line keeps at least what 1.2.0 kept, a line close to
    /// the stream as much as memory allows.
    func testTheBufferIsSizedForTheStreamAndTheConnection() {
        let ram: UInt64 = 16 << 30
        XCTAssertEqual(StreamFit(bitrate: 60e6, sourceRate: 125e6).bufferPlan(physicalMemory: ram),
                       .init(maxBytes: 256 << 20), "1 Gbit/s, 4K: 30 s of it")
        XCTAssertEqual(StreamFit(bitrate: 8e6, sourceRate: 1.25e6).bufferPlan(physicalMemory: ram),
                       .init(maxBytes: 128 << 20), "10 Mbit/s, 1080p: the standard buffer, over two minutes")
        // A 40 GB, two-hour film (44 Mbit/s) on 40 Mbit/s: the most memory allows.
        XCTAssertEqual(StreamFit(bitrate: 44e6, sourceRate: 5e6).bufferPlan(physicalMemory: ram),
                       .init(maxBytes: 1536 << 20))
        XCTAssertEqual(StreamFit(bitrate: 44e6, sourceRate: 5e6).bufferPlan(physicalMemory: 8 << 30).maxBytes, 1024 << 20,
                       "an eighth of memory at most")
        XCTAssertEqual(StreamFit(bitrate: nil, sourceRate: 5e6).bufferPlan(physicalMemory: ram), .standard)
        XCTAssertEqual(StreamFit(bitrate: 44e6, sourceRate: nil).bufferPlan(physicalMemory: ram), .standard)
    }

    func testAStepDownPicksTheBestQualityThatFits() {
        func q(_ quality: Int, _ name: String) -> StreamLinkDto {
            StreamLinkDto(url: "https://cdn/\(name).mp4", name: name, source: name, quality: quality, type: "video")
        }
        let links = [q(2160, "uhd"), q(1080, "fhd"), q(720, "hd"), q(1080, "fhd2")]
        func pick(_ network: Double?, excluding failed: Set<String> = []) -> Int? {
            StreamFit.lowerQualityIndex(in: links, current: 0, excluding: failed, bitrate: 60e6, networkRate: network)
        }
        XCTAssertEqual(pick(5e6), 1, "1080p fits 40 Mbit/s; ties go to the better ranked link")
        XCTAssertEqual(pick(1.1e6), 2, "only 720p fits 8.8 Mbit/s")
        XCTAssertEqual(pick(0.1e6), 1, "nothing fits: the next lower quality")
        XCTAssertEqual(pick(nil), 1)
        XCTAssertEqual(pick(5e6, excluding: [links[1].url]), 3, "a failed link is skipped")
        XCTAssertNil(StreamFit.lowerQualityIndex(in: links, current: 2, excluding: [], bitrate: 60e6, networkRate: 5e6))
    }

    /// F-014: CloudStream marks an unknown quality as 400; it is no step
    /// down from 1080p. Among equal qualities the source that played comes first.
    func testAStepDownSkipsUnknownQualityAndKeepsTheSource() {
        func q(_ quality: Int, _ name: String, _ source: String) -> StreamLinkDto {
            StreamLinkDto(url: "https://cdn/\(name).mp4", name: name, source: source, quality: quality, type: "video")
        }
        let links = [q(1080, "a", "one"), q(400, "unknown", "two"), q(720, "b", "two"), q(720, "c", "one")]
        XCTAssertEqual(StreamFit.lowerQualityIndex(in: links, current: 0, excluding: [], bitrate: nil, networkRate: nil), 3)
        XCTAssertNil(StreamFit.lowerQualityIndex(in: [links[0], links[1]], current: 0, excluding: [], bitrate: nil, networkRate: nil))
        XCTAssertNil(StreamFit.lowerQualityIndex(in: links, current: 1, excluding: [], bitrate: nil, networkRate: nil),
                     "from an unknown quality nothing is known to be lower")
    }

    /// F-004: with no lower link, an HLS stream is asked for a lower variant
    /// of itself, where it is; a step that finds none is not repeated.
    func testAnHLSStreamWithNoLowerLinkStepsDownAVariant() async throws {
        let vm = PlayerViewModel()
        defer { vm.close() }
        let hls = StreamLinkDto(url: "https://cdn/master.m3u8", name: "H", source: "h", quality: 1080, type: "M3U8")
        vm.playResolved(details: series(), episode: episode(1), links: [hls], persistsProgress: false)
        vm.videoView = FakeTransport()
        vm.handlePlaybackRestart()
        vm.isOnline = { true }
        vm.starvationPolicy = .init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(100))
        slowFit(vm, otherHost: 1_000_000) // 8 Mbit/s seen anywhere, a 12 Mbit/s stream
        let first = vm.loadRequest?.id
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNotEqual(vm.loadRequest?.id, first, "loaded again")
        XCTAssertEqual(vm.activeLink?.url, hls.url, "the same source")
        XCTAssertEqual(vm.loadRequest?.hlsBitrate, 3_333_333, "capped at what this source delivers")
        XCTAssertTrue(vm.notice?.contains("lower one") == true, vm.notice ?? "no notice")

        let stepped = vm.loadRequest?.id
        vm.handlePlaybackRestart()
        vm.handleBitrate("video-bitrate", 12_000_000) // still the same: no lower variant
        vm.handleCacheSpeed(500_000)
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.loadRequest?.id, stepped, "held, not reloaded again")
    }

    func testOnlyARecentRateFromAnotherHostCounts() {
        let speed = ConnectionSpeed()
        let now = ContinuousClock.now
        speed.record(host: "a", bytesPerSecond: 5e6, now: now)
        speed.record(host: "a", bytesPerSecond: 4e6, now: now)
        speed.record(host: "b", bytesPerSecond: 2e6, now: now)
        XCTAssertEqual(speed.rate(of: "a", now: now), 5e6, "an ordinary swing does not lower the best")
        XCTAssertEqual(speed.bestRate(excluding: "a", now: now), 2e6)
        XCTAssertNil(speed.bestRate(now: now + .seconds(21 * 60)), "old rates describe another connection")
    }

    /// F-001: a line that slows (an evening's congestion, another network)
    /// must not leave the old, faster rate in charge for 20 minutes.
    func testAConnectionThatSlowsReplacesItsOldRate() {
        let speed = ConnectionSpeed()
        let now = ContinuousClock.now
        speed.record(host: "a", bytesPerSecond: 5e6, now: now)
        speed.record(host: "a", bytesPerSecond: 2e6, now: now + .seconds(60))
        XCTAssertEqual(speed.rate(of: "a", now: now + .seconds(60)), 2e6, "under half the best: the line got slower")
        speed.record(host: "a", bytesPerSecond: 6e6, now: now + .seconds(90))
        XCTAssertEqual(speed.rate(of: "a", now: now + .seconds(90)), 6e6, "a faster rate always counts")
    }

    /// F-002: a full buffer reads only as fast as playback drains it, so a
    /// rate read while mpv's reader rests is not the connection's.
    func testOnlyARateReadFlatOutIsKept() async throws {
        let (vm, _) = startWithMirrors()
        defer { vm.close() }
        let speed = ConnectionSpeed()
        vm.connectionSpeed = speed
        vm.rateSampling = .init(busyFor: .milliseconds(20), span: .milliseconds(60))
        vm.handleCacheIdle(true)
        for rate in [300_000.0, 310_000, 290_000, 305_000] {
            vm.handleCacheSpeed(rate)
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNil(speed.rate(of: "cdn"), "a resting reader measures the stream, not the line")
        vm.handleCacheIdle(false)
        try await Task.sleep(for: .milliseconds(40))
        for rate in [5e6, 5.2e6, 4.8e6, 5e6] {
            vm.handleCacheSpeed(rate)
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(speed.rate(of: "cdn") ?? 0, 5e6, accuracy: 0.3e6, "read while fetching flat out")
    }

    /// A timeline preview downloads over its own connection. On a slow line
    /// it took the data a starting or buffering video was waiting for.
    func testPreviewsLeaveTheLineToAVideoThatNeedsIt() {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.playResolved(details: series(), episode: episode(1), links: [
            StreamLinkDto(url: "https://cdn/a.mp4", name: "A", source: "a", quality: 1080, type: "video"),
        ], persistsProgress: false)
        vm.videoView = FakeTransport()
        let previews = vm.scrubPreviews
        vm.handleSeekableRanges([PlaybackRange(start: 0, end: 60)])
        XCTAssertEqual(previews.pace, .held, "no first frame yet")
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 100, duration: 1440)
        let paces: [(end: Double, pace: ScrubPreviewStore.Pace)] = [
            (102, .resting(.seconds(2))), (105, .resting(.milliseconds(400))), (112, .free),
        ]
        for (end, pace) in paces {
            vm.handleSeekableRanges([PlaybackRange(start: 90, end: end)])
            XCTAssertEqual(previews.pace, pace, "\(end - 100) s in hand")
        }
        vm.handleBuffering(true)
        XCTAssertEqual(previews.pace, .held, "a video that buffers needs the whole line")
        vm.handleBuffering(false)
        XCTAssertEqual(previews.pace, .free)
        vm.seek(to: 900)
        XCTAssertEqual(previews.pace, .resting(.seconds(2)), "nothing is known to be buffered at the new place")
        vm.handleCacheIdle(true)
        XCTAssertEqual(previews.pace, .free, "a full buffer leaves the line free, however short it is in seconds")
    }

    private func slowFit(_ vm: PlayerViewModel, otherHost: Double?) {
        let speed = ConnectionSpeed()
        if let otherHost { speed.record(host: "elsewhere.example", bytesPerSecond: otherHost) }
        vm.connectionSpeed = speed
        vm.handleBitrate("video-bitrate", 12_000_000)
        vm.handleCacheSpeed(500_000) // 4 Mbit/s for a 12 Mbit/s stream
    }

    /// A measured rate is a lower bound, so one other source is tried first;
    /// when that one starves too and nothing seen here carries the stream,
    /// a lower quality plays instead of more sources.
    func testAConnectionTooSlowForTheStreamStepsDownInsteadOfLeavingTheSource() async throws {
        let vm = PlayerViewModel()
        vm.showWindow = { _, _ in }
        defer { vm.close() }
        let links = [
            StreamLinkDto(url: "https://one.example/a.mp4", name: "A", source: "a", quality: 1080, type: "video"),
            StreamLinkDto(url: "https://two.example/b.mp4", name: "B", source: "b", quality: 1080, type: "video"),
            StreamLinkDto(url: "https://two.example/b720.mp4", name: "B", source: "b", quality: 720, type: "video"),
        ]
        vm.playResolved(details: series(), episode: episode(1), links: links, persistsProgress: false)
        vm.videoView = FakeTransport()
        vm.isOnline = { true }
        vm.starvationPolicy = .init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(100))
        vm.handlePlaybackRestart()
        slowFit(vm, otherHost: 1_000_000) // the best seen anywhere: 8 Mbit/s
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1, "another host is tried once")
        XCTAssertNil(vm.notice)

        vm.handlePlaybackRestart()
        vm.handleBitrate("video-bitrate", 12_000_000)
        vm.handleCacheSpeed(500_000)
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 2, "then 720p of the stream")
        XCTAssertEqual(vm.untriedLinkIndex, 1, "the source is not marked failed")
        XCTAssertTrue(vm.notice?.contains("720p") == true, vm.notice ?? "no notice")
    }

    /// A fast line learns mostly its slow hosts. A slow rate seen on one
    /// host neither caps HLS on another nor stops a switch to a faster host.
    func testASlowHostSeenEarlierLimitsNoOtherHost() async throws {
        let speed = ConnectionSpeed()
        speed.record(host: "slow.example", bytesPerSecond: 500_000) // 4 Mbit/s, server-limited
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.connectionSpeed = speed
        let hls = StreamLinkDto(url: "https://fast.example/master.m3u8", name: "H", source: "h", quality: 1080, type: "M3U8")
        vm.playResolved(details: series(), episode: episode(1), links: [hls], persistsProgress: false)
        XCTAssertNil(vm.loadRequest?.hlsBitrate, "the top variant: this host is not measured")

        let (switching, _) = startStarving(.init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(100)))
        defer { switching.close() }
        slowFit(switching, otherHost: 500_000)
        switching.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(switching.session?.selectedLinkIndex, 1, "the next source is tried, not a lower quality")
        XCTAssertNil(switching.untriedLinkIndex, "the starved source counts as failed: it was left, not stepped down")
        XCTAssertNil(switching.notice)
    }

    /// With no other source and nothing measured, a starving HLS stream
    /// still steps down a variant instead of stalling again and again.
    func testASingleLinkWithNothingMeasuredStepsDown() async throws {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.connectionSpeed = ConnectionSpeed()
        let hls = StreamLinkDto(url: "https://cdn/only.m3u8", name: "H", source: "h", quality: 1080, type: "M3U8")
        vm.playResolved(details: series(), episode: episode(1), links: [hls], persistsProgress: false)
        vm.videoView = FakeTransport()
        vm.handlePlaybackRestart()
        vm.isOnline = { true }
        vm.starvationPolicy = .init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(100))
        vm.handleBitrate("video-bitrate", 20_000_000)
        vm.handleCacheSpeed(1_000_000) // 8 Mbit/s for a 20 Mbit/s stream
        let first = vm.loadRequest?.id
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNotEqual(vm.loadRequest?.id, first, "loaded again, lower")
        XCTAssertEqual(vm.loadRequest?.hlsBitrate, 6_666_666, "what this source delivers")

        // A step belongs to its play; the next play starts at the top variant.
        vm.playResolved(details: series(), episode: episode(1), links: [hls], persistsProgress: false)
        XCTAssertNil(vm.loadRequest?.hlsBitrate)
    }

    func testASourceSlowerThanTheConnectionIsLeftSilently() async throws {
        let (vm, _) = startStarving(.init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(100)))
        defer { vm.close() }
        slowFit(vm, otherHost: 5_000_000) // another host gave 40 Mbit/s
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1)
        XCTAssertNil(vm.untriedLinkIndex, "the starved source counts as failed")
        XCTAssertNil(vm.notice)
    }

    func testWithNoLowerQualityASlowConnectionHolds() async throws {
        let vm = PlayerViewModel()
        vm.showWindow = { _, _ in }
        defer { vm.close() }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a"), link("b")], persistsProgress: false)
        vm.videoView = FakeTransport()
        vm.handlePlaybackRestart()
        vm.isOnline = { true }
        vm.starvationPolicy = .init(settle: .zero, starvedTotal: .seconds(60), window: .seconds(120), long: .milliseconds(100))
        slowFit(vm, otherHost: 1_000_000)
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1, "one other source is tried")
        XCTAssertNil(vm.notice)
        vm.handlePlaybackRestart()
        vm.handleBitrate("video-bitrate", 12_000_000)
        vm.handleCacheSpeed(500_000)
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1, "then every source would starve the same way")
        XCTAssertNil(vm.notice, "the picture says that it waits")
    }

    func testTheBufferFollowsTheStreamOnlyWhenItsPlanChanges() {
        let (vm, fake) = startWithMirrors()
        defer { vm.close() }
        let speed = ConnectionSpeed()
        speed.record(host: "cdn", bytesPerSecond: 5_000_000)
        vm.connectionSpeed = speed
        vm.handleBitrate("video-bitrate", 44_000_000)
        vm.handleBitrate("video-bitrate", 44_000_000)
        XCTAssertEqual(fake.bufferPlans, [StreamFit(bitrate: 44e6, sourceRate: 5e6).bufferPlan()])
    }

    func testChangingTheAudioTrackIsNotStarvation() async throws {
        let (vm, _) = startStarving(.init(settle: .milliseconds(300), starvedTotal: .milliseconds(100), window: .seconds(60), long: .seconds(60)))
        defer { vm.close() }
        try await Task.sleep(for: .milliseconds(400)) // the load's settle time is over
        vm.selectAudioTrack(2) // mpv reloads at the current position
        vm.handleBuffering(true)
        try await Task.sleep(for: .milliseconds(200))
        vm.handleBuffering(false)
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0, "the reload's buffering is a seek's")
    }

    // MARK: A source the user picks that the site refuses

    private func pickRefused(persists: Bool, fresh: [StreamLinkDto], extra: [StreamLinkDto] = [], title: String = "u/feature-pick",
                             searched: @escaping @MainActor () -> Void = {}) -> PlayerViewModel {
        let vm = PlayerViewModel()
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.freshLinks = { provider, _, _ in
            searched()
            return LinksResponseDto(provider: provider, links: fresh, subtitles: [])
        }
        // Its own title: the pick is remembered for the title, and that memory
        // must not reorder the links of other tests that play "u/feature".
        vm.playResolved(details: series(url: title), episode: episode(1), links: [link("a"), link("b"), link("c")] + extra,
                        persistsProgress: persists)
        vm.videoView = FakeTransport()
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 600, duration: 1440)
        vm.selectMirror(1)
        vm.handlePlaybackError(reason: "loading_failed/http_403")
        return vm
    }

    /// A link the user just picked was fetched moments ago: a refusal is not
    /// an expiry, so there is no new search of the whole provider, and the
    /// source that played comes back at once, where it was.
    func testARefusedPickGoesBackAtOnceWithoutSearchingAgain() {
        var searches = 0
        let vm = pickRefused(persists: true, fresh: [freshLink("x")]) { searches += 1 }
        defer { vm.close() }
        XCTAssertEqual(vm.activeLink?.name, "a", "back to what played, not on to c")
        XCTAssertEqual(vm.loadRequest?.startAt, 600)
        XCTAssertEqual(searches, 0)
        XCTAssertTrue(vm.notice?.contains("back on") == true, vm.notice ?? "no notice")
    }

    func testARefusedPickTriesItsSourcesOtherLinkFirst() {
        let other = StreamLinkDto(url: "https://cdn/b-720.mp4", name: "b", source: "src-b", quality: 720, type: "video")
        // A title of its own: a pick remembered by another test would reorder its links.
        let vm = pickRefused(persists: true, fresh: [], extra: [other], title: "u/feature-pick-\(UUID().uuidString)")
        defer { vm.close() }
        XCTAssertEqual(vm.activeLink?.url, other.url, "the source the user picked, through its other link")
        XCTAssertEqual(vm.loadRequest?.startAt, 600)
        vm.handlePlaybackError(reason: "loading_failed/http_403")
        XCTAssertEqual(vm.activeLink?.name, "a", "then back to what played")
        XCTAssertEqual(vm.loadRequest?.startAt, 600)
    }

    func testAPickThatCannotBeFetchedAgainGoesBack() {
        let vm = pickRefused(persists: false, fresh: [])
        defer { vm.close() }
        XCTAssertEqual(vm.activeLink?.name, "a")
        XCTAssertEqual(vm.loadRequest?.startAt, 600)
    }

    /// A busy site ("too many requests") is tried once more after a pause,
    /// then the walk skips that site's other mirrors.
    func testABusySiteIsTriedOnceMoreThenAnotherSite() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.rateLimitRetryDelay = .milliseconds(10)
        let busy = [link("a"), link("b")]
        let elsewhere = StreamLinkDto(url: "https://elsewhere/c.mp4", name: "c", source: "src-c", quality: 1080, type: "video")
        vm.playResolved(details: series(url: "u/feature-busy"), episode: episode(1), links: busy + [elsewhere], persistsProgress: false)
        vm.videoView = FakeTransport()
        let first = vm.loadRequest?.id
        vm.handlePlaybackError(reason: "loading_failed/http_429")
        await settle { vm.loadRequest?.id != first }
        XCTAssertEqual(vm.activeLink?.name, "a", "the same link, once more")
        vm.handlePlaybackError(reason: "loading_failed/http_429")
        XCTAssertEqual(vm.activeLink?.name, "c", "then another site, not the busy site's next mirror")
    }

    func testAPlayingSourceTheSiteNowRefusesIsFetchedAgain() async {
        let freshA = StreamLinkDto(url: "https://cdn/a-fresh.mp4", name: "a", source: "src-a", quality: 1080, type: "video")
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.freshLinks = { provider, _, _ in LinksResponseDto(provider: provider, links: [freshA], subtitles: []) }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a"), link("b")], persistsProgress: true)
        vm.videoView = FakeTransport()
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 900, duration: 1440)
        vm.handlePlaybackError(reason: "loading_failed/http_403")
        await settle { vm.activeLink?.url == freshA.url }
        XCTAssertEqual(vm.loadRequest?.startAt, 900)
    }
}

@MainActor
final class UnseekableResumeTests: XCTestCase {
    private func movie() -> DetailsDto {
        DetailsDto(provider: "fixture", url: "u/unseekable", name: "Fixture", type: "movie", posterUrl: nil, backgroundPosterUrl: nil,
                   logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [],
                   contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
    }

    /// Mirrors that all report `seekable = false` used to fail over one after
    /// another (the `player.unseekable_failover` cascade). One hop is allowed;
    /// after that the source plays from the start and the user is told.
    func testUnseekableResumeFailsOverOnceThenStartsOver() {
        let vm = PlayerViewModel()
        let links = (0..<4).map { StreamLinkDto(url: "https://cdn\($0)/a.mp4", name: "M\($0)", source: "s\($0)", quality: 1080, type: "video") }
        vm.playResolved(details: movie(), episode: nil, links: links, resumeAt: 300, persistsProgress: false)
        let fake = FakeTransport()
        vm.videoView = fake
        defer { withExtendedLifetime(fake) { vm.close() } }
        XCTAssertEqual(vm.loadRequest?.startAt, 300)

        vm.handleSeekable(false)
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1, "the first unseekable mirror may hand over to the next")
        XCTAssertEqual(vm.loadRequest?.startAt, 300, "…keeping the resume point")

        vm.handleSeekable(false)
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1, "a second unseekable report must not cascade through the list")
        XCTAssertEqual(vm.notice, "Starting from the beginning")
        vm.handleSeekable(false)
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1)
    }
}

/// Guards found inside the sprint's player work: each one is a way playback
/// used to advance, switch or count down when it should not have.
@MainActor
final class PlayerGuardTests: XCTestCase {
    private var savedCountdown = 10
    private var savedContinuous = true

    override func setUp() async throws {
        savedCountdown = UserPreferences.shared.nextEpisodeCountdown
        savedContinuous = UserPreferences.shared.continuousPlayback
        UserPreferences.shared.nextEpisodeCountdown = 10
        UserPreferences.shared.continuousPlayback = true
    }

    override func tearDown() async throws {
        UserPreferences.shared.nextEpisodeCountdown = savedCountdown
        UserPreferences.shared.continuousPlayback = savedContinuous
    }

    private func episode(_ n: Int) -> EpisodeDto {
        EpisodeDto(data: "guard-ep-\(n)", name: "Ep \(n)", season: 1, episode: n, posterUrl: nil, description: nil, score: nil, date: nil, runTimeMinutes: 24, audio: nil)
    }

    private func series() -> DetailsDto {
        DetailsDto(provider: "guard-test", url: "u/guard", name: "Guard", type: "TvSeries", posterUrl: nil, backgroundPosterUrl: nil,
                   logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
                   comingSoon: false, episodes: [episode(1), episode(2), episode(3)], movieData: nil)
    }

    private func link(_ name: String, quality: Int = 1080) -> StreamLinkDto {
        StreamLinkDto(url: "https://cdn/\(name).mp4", name: name, source: "src-\(name)", quality: quality, type: "video")
    }

    private func settle(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "player fixture did not reach the expected state")
    }

    func testALateErrorAfterEveryMirrorFailedChangesNothing() {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a"), link("b")], persistsProgress: false)
        vm.handlePlaybackError()
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1)
        vm.handlePlaybackError()
        XCTAssertEqual(vm.phase, .failed)
        let request = vm.loadRequest?.id
        // The engine reports the same dead file once more.
        vm.handlePlaybackError()
        vm.handlePlaybackRestart()
        XCTAssertEqual(vm.phase, .failed, "a late report must not bring a failed session back")
        XCTAssertEqual(vm.loadRequest?.id, request)
        XCTAssertEqual(vm.session?.selectedLinkIndex, 1)
    }

    /// The error card says one plain thing; the detail is for the log.
    func testTheErrorCardSaysOnePlainLine() {
        XCTAssertEqual(PlayerViewModel.failureMessage(offline: true, live: false), "You're offline.")
        XCTAssertEqual(PlayerViewModel.failureMessage(offline: true, live: true), "You're offline.")
        XCTAssertEqual(PlayerViewModel.failureMessage(offline: false, live: true), "This channel isn't available right now.")
        XCTAssertEqual(PlayerViewModel.failureMessage(offline: false, live: false), "This video can't play right now.")

        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")], persistsProgress: false)
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(vm.phase, .failed)
        XCTAssertEqual(vm.error, "This video can't play right now.")
        XCTAssertNotNil(vm.errorDetail)
        XCTAssertTrue(vm.canRetry)
    }

    private func foundNothing(_ code: String = "provider_no_data", retryable: Bool = false, status: Int? = nil,
                              message: String = "The provider returned no data for this operation.") -> LinksStreamEventDto {
        var event = LinksStreamEventDto(type: "done", link: nil, subtitle: nil, error: nil)
        event.failures = [OperationFailureDto(code: code, stage: "extraction", requestId: "r", publicMessage: message, retryable: retryable,
                                              installationId: nil, providerId: nil, redactedCause: nil, remoteStatus: status, elapsedMs: 1)]
        return event
    }

    /// A site that turns a lookup away for a moment gets a second one before
    /// the error card, which then says why in its one line.
    func testAQuickSearchThatFoundNothingIsAskedOnceMore() async {
        for playsAfterwards in [true, false] {
            let vm = PlayerViewModel()
            defer { vm.close() }
            vm.isOnline = { true }
            vm.giveUp.emptyLookupWait = .milliseconds(50)
            var searches = 0
            let nothing = foundNothing(), found = link("a")
            vm.linksStream = { _, _ in
                searches += 1
                let plays = playsAfterwards && searches == 2
                return AsyncThrowingStream { feed in
                    if plays { feed.yield(LinksStreamEventDto(type: "link", link: found, subtitle: nil, error: nil)) }
                    else { feed.yield(nothing) }
                    feed.finish()
                }
            }
            let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
            defer { play.cancel() }
            await settle { vm.session != nil || vm.phase == .failed }
            XCTAssertEqual(searches, 2)
            XCTAssertEqual(vm.session != nil, playsAfterwards)
            if !playsAfterwards { XCTAssertEqual(vm.error, "The provider has nothing to play here right now.") }
        }
    }

    func testASearchThatWouldFailTheSameWayIsNotRepeated() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.isOnline = { true }
        vm.giveUp.emptyLookupWait = .milliseconds(50)
        var searches = 0
        let message = "This provider only offered torrent sources, which aren't supported on Mac."
        let unsupported = foundNothing("unsupported_sources", message: message)
        vm.linksStream = { _, _ in
            searches += 1
            return AsyncThrowingStream { $0.yield(unsupported); $0.finish() }
        }
        let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        defer { play.cancel() }
        await settle { vm.phase == .failed }
        XCTAssertEqual(searches, 1)
        XCTAssertEqual(vm.error, message)
    }

    func testClosingWhileItWaitsToAskAgainEndsTheSearch() async throws {
        let vm = PlayerViewModel()
        vm.isOnline = { true }
        vm.giveUp.emptyLookupWait = .milliseconds(300)
        var searches = 0
        let nothing = foundNothing()
        vm.linksStream = { _, _ in
            searches += 1
            return AsyncThrowingStream { $0.yield(nothing); $0.finish() }
        }
        let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        defer { play.cancel() }
        await settle { searches == 1 }
        try await Task.sleep(for: .milliseconds(50))
        vm.close()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(searches, 1)
        XCTAssertEqual(vm.phase, .idle)
        XCTAssertNil(vm.error)
    }

    func testWhichEmptySearchesAreAskedAgainAndWhatTheCardSays() {
        func lookup(_ code: String, retryable: Bool = false, status: Int? = nil) -> EmptyLookup {
            EmptyLookup(foundNothing(code, retryable: retryable, status: status).failures![0])
        }
        func again(_ lookup: EmptyLookup, after seconds: Int = 2) -> Bool { lookup.isWorthAnotherLook(after: .seconds(seconds), within: .seconds(10)) }
        XCTAssertTrue(again(lookup("provider_no_data")))
        XCTAssertFalse(again(lookup("provider_no_data"), after: 12), "it had its time")
        XCTAssertTrue(again(lookup("remote_http_failure", retryable: true, status: 503)))
        XCTAssertFalse(again(lookup("remote_http_failure", retryable: true, status: 429)), "a busy site is left alone")
        XCTAssertFalse(again(lookup("remote_http_failure", status: 404)))
        XCTAssertFalse(again(EmptyLookup(detail: "Unknown")))
        XCTAssertEqual(lookup("remote_http_failure", status: 503).message, "The provider’s site answered with an error (503).")
        XCTAssertEqual(lookup("dns_failure").message, "The provider’s site couldn’t be found.")
        XCTAssertNil(lookup("worker_terminated").message, "nothing the person can make sense of")
        XCTAssertNil(EmptyLookup(detail: "Unknown").message)
    }

    /// Try Again goes to a source that has not had its turn before it loads
    /// the failed one again.
    func testTryAgainPrefersASourceNotTriedYet() {
        let vm = PlayerViewModel()
        let fake = FakeTransport()
        defer { vm.close() }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a"), link("b")], persistsProgress: false)
        vm.videoView = fake
        vm.selectMirror(1) // the user's pick, before a had its turn
        vm.handlePlaybackError()
        XCTAssertEqual(vm.phase, .failed)
        vm.retryPlayback()
        XCTAssertEqual(vm.activeLink?.name, "a", "the source not tried yet comes first")
        XCTAssertNil(vm.error)
        vm.handlePlaybackError() // a fails too: b already failed, so it is not loaded again
        XCTAssertEqual(vm.phase, .failed)
        XCTAssertEqual(vm.activeLink?.name, "a")
        vm.retryPlayback()
        XCTAssertEqual(vm.phase, .loading, "with every source tried, the same one is loaded again")
        XCTAssertEqual(vm.activeLink?.name, "a")
    }

    /// Close on the error card closes the player, with or without a session.
    func testCloseOnTheErrorCardClosesThePlayer() {
        let vm = PlayerViewModel()
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")], persistsProgress: false)
        vm.handlePlaybackError()
        XCTAssertNotNil(vm.error)
        vm.closeAfterError()
        XCTAssertNil(vm.error)
        XCTAssertNil(vm.session)
        XCTAssertEqual(vm.phase, .idle)
    }

    func testRetryLoadsTheSameSourceAgain() {
        let vm = PlayerViewModel()
        let fake = FakeTransport()
        defer { vm.close() }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")], persistsProgress: false)
        vm.videoView = fake
        vm.handlePlaybackError()
        XCTAssertEqual(vm.phase, .failed)
        let failed = vm.loadRequest?.id ?? 0
        vm.retryPlayback()
        XCTAssertEqual(vm.phase, .loading)
        XCTAssertNil(vm.error)
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0)
        XCTAssertGreaterThan(vm.loadRequest?.id ?? 0, failed)
        XCTAssertEqual(fake.playing, true)
    }

    func testUpNextCountdownDoesNotRunWhileTheVideoIsNotMoving() async throws {
        let vm = PlayerViewModel()
        let fake = FakeTransport()
        defer { vm.close() }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")])
        vm.videoView = fake
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 1436, duration: 1440)
        XCTAssertNotNil(vm.upNext)
        vm.handleBuffering(true)
        let frozen = vm.upNextRemaining
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(vm.upNextRemaining, frozen, "a stalled stream must not cut to the next episode")
        vm.handleBuffering(false)
        await settle { vm.upNextRemaining < frozen }
    }

    func testOneEpisodeTransitionAtATimeAndTheLatestPickWins() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var resolved: [String] = []
        vm.linksStream = { _, data in
            resolved.append(data)
            return AsyncThrowingStream { _ in } // never answers: the player stays resolving
        }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")], persistsProgress: false)
        vm.handlePlaybackRestart()
        // The end of the file, the countdown and a click, all in one moment.
        vm.playNextEpisode()
        XCTAssertEqual(vm.phase, .resolving, "claimed before any task ran")
        vm.playNextEpisode()
        vm.playEpisode(episode(2))
        await settle { !resolved.isEmpty }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(resolved, [episode(2).data], "one resolution for three requests")
        // A different episode picked while that resolves replaces it.
        vm.playEpisode(episode(3))
        await settle { resolved.count == 2 }
        XCTAssertEqual(resolved.last, episode(3).data)
        XCTAssertTrue(vm.displayTitle.contains("E3"), vm.displayTitle)
    }

    func testOutgoingFileTicksAreIgnoredWhileTheNextEpisodeResolves() {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.linksStream = { _, _ in AsyncThrowingStream { _ in } }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")], persistsProgress: false)
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 100, duration: 1440)
        vm.playNextEpisode()
        vm.handleProgress(elapsed: 1439, duration: 1440)
        XCTAssertEqual(vm.elapsed, 100, "the old file's clock no longer moves the model")
        XCTAssertNil(vm.upNext)
    }

    // MARK: No grace period before a usable first link

    func testAUsableFirstLinkStartsAtOnceAndABetterOneReplacesItBeforeTheFirstFrame() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        vm.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
        let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        defer { play.cancel() }
        await settle { feed != nil }
        func send(_ link: StreamLinkDto) { feed?.yield(LinksStreamEventDto(type: "link", link: link, subtitle: nil, error: nil)) }
        let sent = ContinuousClock.now
        send(link("first", quality: 720))
        await settle { vm.session != nil }
        XCTAssertLessThan(ContinuousClock.now - sent, vm.giveUp.betterFirstLinkWait, "no grace period for a usable first link")
        send(link("low", quality: 360))
        await settle { vm.session?.links.count == 2 }
        XCTAssertEqual(vm.activeLink?.name, "first", "a link that ranks lower only joins the list")
        send(link("best", quality: 1080))
        await settle { vm.activeLink?.name == "best" }
        XCTAssertEqual(vm.session?.links.map(\.name), ["best", "first", "low"], "the replaced link stays as an untried mirror")
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0)
        XCTAssertEqual(vm.phase, .loading)
        XCTAssertNil(vm.notice, "nothing has played: the switch is silent")
        vm.handlePlaybackRestart() // the first frame
        send(link("top", quality: 2160))
        await settle { vm.session?.links.count == 4 }
        XCTAssertEqual(vm.activeLink?.name, "best", "after the first frame a better link only joins the list")
        XCTAssertEqual(vm.session?.links.map(\.name), ["best", "top", "first", "low"])
    }

    func testABetterLinkAfterTheSwitchWindowOnlyJoinsTheList() async throws {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.startSwitchWindow = .milliseconds(200)
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        vm.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
        let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        defer { play.cancel() }
        await settle { feed != nil }
        func send(_ link: StreamLinkDto) { feed?.yield(LinksStreamEventDto(type: "link", link: link, subtitle: nil, error: nil)) }
        send(link("first", quality: 720))
        await settle { vm.session != nil }
        try await Task.sleep(for: .milliseconds(300))
        send(link("best", quality: 1080))
        await settle { vm.session?.links.count == 2 }
        XCTAssertEqual(vm.activeLink?.name, "first", "still loading, but the window has closed")
        XCTAssertEqual(vm.session?.links.map(\.name), ["first", "best"])
    }

    func testALinkThatArrivesLateJoinsTheUntriedMirrorsInRankOrder() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        vm.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
        let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        defer { play.cancel() }
        await settle { feed != nil }
        func send(_ link: StreamLinkDto) { feed?.yield(LinksStreamEventDto(type: "link", link: link, subtitle: nil, error: nil)) }
        send(link("first", quality: 720))
        await settle { vm.session != nil }
        vm.handlePlaybackRestart() // the first frame: later links only join the list
        send(link("low", quality: 360))
        send(link("best", quality: 1080))
        send(link("first", quality: 720)) // the provider repeats one
        await settle { vm.session?.links.count == 3 }
        XCTAssertEqual(vm.session?.links.map(\.name), ["first", "best", "low"], "playing source first, then the rest as ranked")
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0)
        // Every mirror so far fails while the provider is still answering.
        vm.handlePlaybackError(); vm.handlePlaybackError(); vm.handlePlaybackError()
        XCTAssertEqual(vm.phase, .failed)
        send(link("late", quality: 480))
        await settle { vm.phase == .loading }
        XCTAssertEqual(vm.activeLink?.name, "late", "a source that resolves after the error card still gets its turn")
    }

    func testPreparedNextEpisodeIsUsedInsteadOfResolvingAgain() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var resolutions = 0
        vm.linksStream = { _, _ in resolutions += 1; return AsyncThrowingStream { _ in } }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")], persistsProgress: false)
        vm.handlePlaybackRestart()
        vm.prepareNextEpisode(data: episode(3).data, links: [link("wrong")])
        vm.prepareNextEpisode(data: episode(2).data, links: [link("next")],
                              subtitles: [SubtitleDto(url: "https://cdn/next.vtt", language: "en", label: "English", mimeType: nil)])
        vm.playNextEpisode()
        await settle { vm.session?.episode == self.episode(2) }
        XCTAssertEqual(resolutions, 0, "the prefetch already resolved it")
        XCTAssertEqual(vm.activeLink?.name, "next")
        XCTAssertEqual(vm.session?.subtitles.count, 1, "its subtitles come along")
    }

    // MARK: Playing the episode being prefetched waits for it

    /// Episode 1 near its end, with the prefetch of episode 2 held open.
    private func startPrefetching(
        _ answer: @escaping @MainActor (String) throws -> LinksResponseDto,
    ) async -> (PlayerViewModel, () -> Int, () -> [String], () -> Void) {
        let vm = PlayerViewModel()
        var resolutions = 0
        var fetched: [String] = []
        var release: CheckedContinuation<Void, Never>?
        vm.linksStream = { _, _ in resolutions += 1; return AsyncThrowingStream { _ in } }
        vm.prefetchStream = { provider, data in
            fetched.append(data)
            return AsyncThrowingStream { continuation in
                Task { @MainActor in
                    await withCheckedContinuation { release = $0 }
                    do {
                        for event in try answer(provider).asEvents { continuation.yield(event) }
                        continuation.finish()
                    } catch { continuation.finish(throwing: error) }
                }
            }
        }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")], persistsProgress: false)
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 1300, duration: 1440)
        await settle { release != nil }
        return (vm, { resolutions }, { fetched }, { release?.resume(); release = nil })
    }

    func testPlayingTheEpisodeBeingPrefetchedWaitsForItInsteadOfResolvingAgain() async {
        let (vm, resolutions, fetched, release) = await startPrefetching { provider in
            LinksResponseDto(provider: provider, links: [self.link("next")], subtitles: [])
        }
        defer { vm.close() }
        vm.playNextEpisode()
        try? await Task.sleep(for: .milliseconds(50)) // play() is now waiting
        XCTAssertEqual(vm.phase, .resolving, "Finding streams… while the prefetch finishes")
        release()
        await settle { vm.session?.episode == self.episode(2) }
        XCTAssertEqual(fetched(), [episode(2).data], "one links request")
        XCTAssertEqual(resolutions(), 0, "no second resolution")
        XCTAssertEqual(vm.activeLink?.name, "next")
    }

    func testAPrefetchThatFailsWhileAwaitedFallsBackToResolving() async {
        let (vm, resolutions, _, release) = await startPrefetching { _ in throw URLError(.timedOut) }
        defer { vm.close() }
        vm.playNextEpisode()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(resolutions(), 0)
        release()
        await settle { resolutions() == 1 }
        XCTAssertEqual(vm.phase, .resolving)
    }

    // MARK: A start takes over a prefetch that is still running

    func testPlayingTheEpisodeBeingPrefetchedStartsOnItsFirstLinkWithoutWaitingForTheRest() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var resolutions = 0
        var fetched = 0
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        vm.linksStream = { _, _ in resolutions += 1; return AsyncThrowingStream { _ in } }
        vm.prefetchStream = { _, _ in fetched += 1; return AsyncThrowingStream { feed = $0 } }
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")], persistsProgress: false)
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 1300, duration: 1440)
        await settle { feed != nil }
        // The prefetch has one link and is still searching (a slow source).
        feed?.yield(LinksStreamEventDto(type: "link", link: link("next"), subtitle: nil, error: nil))
        try? await Task.sleep(for: .milliseconds(20))
        vm.playNextEpisode()
        await settle { vm.session?.episode == self.episode(2) }
        XCTAssertEqual(vm.activeLink?.name, "next", "started on the link already in")
        XCTAssertEqual(vm.lastStartTimeline?.path ?? .prefetched, .prefetched)
        // The rest of the search still arrives and joins the mirror list.
        feed?.yield(LinksStreamEventDto(type: "link", link: link("later"), subtitle: nil, error: nil))
        await settle { vm.session?.links.count == 2 }
        feed?.yield(LinksStreamEventDto(type: "done", link: nil, subtitle: nil, error: nil))
        XCTAssertEqual(fetched, 1, "one links request")
        XCTAssertEqual(resolutions, 0, "no second resolution")
    }

    /// A play of the episode whose links the show's page began
    /// finding starts from that search, without a second one.
    func testPlayingTheEpisodeThePageBeganFindingStartsFromThoseLinks() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var resolutions = 0
        var early: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        let feed = PrefetchFeed(AsyncThrowingStream { early = $0 })
        var asked: [String?] = []
        vm.takeEarlyLinks = { _, _, data in asked.append(data); return data == self.episode(1).data ? feed : nil }
        vm.linksStream = { _, _ in resolutions += 1; return AsyncThrowingStream { _ in } }
        early?.yield(LinksStreamEventDto(type: "link", link: link("early"), subtitle: nil, error: nil))
        let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        await settle { vm.activeLink != nil }
        XCTAssertEqual(vm.activeLink?.name, "early", "started on the link the page already had")
        XCTAssertEqual(asked, [episode(1).data])
        early?.yield(LinksStreamEventDto(type: "link", link: link("later"), subtitle: nil, error: nil))
        await settle { vm.session?.links.count == 2 }
        early?.yield(LinksStreamEventDto(type: "done", link: nil, subtitle: nil, error: nil))
        await play.value
        vm.handlePlaybackRestart()
        XCTAssertEqual(vm.lastStartTimeline?.path, .early)
        XCTAssertEqual(resolutions, 0, "no second search")
    }

    /// The links the page's search already holds are ranked together before
    /// the first load: one load of the best, not a load of each in turn.
    func testLinksTheEarlySearchHoldsAreRankedBeforeTheFirstLoad() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var early: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        let feed = PrefetchFeed(AsyncThrowingStream { early = $0 })
        vm.takeEarlyLinks = { _, _, _ in feed }
        vm.linksStream = { _, _ in AsyncThrowingStream { _ in } }
        for (name, quality) in [("low", 360), ("mid", 720), ("best", 1080)] {
            early?.yield(LinksStreamEventDto(type: "link", link: link(name, quality: quality), subtitle: nil, error: nil))
        }
        await settle { feed.links.count == 3 }
        let play = Task { await vm.play(details: self.series(), episode: self.episode(1), preferences: .shared) }
        defer { play.cancel() }
        await settle { vm.activeLink != nil }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(vm.activeLink?.name, "best")
        XCTAssertEqual(vm.loadRequest?.id, 1, "one load: no switch from a link that came first")
        XCTAssertEqual(vm.session?.links.map(\.name), ["best", "mid", "low"])
    }

    func testAPlayOfAnotherEpisodeIgnoresThePagesEarlySearch() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        var resolutions = 0
        vm.takeEarlyLinks = { _, _, _ in nil }
        vm.linksStream = { _, _ in
            resolutions += 1
            return AsyncThrowingStream { $0.yield(LinksStreamEventDto(type: "link", link: self.link("fresh"), subtitle: nil, error: nil)) }
        }
        let play = Task { await vm.play(details: self.series(), episode: self.episode(2), preferences: .shared) }
        await settle { vm.activeLink != nil }
        XCTAssertEqual(vm.activeLink?.name, "fresh")
        XCTAssertEqual(resolutions, 1)
        play.cancel()
    }

    func testCredentialedSegmentListGoesThroughTheRelayNotThePlayer() async throws {
        let segments = ["https://cdn.example/1.ts", "https://cdn.example/2.ts"]
        let plain = StreamLinkDto(url: segments[0], name: "P", source: "p", quality: 720, type: "video", isPlaylist: true, playlist: segments)
        XCTAssertNoThrow(try PlayerViewModel.loadPlan(for: plain))
        let cookied = StreamLinkDto(url: segments[0], name: "P", source: "p", quality: 720, type: "video",
                                    headers: ["Cookie": "session=1"], isPlaylist: true, playlist: segments)
        XCTAssertThrowsError(try PlayerViewModel.loadPlan(for: cookied)) { error in
            XCTAssertEqual(error as? MediaResourcePolicy.Rejection, .credentialedStream)
        }
        let vm = PlayerViewModel()
        defer { vm.close() }
        var registered: [MediaRelayResourceDto] = []
        vm.registerRelay = { resources in
            registered = resources
            return DaemonClient.MediaRelaySession(sessionID: "relay-1", urls: resources.indices.map { "http://127.0.0.1:9/media/relay/r\($0)" })
        }
        vm.revokeRelay = { _ in }
        vm.playResolved(details: series(), episode: episode(1), links: [cookied], persistsProgress: false)
        await settle { vm.loadRequest != nil }
        XCTAssertEqual(registered.map(\.url), segments)
        XCTAssertTrue(registered.allSatisfy { $0.headers["Cookie"] == "session=1" })
        XCTAssertEqual(vm.loadRequest?.headers, [:], "the player itself is handed no credentials")
        XCTAssertTrue(vm.loadRequest?.url.contains("127.0.0.1") == true)
    }
}

/// What the user wants (play or pause, which title, from where) survives
/// failures, automatic switches and episode changes.
@MainActor
final class PlayerIntentTests: XCTestCase {
    private var savedCountdown = 10
    private var savedContinuous = true
    private var savedLearning = true
    private var savedMemory = true
    private var savedResume = ResumeBehavior.ask

    override func setUp() async throws {
        let preferences = UserPreferences.shared
        savedCountdown = preferences.nextEpisodeCountdown
        savedContinuous = preferences.continuousPlayback
        savedLearning = preferences.learnSourceRanking
        savedMemory = preferences.rememberPlaybackPerTitle
        savedResume = preferences.resumeBehavior
        preferences.nextEpisodeCountdown = 10
        preferences.continuousPlayback = true
        preferences.learnSourceRanking = false
        preferences.rememberPlaybackPerTitle = true
        preferences.resumeBehavior = .ask
    }

    override func tearDown() async throws {
        let preferences = UserPreferences.shared
        preferences.nextEpisodeCountdown = savedCountdown
        preferences.continuousPlayback = savedContinuous
        preferences.learnSourceRanking = savedLearning
        preferences.rememberPlaybackPerTitle = savedMemory
        preferences.resumeBehavior = savedResume
    }

    private func episode(_ n: Int) -> EpisodeDto {
        EpisodeDto(data: "intent-ep-\(n)", name: "Ep \(n)", season: 1, episode: n, posterUrl: nil, description: nil, score: nil, date: nil, runTimeMinutes: 24, audio: nil)
    }

    /// A title of its own per test: positions and per-title memory are saved
    /// in the shared store.
    private func series(_ name: String = "Intent") -> DetailsDto {
        DetailsDto(provider: "intent-test", url: "u/\(name)-\(UUID().uuidString)", name: name, type: "TvSeries", posterUrl: nil,
                   backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [],
                   contentRating: nil, comingSoon: false, episodes: [episode(1), episode(2)], movieData: nil)
    }

    private func link(_ name: String) -> StreamLinkDto {
        StreamLinkDto(url: "https://cdn/\(name).mp4", name: name, source: "src-\(name)", quality: 1080, type: "video")
    }

    private func settle(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "player fixture did not reach the expected state")
    }

    private func start(_ details: DetailsDto, episode number: Int = 1, links: [String] = ["a"], persists: Bool = true) -> (PlayerViewModel, FakeTransport) {
        let vm = PlayerViewModel()
        let fake = FakeTransport()
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.pinWorker = { _ in nil }
        vm.takeEarlyLinks = { _, _, _ in nil }
        vm.linksStream = { _, _ in AsyncThrowingStream { _ in } }
        vm.prefetchStream = { _, _ in AsyncThrowingStream { _ in } }
        vm.freshLinks = { provider, _, _ in LinksResponseDto(provider: provider, links: [], subtitles: []) }
        vm.playResolved(details: details, episode: episode(number), links: links.map { link($0) }, persistsProgress: persists)
        vm.videoView = fake
        return (vm, fake)
    }

    private func saved(_ details: DetailsDto, _ number: Int) -> EpisodeProgressSnapshot? {
        (try? LibraryStore.shared.episodeProgress(details: details))?[episode(number).data]
    }

    // MARK: A jump while a source loads

    func testAJumpWhileTheSourceLoadsIsMadeOnceItIsOpen() {
        let (vm, fake) = start(series(), persists: false)
        defer { vm.close() }
        vm.seek(to: 400)
        XCTAssertTrue(fake.seeks.isEmpty, "the player refuses to jump before the stream is open")
        XCTAssertEqual(vm.elapsed, 400)
        vm.handleStreamOpened()
        XCTAssertEqual(fake.seeks, [400])
        vm.handlePlaybackRestart()
        vm.seek(to: 500)
        XCTAssertEqual(fake.seeks, [400, 500])
        XCTAssertNil(vm.notice)
    }

    // MARK: Sound and subtitles

    func testAReloadKeepsTheChosenSoundWithoutTheTitlesMemory() throws {
        UserPreferences.shared.rememberPlaybackPerTitle = false
        let details = series()
        let (vm, fake) = start(details, links: ["a", "b"])
        defer { vm.close() }
        let tracks = [MpvTrack(id: 1, type: "audio", title: nil, lang: "ja", codec: "aac", isDefault: true, isSelected: true),
                      MpvTrack(id: 2, type: "audio", title: nil, lang: "en", codec: "aac")]
        vm.updateTracks(tracks)
        vm.handlePlaybackRestart()
        vm.selectAudioTrack(2)
        vm.selectSubtitleTrack(0)
        fake.selectedSounds = []
        vm.failover(to: 1)
        vm.activeAudioTrackId = 1 // what the new file starts with
        vm.updateTracks(tracks)
        XCTAssertEqual(fake.selectedSounds, [2])
        XCTAssertEqual(vm.titlePrefs?.subtitlesOff, true)
        XCTAssertNil(try LibraryStore.shared.playbackPrefs(details: details), "nothing is kept for later")
    }

    // MARK: A source picked by hand

    func testAPickIsRememberedOnceItShowsAPicture() throws {
        let details = series()
        let (vm, _) = start(details, links: ["a", "b", "c"])
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.selectMirror(1)
        XCTAssertNil(vm.titlePrefs?.source)
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(vm.activeLink?.name, "a", "back to what played")
        vm.handlePlaybackRestart()
        XCTAssertNil(vm.titlePrefs?.source, "a pick that never opened is no choice for the next start")
        XCTAssertNil(try LibraryStore.shared.playbackPrefs(details: details)?.source)
        vm.selectMirror(2)
        vm.handlePlaybackRestart()
        XCTAssertEqual(try LibraryStore.shared.playbackPrefs(details: details)?.source, LinkRanker.sourceKey(link("c")))
    }

    // MARK: A file shorter than the video

    func testAFileThatEndsBeforeTheSavedPlaceIsLeftForTheNextSource() throws {
        let details = series()
        try LibraryStore.shared.recordProgress(details: details, episode: episode(1), progressSeconds: 1200, totalDurationSeconds: 1440,
                                               notifyObservers: false, finished: false)
        let vm = PlayerViewModel()
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.freshLinks = { provider, _, _ in LinksResponseDto(provider: provider, links: [], subtitles: []) }
        vm.playResolved(details: details, episode: episode(1), links: [link("a"), link("b")], resumeAt: 1200)
        vm.videoView = FakeTransport()
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 30, duration: 30)
        XCTAssertEqual(vm.activeLink?.name, "b")
        XCTAssertEqual(vm.loadRequest?.startAt, 1200)
        XCTAssertEqual(vm.session?.episode?.data, episode(1).data)
        vm.close()
        XCTAssertEqual(saved(details, 1)?.positionSeconds, 1200)
        XCTAssertEqual(saved(details, 1)?.watched, false)
    }

    func testANoticeInTheVideosPlaceTicksNoEpisodeOff() {
        let details = series()
        let (vm, _) = start(details, links: ["a", "b"])
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 0.1, duration: 30)
        XCTAssertEqual(vm.activeLink?.name, "b", "the episode is 24 minutes long")
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 29, duration: 30)
        XCTAssertEqual(vm.phase, .ready, "the last source plays: the provider's figure may be wrong")
        vm.handleEndOfFile()
        XCTAssertEqual(vm.phase, .idle, "and doesn't go on to the next episode")
        XCTAssertNil(saved(details, 1))
    }

    // MARK: The error card

    func testTheErrorCardStopsPlaybackAndLetsTheMacSleep() {
        let (vm, fake) = start(series(), persists: false)
        defer { vm.close() }
        vm.handlePlaybackRestart()
        XCTAssertTrue(vm.holdsDisplayAwake)
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(vm.phase, .failed)
        XCTAssertFalse(vm.isPlaying)
        XCTAssertEqual(fake.playing, false, "a source that opens late must not play behind the card")
        XCTAssertFalse(vm.holdsDisplayAwake)
        vm.togglePlayPause()
        XCTAssertFalse(vm.isPlaying, "Space on the card starts nothing behind it")
        XCTAssertEqual(fake.playing, false)
        XCTAssertFalse(vm.holdsDisplayAwake)
        vm.retryPlayback()
        XCTAssertEqual(vm.phase, .loading)
        XCTAssertTrue(vm.isPlaying)
        XCTAssertEqual(fake.playing, true)
        XCTAssertTrue(vm.holdsDisplayAwake)
    }

    func testTheDisplayMayTurnOffWhileThePlayerIsOutOfSight() {
        let (vm, _) = start(series(), persists: false)
        defer { vm.close() }
        vm.handlePlaybackRestart()
        XCTAssertTrue(vm.holdsDisplayAwake)
        vm.isOutOfSight = true
        XCTAssertFalse(vm.holdsDisplayAwake, "minimized: nobody looks at the picture")
        XCTAssertTrue(vm.holdsMacAwake, "its sound goes on")
        vm.isOutOfSight = false
        XCTAssertTrue(vm.holdsDisplayAwake)
        let locks = UserPreferences.shared.requireUnlock
        defer { UserPreferences.shared.requireUnlock = locks }
        UserPreferences.shared.requireUnlock = true
        vm.isOutOfSight = true
        XCTAssertTrue(vm.holdsDisplayAwake, "a dark display would lock the app and close the player")
        UserPreferences.shared.requireUnlock = locks
        vm.togglePlayPause()
        XCTAssertFalse(vm.holdsMacAwake)
        vm.isOutOfSight = true
        XCTAssertFalse(vm.holdsMacAwake, "a paused player keeps nothing awake")
    }

    func testALateSourcePlaysAfterTheErrorCard() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.pinWorker = { _ in nil }
        vm.takeEarlyLinks = { _, _, _ in nil }
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        vm.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
        let details = series()
        let play = Task { await vm.play(details: details, episode: self.episode(1), preferences: .shared) }
        defer { play.cancel() }
        await settle { feed != nil }
        feed?.yield(LinksStreamEventDto(type: "link", link: link("first"), subtitle: nil, error: nil))
        await settle { vm.session != nil }
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(vm.phase, .failed)
        XCTAssertFalse(vm.isPlaying)
        feed?.yield(LinksStreamEventDto(type: "link", link: link("late"), subtitle: nil, error: nil))
        await settle { vm.activeLink?.name == "late" }
        XCTAssertTrue(vm.isPlaying, "the failure paused it, not the user")
    }

    func testTryAgainRepeatsTheTitleThatFailedNotTheOneStillOpen() async {
        let first = series("First"), second = series("Second")
        let (vm, _) = start(first, links: ["a", "b"], persists: false)
        defer { vm.close() }
        var asked: [String] = []
        vm.linksStream = { _, data in
            asked.append(data)
            return AsyncThrowingStream { $0.finish() }
        }
        let load = vm.loadRequest?.id
        await vm.play(details: second, episode: episode(2), preferences: .shared)
        XCTAssertEqual(vm.phase, .failed)
        vm.retryPlayback()
        await settle { asked.count == 2 && vm.phase == .failed }
        XCTAssertEqual(asked, [episode(2).data, episode(2).data])
        XCTAssertEqual(vm.session?.details.url, first.url)
        XCTAssertEqual(vm.loadRequest?.id, load, "the first title is not loaded again")

        // Another source of the first title picked over the card: from then
        // on Try Again is about that title.
        vm.selectMirror(1)
        XCTAssertTrue(vm.isPlaying)
        XCTAssertTrue(vm.displayTitle.hasPrefix("First"), vm.displayTitle)
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(vm.phase, .failed)
        vm.retryPlayback()
        XCTAssertEqual(vm.phase, .loading)
        XCTAssertEqual(asked.count, 2)
    }

    func testATrailerPausesTheFilmAndTryAgainAsksForTheTrailer() async {
        let details = series()
        let (vm, fake) = start(details)
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 300, duration: 1440)
        vm.handleProgress(elapsed: 305, duration: 1440)
        var asked: [String] = []
        vm.extractTrailer = { url, _ in
            asked.append(url)
            throw URLError(.timedOut)
        }
        await vm.playTrailer(TrailerDto(url: "https://trailers.example/t", referer: nil, raw: false, headers: [:]), for: details)
        XCTAssertEqual(fake.playing, false, "the film does not play on under the trailer")
        XCTAssertEqual(saved(details, 1)?.positionSeconds, 305)
        XCTAssertEqual(vm.phase, .failed)
        vm.retryPlayback()
        await settle { asked.count == 2 && vm.phase == .failed }
        XCTAssertEqual(asked, ["https://trailers.example/t", "https://trailers.example/t"])
    }

    func testATrailerPlaysWithoutTheLinksThePolicyRefuses() async {
        let film = series()
        let (vm, _) = start(film, persists: false)
        defer { vm.close() }
        let refused = StreamLinkDto(url: "file:///etc/hosts", name: "refused", source: "t", quality: 1080, type: "video")
        var links = [refused, link("trailer")]
        var asked = 0
        vm.extractTrailer = { _, _ in
            asked += 1
            return LinksResponseDto(provider: "t", links: links, subtitles: [
                SubtitleDto(url: "file:///etc/hosts", language: "en", label: nil, mimeType: nil),
                SubtitleDto(url: "https://trailers.example/en.vtt", language: "en", label: nil, mimeType: nil),
            ])
        }
        let trailer = TrailerDto(url: "https://trailers.example/t", referer: nil, raw: false, headers: [:])
        await vm.playTrailer(trailer, for: film)
        XCTAssertEqual(vm.phase, .loading)
        XCTAssertEqual(vm.activeLink?.name, "trailer")
        XCTAssertEqual(vm.session?.links.count, 1)

        // Nothing usable: Try Again asks for the trailer, not for the film.
        links = [refused]
        await vm.playTrailer(trailer, for: film)
        XCTAssertEqual(vm.phase, .failed)
        vm.retryPlayback()
        await settle { asked == 3 && vm.phase == .failed }
    }

    // MARK: A pause survives automatic switches

    func testAFailedSourceIsReplacedWithoutEndingThePause() {
        let (vm, fake) = start(series(), links: ["a", "b"], persists: false)
        defer { vm.close() }
        vm.setPlaying(false) // while the first source still loads
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(vm.activeLink?.name, "b")
        XCTAssertEqual(vm.phase, .loading)
        XCTAssertFalse(vm.isPlaying)
        XCTAssertEqual(fake.playing, false)
        XCTAssertFalse(vm.holdsDisplayAwake)
        vm.selectMirror(0)
        XCTAssertTrue(vm.isPlaying, "a source the user picks plays")
        XCTAssertEqual(fake.playing, true)
    }

    func testAPauseDuringALinkRefreshIsKept() async {
        let (vm, _) = start(series())
        defer { vm.close() }
        vm.freshLinks = { provider, _, _ in LinksResponseDto(provider: provider, links: [self.link("fresh")], subtitles: []) }
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 300, duration: 1440)
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(vm.phase, .resolving)
        vm.setPlaying(false)
        await settle { vm.activeLink?.name == "fresh" }
        XCTAssertEqual(vm.loadRequest?.startAt, 300)
        XCTAssertFalse(vm.isPlaying)
    }

    func testAnEngineRestartReloadsAPausedRelayedStreamPaused() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.registerRelay = { resources in
            DaemonClient.MediaRelaySession(sessionID: UUID().uuidString, urls: resources.indices.map { "http://127.0.0.1:9/media/relay/r\($0)" })
        }
        vm.revokeRelay = { _ in }
        let relayed = StreamLinkDto(url: "https://cdn/r.mp4", name: "r", source: "src-r", quality: 1080, type: "video", headers: ["Cookie": "s=1"])
        vm.playResolved(details: series(), episode: episode(1), links: [relayed], persistsProgress: false)
        await settle { vm.loadRequest != nil }
        vm.setPlaying(false)
        let before = vm.loadRequest?.id ?? 0
        vm.engineReconnected()
        await settle { (vm.loadRequest?.id ?? 0) > before }
        XCTAssertFalse(vm.isPlaying)
    }

    func testAPauseWhileTheNextTitleIsFoundIsKeptForIt() async {
        for presses in 1...2 {
            let (vm, fake) = start(series(), persists: false)
            defer { vm.close() }
            vm.handlePlaybackRestart()
            var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
            vm.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
            vm.playNextEpisode()
            await settle { feed != nil }
            XCTAssertEqual(vm.phase, .resolving)
            // The player's window put its own view in while the test waited.
            vm.videoView = fake
            for _ in 1...presses {
                vm.togglePlayPause()
                XCTAssertNotEqual(fake.playing, true, "the episode being left stays silent")
            }
            feed?.yield(LinksStreamEventDto(type: "link", link: link("next"), subtitle: nil, error: nil))
            await settle { vm.session?.episode == self.episode(2) }
            XCTAssertEqual(vm.isPlaying, presses == 2)
        }
    }

    func testTheSleepTimerAlsoPausesASessionStillBeingFound() async {
        let (vm, _) = start(series(), persists: false)
        defer { vm.close() }
        var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
        vm.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
        vm.playNextEpisode()
        await settle { feed != nil }
        XCTAssertEqual(vm.phase, .resolving)
        vm.sleepTimerRanOut()
        feed?.yield(LinksStreamEventDto(type: "link", link: link("next"), subtitle: nil, error: nil))
        await settle { vm.session?.episode == self.episode(2) }
        XCTAssertFalse(vm.isPlaying)
        XCTAssertFalse(vm.holdsDisplayAwake)
        vm.playResolved(details: series(), episode: episode(1), links: [link("a")], persistsProgress: false)
        XCTAssertTrue(vm.isPlaying, "only that session starts paused")
    }

    func testAPausePressedOverTheFirstSpinnerIsKeptForTheTitle() async {
        for presses in 0...2 {
            let vm = PlayerViewModel()
            defer { vm.close() }
            vm.isOnline = { true }
            vm.networkSettled = { true }
            vm.pinWorker = { _ in nil }
            vm.takeEarlyLinks = { _, _, _ in nil }
            var feed: AsyncThrowingStream<LinksStreamEventDto, Error>.Continuation?
            vm.linksStream = { _, _ in AsyncThrowingStream { feed = $0 } }
            XCTAssertNotNil(vm.beginPending(title: "Intent"))
            for _ in 0..<presses { vm.togglePlayPause() }
            XCTAssertFalse(vm.isPlaying, "nothing plays yet")
            let details = series()
            let play = Task { await vm.play(details: details, episode: self.episode(1), preferences: .shared) }
            defer { play.cancel() }
            await settle { feed != nil }
            feed?.yield(LinksStreamEventDto(type: "link", link: link("first"), subtitle: nil, error: nil))
            await settle { vm.session != nil }
            XCTAssertEqual(vm.isPlaying, presses != 1, "\(presses) presses")
        }
    }

    // MARK: Downloaded episodes

    private func file(_ episode: EpisodeDto) -> URL { URL(fileURLWithPath: "/tmp/\(episode.data).mp4") }

    func testDownloadedEpisodesFollowEachOtherFromDisk() async {
        let details = series()
        let (vm, _) = start(details)
        defer { vm.close() }
        var searched: [String] = []
        vm.linksStream = { _, data in searched.append(data); return AsyncThrowingStream { _ in } }
        vm.prefetchStream = { _, data in searched.append(data); return AsyncThrowingStream { _ in } }
        vm.isOnline = { false }
        vm.localCopy = { _, episode in self.file(episode) }
        await vm.play(details: details, episode: episode(1), preferences: .shared, localMediaURL: file(episode(1)))
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 1400, duration: 1440)
        vm.playNextEpisode()
        await settle { vm.session?.episode == self.episode(2) }
        XCTAssertEqual(vm.loadRequest?.resource.origin, .authorizedLocal)
        XCTAssertEqual(vm.loadRequest?.resource.url, file(episode(2)).path)
        XCTAssertTrue(searched.isEmpty, "no links are needed for a file on disk")
    }

    func testAfterADownloadedEpisodeAMissingOneIsStreamed() async {
        let details = series()
        let (vm, _) = start(details)
        defer { vm.close() }
        var searched: [String] = []
        vm.linksStream = { _, data in searched.append(data); return AsyncThrowingStream { _ in } }
        vm.localCopy = { _, _ in nil }
        await vm.play(details: details, episode: episode(1), preferences: .shared, localMediaURL: file(episode(1)))
        vm.handlePlaybackRestart()
        vm.playNextEpisode()
        await settle { !searched.isEmpty }
        XCTAssertEqual(searched, [episode(2).data])
    }

    func testAStreamGoesOnFromDiskOnlyWithoutANetwork() async {
        for online in [true, false] {
            let (vm, _) = start(series())
            defer { vm.close() }
            var searched: [String] = []
            vm.linksStream = { _, data in searched.append(data); return AsyncThrowingStream { _ in } }
            vm.isOnline = { online }
            vm.localCopy = { _, episode in self.file(episode) }
            vm.handlePlaybackRestart()
            vm.playNextEpisode()
            await settle { online ? !searched.isEmpty : vm.session?.episode == self.episode(2) }
            XCTAssertEqual(vm.loadRequest?.resource.origin == .authorizedLocal, !online)
        }
    }

    // MARK: Positions

    func testAShortLookAtASourceThatCannotResumeKeepsTheSavedPosition() throws {
        func position(resumeAt: Double = 900, after play: (PlayerViewModel) -> Void) throws -> Double? {
            let details = series()
            try LibraryStore.shared.recordProgress(details: details, episode: episode(1), progressSeconds: resumeAt, totalDurationSeconds: 1440)
            let (vm, _) = start(details)
            vm.playResolved(details: details, episode: episode(1), links: [link("a")], resumeAt: resumeAt)
            vm.handleSeekable(false)
            XCTAssertEqual(vm.notice, "Starting from the beginning")
            vm.handlePlaybackRestart()
            vm.handleProgress(elapsed: 0.2, duration: 1440)
            play(vm)
            vm.close()
            return saved(details, 1)?.positionSeconds
        }
        XCTAssertEqual(try position { $0.handleProgress(elapsed: 20, duration: 1440) }, 900)
        XCTAssertEqual(try position { $0.handleProgress(elapsed: 301, duration: 1440) }, 301, "watched for long enough")
        XCTAssertEqual(try position(resumeAt: 100) { $0.handleProgress(elapsed: 120, duration: 1440) }, 120, "past the old point")
        XCTAssertEqual(try position {
            $0.seek(to: 60)
            $0.handleProgress(elapsed: 20, duration: 1440)
        }, 900, "the source can't go there")
        XCTAssertEqual(try position {
            $0.handleSeekable(true)
            $0.seek(to: 60)
            $0.handleProgress(elapsed: 60, duration: 1440)
        }, 60, "the user chose this place")
    }

    func testAnEpisodeOpenedInThePlayerStartsWhereItWasLeft() async throws {
        for behavior in [ResumeBehavior.ask, .alwaysResume, .alwaysStartOver] {
            UserPreferences.shared.resumeBehavior = behavior
            let details = series()
            try LibraryStore.shared.recordProgress(details: details, episode: episode(2), progressSeconds: 600, totalDurationSeconds: 1440)
            let (vm, _) = start(details)
            defer { vm.close() }
            vm.prepareNextEpisode(data: episode(2).data, links: [link("next")])
            vm.playNextEpisode()
            await settle { vm.session?.episode == self.episode(2) }
            XCTAssertEqual(vm.loadRequest?.startAt, behavior == .alwaysStartOver ? nil : 600, behavior.rawValue)
            XCTAssertEqual(vm.notice, behavior == .ask ? "Resumed at 10:00" : nil, behavior.rawValue)
        }
    }

    func testAStartThatNeverPlayedKeepsTheSavedPosition() async throws {
        let details = series()
        try LibraryStore.shared.recordProgress(details: details, episode: episode(2), progressSeconds: 600, totalDurationSeconds: 1440)
        let (vm, _) = start(details, episode: 2) // "Start Over"
        vm.handlePlaybackError(reason: "loading_failed")
        await settle { vm.phase == .failed }
        vm.close()
        XCTAssertEqual(saved(details, 2)?.positionSeconds, 600)
    }

    func testLeavingAtTheCreditsFinishesTheEpisode() async {
        let details = series()
        let (vm, _) = start(details)
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 1240, duration: 1440)
        vm.updateChapters([
            MpvChapter(index: 0, title: "Part A", time: 0),
            MpvChapter(index: 1, title: "Ending", time: 1250),
            MpvChapter(index: 2, title: "Epilogue", time: 1340),
        ])
        vm.handleProgress(elapsed: 1251, duration: 1440)
        XCTAssertEqual(vm.activeSkip?.kind, .credits)
        vm.skipActiveSegment()
        XCTAssertEqual(saved(details, 1)?.watched, true)
        vm.close()
        XCTAssertFalse(try LibraryStore.shared.continueWatching.contains { $0.providerURL == details.url },
                       "neither starting the next episode nor closing brings the finished one back")

        // Next in the middle of an episode finishes nothing.
        let other = series()
        let (early, _) = start(other)
        defer { early.close() }
        early.handlePlaybackRestart()
        early.handleProgress(elapsed: 432, duration: 1440)
        early.playNextEpisode()
        early.close()
        XCTAssertEqual(saved(other, 1)?.positionSeconds, 432)
        XCTAssertEqual(saved(other, 1)?.watched, false)
    }

    // MARK: State of one file and one window

    func testTheSavedIntroAppearsOnTheNextEpisodeWithoutChapters() {
        let details = series()
        let (vm, _) = start(details)
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 60, duration: 1440)
        vm.markIntro(start: true)
        vm.handleProgress(elapsed: 150, duration: 1440)
        vm.markIntro(start: false)
        vm.playResolved(details: details, episode: episode(2), links: [link("b")])
        // mpv reports no chapter list: it was empty before and still is.
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 90, duration: 1440)
        XCTAssertEqual(vm.activeSkip?.kind, .intro)
    }

    func testAFreshVideoViewKeepsThePauseAndTheAspectRatio() {
        let (vm, _) = start(series(), persists: false)
        defer { vm.close() }
        vm.setAspectRatio("16:9")
        vm.setPlaying(false)
        let fresh = FakeTransport()
        vm.videoView = fresh
        vm.applySessionPreferences()
        XCTAssertEqual(fresh.playing, false)
        XCTAssertEqual(fresh.aspectRatios, ["16:9"])
    }

    func testClosingResetsTheWindowsState() {
        let (vm, _) = start(series(), persists: false)
        vm.setAspectRatio("16:9")
        vm.isInteractingWithHUD = true
        vm.isFullScreen = true
        vm.close()
        XCTAssertEqual(vm.aspectRatio, "-1")
        XCTAssertFalse(vm.isInteractingWithHUD)
        XCTAssertFalse(vm.isFullScreen)
    }

    /// Posters from hosts that need a Referer show in Control Center too.
    func testNowPlayingArtworkIsAskedForWithThePostersHeaders() async {
        var asked: [(url: String, headers: [String: String]?)] = []
        let service = NowPlayingService(loadArtworkWithHeaders: { url, headers in
            asked.append((url, headers))
            return nil
        })
        defer { service.clearNowPlaying() }
        service.updateNowPlaying(title: "T", subtitle: nil, duration: 10, elapsed: 1, rate: 1, isPlaying: true,
                                 artworkURL: "art://poster", artworkHeaders: ["Referer": "https://site.example/"])
        await settle { !asked.isEmpty }
        XCTAssertEqual(asked.first?.url, "art://poster")
        XCTAssertEqual(asked.first?.headers, ["Referer": "https://site.example/"])
    }
}

/// Live channels (ADR-0022): joined at the live position, never resumed,
/// seeked only inside what is cached, and reconnected within a budget.
@MainActor
final class LivePlaybackTests: XCTestCase {
    private func channel(_ name: String = "Channel") -> DetailsDto {
        DetailsDto(provider: "live-test", url: "https://fixture/\(name)", name: name, type: "Live", posterUrl: nil,
                   backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [],
                   actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: "channel-data")
    }

    private func link(_ name: String) -> StreamLinkDto {
        StreamLinkDto(url: "https://live.example/\(name).m3u8", name: name, source: "src-\(name)", quality: 1080, type: "M3U8")
    }

    private func settle(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "live fixture did not reach the expected state")
    }

    private func start(links: [StreamLinkDto], resumeAt: Double? = nil) -> (PlayerViewModel, FakeTransport) {
        let vm = PlayerViewModel()
        let fake = FakeTransport()
        vm.recoveryDelay = .milliseconds(1)
        vm.isOnline = { true }
        vm.freshLinks = { _, _, _ in throw CancellationError() }
        vm.inspectManifest = { _ in MediaManifestDto() }
        vm.playResolved(details: channel(), episode: nil, links: links, resumeAt: resumeAt)
        vm.videoView = fake
        return (vm, fake)
    }

    func testLiveIsJoinedAtTheLivePositionAndLeavesNoResumePoint() throws {
        let (vm, _) = start(links: [link("a")], resumeAt: 1_800)
        defer { vm.close() }
        XCTAssertTrue(vm.isLive)
        XCTAssertNil(vm.loadRequest?.startAt, "a stored position means nothing on a live stream")
        XCTAssertEqual(vm.elapsed, 0)
        vm.handlePlaybackRestart()
        XCTAssertTrue(vm.isFollowingLive)
        vm.handleSeekable(false)
        XCTAssertEqual(vm.session?.selectedLinkIndex, 0, "an unseekable live stream is normal, not a reason to switch")
        vm.handleProgress(elapsed: 90_000, duration: 60)
        vm.handleProgress(elapsed: 90_030, duration: 60)
        XCTAssertNil(vm.upNext)
        XCTAssertNil(try LibraryStore.shared.resumeItem(for: channel()))
        let shelf = try LibraryStore.shared.continueWatching
        XCTAssertFalse(shelf.contains(where: { $0.id == LibraryStore.itemID(for: channel()) }), "a live channel is not offered in Continue Watching")
    }

    func testATrailerOfALiveTitleIsOrdinaryVideo() {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.playResolved(details: channel(), episode: nil, links: [link("t")], resumeAt: nil, persistsProgress: false, label: "Trailer")
        XCTAssertFalse(vm.isLive)
    }

    func testLiveSeeksStayInsideTheCachedWindow() {
        let (vm, fake) = start(links: [link("a")])
        defer { vm.close() }
        vm.handlePlaybackRestart()
        XCTAssertFalse(vm.allowsSeeking, "nothing cached yet: nothing to seek in")
        vm.seek(to: 10)
        XCTAssertTrue(fake.seeks.isEmpty)
        vm.handleSeekableRanges([PlaybackRange(start: 90_000, end: 90_060), PlaybackRange(start: .nan, end: 5)])
        XCTAssertTrue(vm.allowsSeeking)
        XCTAssertEqual(vm.seekableRanges, [PlaybackRange(start: 90_000, end: 90_060)])
        vm.handleProgress(elapsed: 90_050, duration: 60)
        vm.seek(by: -20)
        XCTAssertEqual(fake.seeks.last, 90_030, "relative to the stream's own clock, not to its 60-second window")
        XCTAssertFalse(vm.isFollowingLive)
        vm.seek(to: 12)
        XCTAssertEqual(fake.seeks.last, 90_000, "clamped to the oldest cached second")
        vm.seek(by: 100_000)
        XCTAssertEqual(fake.seeks.last, 90_060)
    }

    func testGoLiveReopensTheStream() {
        let (vm, fake) = start(links: [link("a")])
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.handleSeekableRanges([PlaybackRange(start: 100, end: 160)])
        vm.seek(to: 110)
        XCTAssertFalse(vm.isFollowingLive)
        let before = vm.loadRequest?.id ?? 0
        vm.goLive()
        XCTAssertGreaterThan(vm.loadRequest?.id ?? 0, before)
        XCTAssertNil(vm.loadRequest?.startAt)
        XCTAssertTrue(vm.isFollowingLive)
        XCTAssertEqual(fake.playing, true)
    }

    func testAStoppedStreamReconnectsWithFreshLinksFirst() async {
        let (vm, _) = start(links: [link("stale"), link("mirror")])
        defer { vm.close() }
        var requests: [(String, String)] = []
        vm.freshLinks = { provider, data, budget in
            requests.append((provider, data))
            XCTAssertGreaterThan(budget, 0)
            return LinksResponseDto(provider: provider, links: [self.link("fresh")], subtitles: [])
        }
        vm.handlePlaybackRestart()
        let playing = vm.loadRequest?.id ?? 0
        vm.handlePlaybackError()
        XCTAssertEqual(vm.phase, .recovering)
        XCTAssertNil(vm.error)
        // The same failure reported twice starts one reconnect, not two.
        vm.handlePlaybackError()
        await settle { vm.phase == .loading }
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.1, "channel-data")
        XCTAssertEqual(vm.activeLink?.name, "fresh", "the usual cause is an expired address")
        XCTAssertEqual(vm.loadRequest.map { $0.id > playing }, true)
        XCTAssertNil(vm.loadRequest?.startAt)
        // Not the fake: by now the window's own video view may have taken its place.
        XCTAssertTrue(vm.isPlaying)
    }

    func testReconnectsAreBoundedAndEndInARetryableError() async {
        let (vm, _) = start(links: [link("a"), link("b")])
        defer { vm.close() }
        var refreshes = 0
        vm.freshLinks = { _, _, _ in refreshes += 1; throw URLError(.timedOut) }
        vm.handlePlaybackRestart()
        var tried: [String] = []
        for _ in 0..<vm.recoveryBudget.maximumLoads {
            vm.handlePlaybackError()
            XCTAssertEqual(vm.phase, .recovering)
            await settle { vm.phase == .loading }
            tried.append(vm.activeLink?.name ?? "")
        }
        XCTAssertEqual(tried, ["a", "b", "b"], "the same source once more, then the other mirror")
        XCTAssertEqual(refreshes, 1, "one fresh resolution per interruption")
        // A first frame does not refill the budget: this stream keeps dying.
        vm.handlePlaybackRestart()
        vm.handlePlaybackError()
        XCTAssertEqual(vm.phase, .failed)
        XCTAssertEqual(vm.errorDetail?.contains("keeps stopping"), true)
        XCTAssertEqual(vm.error, "This channel isn't available right now.")
        // The user's Retry is a new interruption with a full budget.
        vm.retryPlayback()
        XCTAssertEqual(vm.phase, .recovering)
        await settle { vm.phase == .loading }
        XCTAssertEqual(refreshes, 2)
    }

    /// A channel whose address is gone never showed a picture: it didn't
    /// "keep stopping". One that played and then went away did.
    func testAChannelThatNeverStartedIsNotSaidToKeepStopping() async {
        func giveUp(afterPlaying played: Bool, reason: String) async -> String? {
            let (vm, _) = start(links: [link("a")])
            defer { vm.close() }
            if played { vm.handlePlaybackRestart() }
            for _ in 0..<vm.recoveryBudget.maximumLoads {
                vm.handlePlaybackError(reason: reason)
                await settle { vm.phase == .loading }
            }
            vm.handlePlaybackError(reason: reason)
            XCTAssertEqual(vm.phase, .failed)
            XCTAssertEqual(vm.error, "This channel isn't available right now.")
            return vm.errorDetail
        }
        let gone = await giveUp(afterPlaying: false, reason: "loading_failed/http_404")
        XCTAssertEqual(gone?.contains("not found"), true, gone ?? "no detail")
        let silent = await giveUp(afterPlaying: false, reason: "loading_failed")
        XCTAssertEqual(silent?.contains("didn’t start"), true, silent ?? "no detail")
        let stopped = await giveUp(afterPlaying: true, reason: "loading_failed/http_404")
        XCTAssertEqual(stopped?.contains("keeps stopping"), true, stopped ?? "no detail")
    }

    /// Try Again always means play, whatever a key or the sleep timer paused
    /// while the error card was up.
    func testTryAgainReconnectsAfterAPauseOnTheErrorCard() async {
        let (vm, _) = start(links: [link("a")])
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.recoveryBudget.maximumLoads = 0
        vm.handlePlaybackError()
        XCTAssertEqual(vm.phase, .failed)
        XCTAssertFalse(vm.isPlaying)
        XCTAssertFalse(vm.isFollowingLive)
        vm.setPlaying(false)
        vm.recoveryBudget.maximumLoads = 3
        vm.retryPlayback()
        XCTAssertEqual(vm.phase, .recovering)
        XCTAssertTrue(vm.isPlaying)
        await settle { vm.phase == .loading }
    }

    /// The engine restarts behind a paused channel read through its relay:
    /// the channel is opened again by the next Play, not in an empty room.
    func testAnEngineRestartLeavesAPausedRelayedChannelAlone() async {
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.recoveryDelay = .milliseconds(1)
        vm.isOnline = { true }
        vm.freshLinks = { _, _, _ in throw CancellationError() }
        vm.registerRelay = { resources in
            DaemonClient.MediaRelaySession(sessionID: UUID().uuidString, urls: resources.indices.map { "http://127.0.0.1:9/media/relay/r\($0)" })
        }
        vm.revokeRelay = { _ in }
        vm.playResolved(details: channel(), episode: nil, links: [
            StreamLinkDto(url: "https://live.example/a.m3u8", name: "a", source: "src-a", quality: 1080, type: "M3U8", headers: ["Cookie": "s=1"]),
        ])
        await settle { vm.loadRequest != nil }
        vm.handlePlaybackRestart()
        vm.setPlaying(false)
        let paused = vm.loadRequest?.id
        vm.engineReconnected()
        XCTAssertEqual(vm.loadRequest?.id, paused)
        XCTAssertEqual(vm.phase, .ready)
        XCTAssertFalse(vm.isPlaying)
        vm.setPlaying(true)
        XCTAssertEqual(vm.phase, .recovering)
    }

    func testAStalledLiveStreamReconnectsInsteadOfWalkingTheMirrors() async {
        let (vm, _) = start(links: [link("a"), link("b")])
        defer { vm.close() }
        vm.stallPolicy = .init(minimum: .zero, long: .seconds(60), count: 1, window: .seconds(60))
        vm.handlePlaybackRestart()
        vm.handleBuffering(true); vm.handleBuffering(false)
        XCTAssertEqual(vm.phase, .recovering)
        await settle { vm.phase == .loading }
        XCTAssertEqual(vm.activeLink?.name, "a")
    }

    func testAPausedStreamIsReconnectedOnlyWhenPlayedAgain() async {
        let (vm, _) = start(links: [link("a")])
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.setPlaying(false)
        let paused = vm.loadRequest?.id
        vm.handlePlaybackError()
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(vm.loadRequest?.id, paused, "nothing reconnects behind a pause")
        XCTAssertNotEqual(vm.phase, .recovering)
        vm.setPlaying(true)
        XCTAssertEqual(vm.phase, .recovering)
        await settle { vm.phase == .loading }
        XCTAssertNotEqual(vm.loadRequest?.id, paused)
    }

    func testPausingDuringAReconnectStopsItAndClosingCancelsIt() async {
        let (vm, _) = start(links: [link("a")])
        vm.recoveryDelay = .milliseconds(150)
        vm.handlePlaybackRestart()
        let before = vm.loadRequest?.id
        vm.handlePlaybackError()
        XCTAssertEqual(vm.phase, .recovering)
        vm.setPlaying(false)
        XCTAssertEqual(vm.phase, .ready)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(vm.loadRequest?.id, before)
        vm.setPlaying(true)
        XCTAssertEqual(vm.phase, .recovering)
        vm.close()
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(vm.phase, .idle)
        XCTAssertNil(vm.loadRequest, "a reconnect never outlives its session")
    }

    func testTheEndOfABroadcastClosesAndAnythingElseReconnects() async {
        let (ended, _) = start(links: [link("a")])
        var asked: [MediaRelayResourceDto] = []
        ended.inspectManifest = { resource in asked.append(resource); return MediaManifestDto(kind: "hls", ended: true) }
        ended.handlePlaybackRestart()
        ended.handleEndOfFile()
        await settle { ended.session == nil }
        XCTAssertEqual(asked.map(\.url), [link("a").url])

        let (cut, _) = start(links: [link("a")])
        defer { cut.close() }
        cut.inspectManifest = { _ in MediaManifestDto(kind: "hls", ended: false, dynamic: true) }
        cut.handlePlaybackRestart()
        let before = cut.loadRequest?.id
        cut.handleEndOfFile()
        await settle { cut.phase == .loading && cut.loadRequest?.id != before }
        XCTAssertNotNil(cut.session, "a live playlist that simply stopped is an interruption")

        let (unknown, _) = start(links: [link("a")])
        defer { unknown.close() }
        unknown.inspectManifest = { _ in throw URLError(.cannotConnectToHost) }
        unknown.handlePlaybackRestart()
        unknown.handleEndOfFile()
        await settle { unknown.phase == .loading }
        XCTAssertNotNil(unknown.session, "no answer is not evidence that the broadcast ended")
    }

    func testSustainedPlaybackRefillsTheBudget() async {
        let (vm, _) = start(links: [link("a")])
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.handlePlaybackError()
        await settle { vm.phase == .loading }
        XCTAssertEqual(vm.recoveryBudget.loads, 1)
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 10, duration: 0)
        XCTAssertEqual(vm.recoveryBudget.loads, 1, "a moment of playback proves nothing")
        vm.recoveryBudget.reset()
        XCTAssertNil(vm.recoveryBudget.deadline)
    }

    func testAManifestSampleWithMissingFieldsStillDecodes() throws {
        let sample = try JSONDecoder().decode(MediaManifestDto.self, from: Data(#"{"kind":"hls","ended":true}"#.utf8))
        XCTAssertTrue(sample.ended)
        XCTAssertFalse(sample.event)
        XCTAssertNil(sample.sequence)
        XCTAssertFalse(try JSONDecoder().decode(MediaManifestDto.self, from: Data("{}".utf8)).ended)
    }
}

/// A whole links response as the link stream sends it: each link, each
/// subtitle, then done.
func linkEvents(_ response: LinksResponseDto) -> AsyncThrowingStream<LinksStreamEventDto, Error> {
    let events = response.asEvents
    return AsyncThrowingStream { continuation in
        for event in events { continuation.yield(event) }
        continuation.finish()
    }
}

fileprivate extension LinksResponseDto {
    var asEvents: [LinksStreamEventDto] {
        links.map { LinksStreamEventDto(type: "link", link: $0, subtitle: nil, error: nil) }
            + subtitles.map { LinksStreamEventDto(type: "subtitle", link: nil, subtitle: $0, error: nil) }
            + [LinksStreamEventDto(type: "done", link: nil, subtitle: nil, error: nil)]
    }
}
