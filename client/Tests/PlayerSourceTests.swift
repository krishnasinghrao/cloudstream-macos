import XCTest
@testable import CloudStream

/// One source at a time: when the next one plays, and what stays when a
/// stream opens anew in another quality.
@MainActor
final class PlayerSourceTests: XCTestCase {
    private var savedLearning = true

    override func setUp() async throws {
        savedLearning = UserPreferences.shared.learnSourceRanking
        UserPreferences.shared.learnSourceRanking = false
    }

    override func tearDown() async throws {
        UserPreferences.shared.learnSourceRanking = savedLearning
    }

    private let episode = EpisodeDto(data: "source-1", name: "One", season: 1, episode: 1, posterUrl: nil, description: nil, score: nil, date: nil,
                                     runTimeMinutes: 24, audio: nil)

    private func series() -> DetailsDto {
        DetailsDto(provider: "source-test", url: "u/source", name: "Source", type: "TvSeries", posterUrl: nil, backgroundPosterUrl: nil,
                   logoUrl: nil, plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
                   comingSoon: false, episodes: [episode], movieData: nil)
    }

    private func link(_ name: String, host: String? = nil) -> StreamLinkDto {
        StreamLinkDto(url: "https://\(host ?? name).example/\(name).mp4", name: name, source: "src-\(name)", quality: 1080, type: "VIDEO")
    }

    private func start(_ links: [StreamLinkDto], limits: (inout GiveUpPolicy) -> Void = { _ in }) -> (PlayerViewModel, FakeTransport) {
        let vm = PlayerViewModel(), fake = FakeTransport()
        vm.showWindow = { _, _ in }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        vm.connectionSpeed = ConnectionSpeed()
        limits(&vm.giveUp)
        vm.playResolved(details: series(), episode: episode, links: links, persistsProgress: false)
        vm.videoView = fake
        return (vm, fake)
    }

    private func settle(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<300 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("it never came to that")
    }

    // MARK: At the start

    func testASilentSourceGivesWayToTheNextOne() async {
        let (vm, fake) = start([link("a"), link("b")]) { $0.silentSource = .milliseconds(50) }
        defer { vm.close() }
        fake.hasAnswered = true
        await settle { vm.activeLink?.name == "b" }
        vm.handleStreamOpened()
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(vm.phase, .loading, "one that is open has the whole load time")
        XCTAssertEqual(vm.activeLink?.name, "b")
    }

    func testAStreamOnItsWayGetsMoreTime() async {
        for (type, address, answered) in [("DASH", "manifest", nil), ("VIDEO", "index.mpd", nil), ("M3U8", "index.m3u8", true)] as [(String, String, Bool?)] {
            let stream = StreamLinkDto(url: "https://a.example/\(address)", name: "a", source: "src-a", quality: 1080, type: type)
            let (vm, fake) = start([stream, link("b")]) { ($0.silentSource, $0.silentStream) = (.milliseconds(40), .milliseconds(600)) }
            fake.hasAnswered = answered
            try? await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(vm.activeLink?.name, "a", type)
            await settle { vm.activeLink?.name == "b" }
            vm.close()
        }
    }

    func testAStreamWhoseHostNeverAnsweredIsLeftAsSoonAsAFile() async {
        let stream = StreamLinkDto(url: "https://a.example/index.m3u8", name: "a", source: "src-a", quality: 1080, type: "M3U8")
        let (vm, fake) = start([stream, link("b")]) { ($0.silentSource, $0.silentStream) = (.milliseconds(40), .seconds(60)) }
        defer { vm.close() }
        fake.hasAnswered = false
        await settle { vm.activeLink?.name == "b" }
    }

    func testABusySiteIsWaitedForAsLongAsItAsks() async {
        let (vm, fake) = start([link("a"), link("b")]) { ($0.rateLimitRetryDelay, $0.silentSource) = (.milliseconds(10), .milliseconds(100)) }
        defer { vm.close() }
        fake.askedToWait = .milliseconds(300)
        let first = vm.loadRequest?.id
        vm.handlePlaybackError(reason: "loading_failed/http_429")
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(vm.loadRequest?.id, first, "not before the time it asked for")
        await settle { vm.loadRequest?.id != first }
        XCTAssertEqual(vm.activeLink?.name, "a", "the same link again")
    }

    func testAPickThatLoadsAgainIsStillAPick() async {
        let (vm, _) = start([link("a"), link("b"), link("c")]) { $0.rateLimitRetryDelay = .milliseconds(10) }
        defer { vm.close() }
        vm.handlePlaybackRestart()
        vm.selectMirror(1)
        let first = vm.loadRequest?.id
        vm.handlePlaybackError(reason: "loading_failed/http_429")
        await settle { vm.loadRequest?.id != first }
        XCTAssertEqual(vm.activeLink?.name, "b")
        vm.handlePlaybackError(reason: "loading_failed")
        XCTAssertEqual(vm.activeLink?.name, "a", "back to what played, not on to one nobody chose")
    }

    func testTheLinksAFailureJumpedOverAreTriedAfterAll() {
        let (vm, _) = start([link("a1", host: "a"), link("a2", host: "a"), link("b"), link("c")])
        defer { vm.close() }
        var tried: [String] = []
        for _ in 0..<3 {
            vm.handlePlaybackError(reason: "silent_source")
            tried.append(vm.activeLink?.name ?? "-")
        }
        XCTAssertEqual(tried, ["b", "c", "a2"], "another host first, and none is left out")
        XCTAssertEqual(vm.phase, .loading)
    }

    // MARK: What the log says

    /// Leaving a source that shows nothing used to leave no trace in the log.
    func testASourceTheUserLeftBeforeItsPictureIsLogged() {
        let (vm, fake) = start([link("a"), link("b")])
        defer { vm.close() }
        fake.complaints = "http: HTTP error 403 Forbidden"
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

    // MARK: Links found ahead

    /// A link found ahead of time that the site now refuses: the same source
    /// plays as soon as it is found again, not after the whole search.
    func testARefusedLinkFoundAheadIsAskedForAgainAndPlaysAsSoonAsItComes() async {
        let vm = PlayerViewModel()
        vm.showWindow = { _, _ in }
        defer { vm.close() }
        vm.isOnline = { true }
        vm.networkSettled = { true }
        let two = EpisodeDto(data: "source-2", name: "Two", season: 1, episode: 2, posterUrl: nil, description: nil, score: nil, date: nil, runTimeMinutes: 24, audio: nil)
        let show = DetailsDto(provider: "source-test", url: "u/source-refused", name: "S", type: "TvSeries", posterUrl: nil, backgroundPosterUrl: nil,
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

    // MARK: Qualities

    private let ladder = HLSLadder(playlist: """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=1900000,RESOLUTION=640x360
        low.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080
        high.m3u8
        """, from: URL(string: "https://h.example/master.m3u8")!)!

    private func startStream() -> (PlayerViewModel, FakeTransport) {
        let stream = StreamLinkDto(url: "https://h.example/master.m3u8", name: "h", source: "src-h", quality: 1080, type: "M3U8")
        let (vm, fake) = start([stream, link("other")])
        vm.handleQualities(ladder, playing: 8_000_000, rate: nil)
        vm.handlePlaybackRestart()
        vm.handleProgress(elapsed: 100, duration: 1440)
        return (vm, fake)
    }

    func testAQualityPickedByHandOpensWhereTheVideoIs() {
        let (vm, _) = startStream()
        defer { vm.close() }
        XCTAssertEqual(vm.streamQualities.map(\.label), ["1080p", "360p"])
        let first = vm.loadRequest
        vm.selectQuality(1_900_000)
        XCTAssertNotEqual(vm.loadRequest?.id, first?.id)
        XCTAssertEqual(vm.loadRequest?.url, first?.url, "the same stream")
        XCTAssertEqual(vm.loadRequest?.startAt, 100)
        XCTAssertEqual(vm.loadRequest?.loading.startsExactly, true)
        XCTAssertEqual(vm.loadRequest?.loading.hls, HLSPlan(isCertain: true, wanted: 1_900_000, ladder: ladder), "nothing is read again")
        XCTAssertEqual(vm.streamQualities.count, 2, "the menu stays")
        vm.handlePlaybackRestart()
        XCTAssertEqual(vm.pickedQuality, 1_900_000)
        vm.selectQuality(nil)
        XCTAssertEqual(vm.loadRequest?.loading.hls?.wanted, 8_000_000, "no speed is known: the best one")
        XCTAssertNil(vm.pickedQuality)
    }

    func testAStreamThatIsTheOnlySourceOffersItsQualities() throws {
        let stream = StreamLinkDto(url: "https://h.example/master.m3u8", name: "h", source: "src-h", quality: 1080, type: "M3U8")
        let (vm, _) = start([stream])
        defer { vm.close() }
        XCTAssertFalse(vm.offersSourcesOrQualities)
        vm.handleQualities(ladder, playing: 8_000_000, rate: nil)
        XCTAssertTrue(vm.offersSourcesOrQualities)

        // Its previews come from the lowest one, also after a reload.
        func preview() throws -> String {
            let url = try XCTUnwrap(vm.scrubPreviews.source).resource.url
            let held = url.replacingOccurrences(of: "lavf://" + HLSLadder.addressPrefix, with: "")
            return String(decoding: try XCTUnwrap(Data(base64Encoded: held)), as: UTF8.self)
        }
        XCTAssertTrue(try preview().contains("low.m3u8"))
        XCTAssertFalse(try preview().contains("high.m3u8"))
        vm.handlePlaybackRestart()
        let source = vm.scrubPreviews.source
        vm.selectQuality(1_900_000)
        XCTAssertEqual(vm.scrubPreviews.source, source, "another quality of the same stream has the same previews")
    }

    func testAQualityThatCanNotBeLoadedGoesBackToTheStream() {
        let (vm, _) = startStream()
        defer { vm.close() }
        vm.selectQuality(1_900_000)
        vm.handlePlaybackError(reason: "loading_failed/http_404")
        XCTAssertEqual(vm.activeLink?.name, "h", "the source is fine")
        XCTAssertNil(vm.loadRequest?.loading.hls?.ladder, "its list is read anew")
        XCTAssertNil(vm.pickedQuality)
        XCTAssertEqual(vm.loadRequest?.startAt, 100)
        vm.handlePlaybackError(reason: "loading_failed/http_404")
        XCTAssertEqual(vm.activeLink?.name, "other")
    }

    /// They may not be read ahead, or start as the player chooses.
    func testAKeyedStreamOpensAsThePlayerChooses() {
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
        let channel = DetailsDto(provider: "source-test", url: "u/channel", name: "Channel", type: "Live", movieData: "c")
        vm.playResolved(details: channel, episode: nil, links: [stream()])
        XCTAssertTrue(vm.isLive)
        XCTAssertNotNil(vm.loadRequest?.loading.hls, "a channel has a choice of quality like any stream")
    }
}
