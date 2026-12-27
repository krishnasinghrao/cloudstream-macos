import XCTest
@testable import CloudStream

/// Pure playback policies.
final class PlaybackPolicyTests: XCTestCase {
    @MainActor
    func testTimelineFormattingRejectsUnsafeNativeTimestampsWithoutTruncatingHours() {
        for value in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, Double(Int.max)] {
            XCTAssertEqual(PlayerTimelineScrubber.timeString(value), "--:--")
        }
        XCTAssertEqual(PlayerTimelineScrubber.timeString(-5), "00:00")
        XCTAssertEqual(PlayerTimelineScrubber.timeString(11_045), "3:04:05")
        XCTAssertEqual(PlayerTimelineScrubber.timeString(2_147_483_652 * 3600.0), "2147483652:00:00")
        XCTAssertNotEqual(PlayerTimelineScrubber.timeString(Double(Int.max).nextDown), "--:--")
    }

    func testOnlyTheCatalogueMakesATitleLive() {
        XCTAssertEqual(PlaybackKind.catalogue("Live"), .live)
        XCTAssertEqual(PlaybackKind.catalogue("LiveStream"), .live)
        XCTAssertEqual(PlaybackKind.catalogue("live stream"), .live)
        for type in ["Movie", "TvSeries", "Anime", "Documentary", "Others", "NSFW"] {
            XCTAssertEqual(PlaybackKind.catalogue(type), .vod, type)
        }
        XCTAssertEqual(PlaybackKind.catalogue(""), .unknown)
    }

    func testLiveSeekTargetsStayInsideWhatIsCached() {
        let ranges = [PlaybackRange(start: 100, end: 160), PlaybackRange(start: 200, end: 230)]
        XCTAssertEqual(PlaybackRange.clamped(120, to: ranges), 120)
        XCTAssertEqual(PlaybackRange.clamped(50, to: ranges), 100)
        XCTAssertEqual(PlaybackRange.clamped(170, to: ranges), 160, "a gap snaps to its nearer edge")
        XCTAssertEqual(PlaybackRange.clamped(195, to: ranges), 200)
        XCTAssertEqual(PlaybackRange.clamped(9_999, to: ranges), 230)
        XCTAssertNil(PlaybackRange.clamped(120, to: []))
        XCTAssertNil(PlaybackRange.clamped(.nan, to: ranges))
        XCTAssertNil(PlaybackRange.clamped(5, to: [PlaybackRange(start: 10, end: 10), PlaybackRange(start: .nan, end: 20)]), "empty and invalid ranges hold nothing")
    }

    func testOneInterruptionSharesADeadlineLoadsAndASingleRefresh() {
        var budget = PlaybackRecoveryBudget(duration: .seconds(45), maximumLoads: 3)
        let start = ContinuousClock.now
        XCTAssertTrue(budget.takeRefresh(now: start))
        XCTAssertFalse(budget.takeRefresh(now: start), "one fresh resolution per interruption")
        XCTAssertTrue(budget.takeLoad(now: start))
        XCTAssertTrue(budget.takeLoad(now: start.advanced(by: .seconds(10))))
        XCTAssertTrue(budget.takeLoad(now: start.advanced(by: .seconds(20))))
        XCTAssertFalse(budget.takeLoad(now: start.advanced(by: .seconds(21))), "the loads are spent")
        budget.reset()
        XCTAssertTrue(budget.takeLoad(now: start.advanced(by: .seconds(100))))
        XCTAssertFalse(budget.takeLoad(now: start.advanced(by: .seconds(146))), "the deadline started with the first attempt")
        XCTAssertFalse(budget.takeRefresh(now: start.advanced(by: .seconds(146))))
    }

    func testRecoveryNeedsThirtySecondsOfContinuousProgressAfterAnInterruption() {
        var health = PlaybackHealthWindow()
        let now = ContinuousClock.now
        for second in 0..<20 {
            XCTAssertFalse(health.recordProgress(now: now.advanced(by: .seconds(second))))
        }
        // Pause, buffering and seeking all interrupt this same policy window.
        health.interrupt()
        let resumed = now.advanced(by: .seconds(120))
        for second in 0..<30 {
            XCTAssertFalse(health.recordProgress(now: resumed.advanced(by: .seconds(second))))
        }
        XCTAssertTrue(health.recordProgress(now: resumed.advanced(by: .seconds(30))))
    }

    func testMissingClockProgressCannotCountAsHealthyPlayback() {
        var health = PlaybackHealthWindow()
        let now = ContinuousClock.now
        for second in 0..<20 {
            XCTAssertFalse(health.recordProgress(now: now.advanced(by: .seconds(second))))
        }
        // A gap in the samples (a frozen clock) starts the window over.
        let resumed = now.advanced(by: .seconds(60))
        for second in 0..<30 {
            XCTAssertFalse(health.recordProgress(now: resumed.advanced(by: .seconds(second))))
        }
        XCTAssertTrue(health.recordProgress(now: resumed.advanced(by: .seconds(30))))
    }

    private func link(_ source: String, _ quality: Int) -> StreamLinkDto {
        StreamLinkDto(url: "https://cdn/\(source)/\(quality)", name: source, source: source, quality: quality, type: "video")
    }

    // MARK: Stream info

    func testStreamInfoNamesCodecsColourAndHDR() {
        var info = StreamInfo()
        info.apply("dwidth", .int64(3840)); info.apply("dheight", .int64(1600))
        info.apply("video-codec", .string("H.265 / HEVC (High Efficiency Video Coding)"))
        info.apply("video-params/primaries", .string("bt.2020")); info.apply("video-params/gamma", .string("pq"))
        info.apply("hwdec-current", .string("videotoolbox")); info.renderer = "gpu"
        XCTAssertEqual(info.summary, "3840×1600 · H.265 · BT.2020 / PQ · HDR10 · VideoToolbox · GPU")
        XCTAssertEqual(StreamInfo.shortCodec("Google VP9"), "VP9")
        XCTAssertEqual(StreamInfo.shortCodec("Alliance for Open Media AV1"), "AV1")
        XCTAssertEqual(StreamInfo.shortCodec("H.264 / AVC / MPEG-4 AVC / MPEG-4 part 10"), "H.264")
        info.apply("current-tracks/video/dolby-vision-profile", .int64(5))
        XCTAssertEqual(info.dynamicRange, "Dolby Vision 5")
        info.apply("video-params/gamma", .string("")) // no video: cleared
        info.apply("current-tracks/video/dolby-vision-profile", .int64(0))
        XCTAssertEqual(info.dynamicRange, "—")
    }

    // MARK: LinkRanker

    func testDolbyVisionOnlyLinksGoLastWithinTheirTierButHDR10BasedOnesDoNot() {
        func named(_ name: String, _ quality: Int) -> StreamLinkDto {
            StreamLinkDto(url: "https://cdn/\(name)", name: name, source: "Src", quality: quality, type: "video")
        }
        let links = [named("Src 2160p DV", 2160), named("Src 2160p DV HDR10", 2160), named("Src 1080p", 1080),
                     named("Src 2160p Dolby Vision", 2160)]
        XCTAssertEqual(LinkRanker.rank(links, .none).map(\.name),
                       ["Src 2160p DV HDR10", "Src 1080p", "Src 2160p DV", "Src 2160p Dolby Vision"])
        XCTAssertFalse(LinkRanker.isDolbyVisionOnly(named("Server DVD-Rip", 720)), "words containing dv are not Dolby Vision")
    }

    func testDolbyVisionOnlyLinksFollowCompatibleOnesAcrossSourceTiersAndMemory() {
        let dolbyOnly = StreamLinkDto(url: "https://cdn/fav-dv", name: "Fav 2160p DV", source: "Fav", quality: 2160, type: "video")
        let other = link("Other", 1080)
        let preferFav = SourcePreferences(priority: ["fav"], avoided: [], maxQuality: 0)
        // A preferred source's Dolby Vision-only stream shows green or purple:
        // a compatible stream from any other source plays first.
        XCTAssertEqual(LinkRanker.rank([dolbyOnly, other], preferFav).map(\.url), [other.url, dolbyOnly.url])
        let remembered = LinkRanker.rank([dolbyOnly, other], .none, remembered: RememberedSource(key: LinkRanker.sourceKey(dolbyOnly), quality: 2160))
        XCTAssertEqual(remembered.map(\.url), [other.url, dolbyOnly.url], "a remembered DV-only mirror still goes last")
    }

    func testDefaultOrderIsBestQualityFirstAndStable() {
        let links = [link("A", 720), link("B", 1080), link("C", 720), link("D", 0)]
        XCTAssertEqual(LinkRanker.rank(links, .none).map(\.source), ["B", "A", "C", "D"])
    }

    func testPreferredSourcesWinOverQuality() {
        let links = [link("Fast", 1080), link("Reliable", 720), link("Other", 2160)]
        let prefs = SourcePreferences(priority: ["reliable"], avoided: [], maxQuality: 0)
        XCTAssertEqual(LinkRanker.rank(links, prefs).map(\.source), ["Reliable", "Other", "Fast"])
    }

    func testAvoidedSourcesGoLastButAreKept() {
        let links = [link("Bad", 2160), link("Ok", 480)]
        let prefs = SourcePreferences(priority: [], avoided: ["bad"], maxQuality: 0)
        XCTAssertEqual(LinkRanker.rank(links, prefs).map(\.source), ["Ok", "Bad"])
    }

    func testQualityCapPrefersClosestAtOrBelow() {
        let links = [link("A", 2160), link("B", 1080), link("C", 720), link("D", 1440)]
        let prefs = SourcePreferences(priority: [], avoided: [], maxQuality: 1080)
        XCTAssertEqual(LinkRanker.rank(links, prefs).map(\.quality), [1080, 720, 1440, 2160])
    }

    func testRememberedSourceGoesFirstWithItsPickedQuality() {
        let links = [link("Fast", 1080), link("Mine", 1080), link("Mine", 720), link("Other", 2160)]
        let prefs = SourcePreferences(priority: ["fast"], avoided: ["mine"], maxQuality: 0)
        let ranked = LinkRanker.rank(links, prefs, remembered: RememberedSource(key: "mine", quality: 720))
        XCTAssertEqual(ranked.map { "\($0.source) \($0.quality)" }, ["Mine 720", "Mine 1080", "Fast 1080", "Other 2160"])
    }

    func testRememberedSourceThatIsNotOfferedLeavesTheOrderAlone() {
        let links = [link("A", 720), link("B", 1080)]
        XCTAssertEqual(LinkRanker.rank(links, .none, remembered: RememberedSource(key: "gone", quality: 1080)),
                       LinkRanker.rank(links, .none))
        XCTAssertEqual(LinkRanker.rank(links, .none, remembered: nil), LinkRanker.rank(links, .none))
    }

    func testSourceKeyIsCaseAndWhitespaceInsensitive() {
        XCTAssertEqual(LinkRanker.sourceKey("  MirrorOne "), "mirrorone")
    }

    func testDownloadsUseTheSameSourcePriority() {
        let links = [link("A", 1080), link("B", 720)]
        let ordered = DownloadPolicy.orderedCandidates(links, preferredQuality: 0, sources: SourcePreferences(priority: ["b"]))
        XCTAssertEqual(ordered.map(\.source), ["B", "A"])
    }

    // MARK: Chapters

    func testChapterTitlesClassify() {
        XCTAssertEqual(ChapterClassifier.kind(for: "Opening"), .intro)
        XCTAssertEqual(ChapterClassifier.kind(for: "OP2"), .intro)
        XCTAssertEqual(ChapterClassifier.kind(for: "Intro"), .intro)
        XCTAssertEqual(ChapterClassifier.kind(for: "Ending"), .credits)
        XCTAssertEqual(ChapterClassifier.kind(for: "ED"), .credits)
        XCTAssertEqual(ChapterClassifier.kind(for: "End Credits"), .credits)
        XCTAssertEqual(ChapterClassifier.kind(for: "Recap"), .recap)
        XCTAssertEqual(ChapterClassifier.kind(for: "Next Episode Preview"), .preview)
        XCTAssertNil(ChapterClassifier.kind(for: "Part A"))
        XCTAssertNil(ChapterClassifier.kind(for: "Development"), "substring 'op' must not match")
        XCTAssertNil(ChapterClassifier.kind(for: nil))
    }

    func testSegmentsUseNextChapterAsEnd() {
        let chapters = [
            MpvChapter(index: 0, title: "Prologue", time: 0),
            MpvChapter(index: 1, title: "Opening", time: 60),
            MpvChapter(index: 2, title: "Part A", time: 150),
            MpvChapter(index: 3, title: "Ending", time: 1300),
        ]
        let segments = ChapterClassifier.segments(from: chapters, duration: 1420)
        XCTAssertEqual(segments, [
            SkipSegment(kind: .intro, start: 60, end: 150),
            SkipSegment(kind: .credits, start: 1300, end: 1420),
        ])
        XCTAssertTrue(segments[0].contains(100))
        XCTAssertFalse(segments[0].contains(149.5), "hidden in the last second")
    }

    func testDegenerateSegmentsAreDropped() {
        let chapters = [MpvChapter(index: 0, title: "Opening", time: 10), MpvChapter(index: 1, title: "A", time: 11)]
        XCTAssertTrue(ChapterClassifier.segments(from: chapters, duration: 1000).isEmpty)
    }

    func testChapterNodeParsing() {
        let node: MpvNodeReader.NodeValue = .array([
            .map(["title": .string("Opening"), "time": .double(12.5)]),
            .map(["time": .int(90)]),
            .map(["title": .string("broken")]),
        ])
        let chapters = MpvNodeReader.chapters(from: node)
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters[0].title, "Opening")
        XCTAssertEqual(chapters[1].time, 90)
        XCTAssertNil(chapters[1].title)
    }

    // MARK: Up next

    func testUpNextStartsBeforeTheEnd() {
        XCTAssertEqual(UpNextPolicy.countdownStart(duration: 1440, countdown: 10, creditsStart: nil), 1430)
        XCTAssertNil(UpNextPolicy.countdownStart(duration: 1440, countdown: 0, creditsStart: nil))
        XCTAssertNil(UpNextPolicy.countdownStart(duration: 30, countdown: 10, creditsStart: nil), "clips never count down")
    }

    func testUpNextStartsAtCreditsWhenMarked() {
        XCTAssertEqual(UpNextPolicy.countdownStart(duration: 1440, countdown: 10, creditsStart: 1320), 1320)
        // A "credits" chapter in the first half is mislabelled — ignore it.
        XCTAssertEqual(UpNextPolicy.countdownStart(duration: 1440, countdown: 10, creditsStart: 200), 1430)
    }

    // MARK: Languages & tracks

    func testLanguageMatcherNormalisesCommonForms() {
        XCTAssertEqual(LanguageMatcher.code("en"), "en")
        XCTAssertEqual(LanguageMatcher.code("eng"), "en")
        XCTAssertEqual(LanguageMatcher.code("en-US"), "en")
        XCTAssertEqual(LanguageMatcher.code("English"), "en")
        XCTAssertEqual(LanguageMatcher.code("English (CC)"), "en")
        XCTAssertEqual(LanguageMatcher.code("spa"), "es")
        XCTAssertNil(LanguageMatcher.code(""))
        XCTAssertTrue(LanguageMatcher.matches("jpn", "ja"))
        XCTAssertFalse(LanguageMatcher.matches("en", "es"))
    }

    private func track(_ id: Int64, _ type: String, lang: String?, title: String? = nil) -> MpvTrack {
        MpvTrack(id: id, type: type, title: title, lang: lang, codec: nil)
    }

    func testRememberedLanguagesAreSelected() {
        var remembered = TitlePlaybackSnapshot()
        remembered.audioLanguage = "ja"
        remembered.subtitleLanguage = "English"
        let plan = TrackSelectionPolicy.plan(
            audio: [track(1, "audio", lang: "eng"), track(2, "audio", lang: "jpn")],
            subtitles: [track(3, "sub", lang: "spa"), track(4, "sub", lang: "eng")],
            remembered: remembered,
            preferredSubtitleLanguages: [],
            autoSelectSubtitles: false,
        )
        XCTAssertEqual(plan, .init(audioTrack: 2, subtitleTrack: 4, isComplete: true))
    }

    func testThePreferredAudioPicksAmongAFilesTracks() {
        func audio(_ wishes: [String], _ tracks: [MpvTrack], remembered: TitlePlaybackSnapshot? = nil) -> Int64? {
            TrackSelectionPolicy.plan(audio: tracks, subtitles: [], remembered: remembered, preferredSubtitleLanguages: [],
                                      autoSelectSubtitles: false, preferredAudio: wishes).audioTrack
        }
        let tracks = [track(1, "audio", lang: "hin"), track(2, "audio", lang: "eng")]
        XCTAssertEqual(audio(["en"], tracks), 2)
        XCTAssertEqual(audio(["fr", "hi"], tracks), 1)
        XCTAssertNil(audio(["original", "en"], tracks), "nobody says which one is the original: the file's own choice stays")
        XCTAssertEqual(audio(["original"], [tracks[0], track(3, "audio", lang: nil, title: "Original audio")]), 3)
        XCTAssertNil(audio(["en"], [track(1, "audio", lang: "eng")]), "one track needs no choice")
        var remembered = TitlePlaybackSnapshot()
        remembered.audioLanguage = "hi"
        XCTAssertEqual(audio(["en"], tracks, remembered: remembered), 1, "the title's own choice wins")
        XCTAssertEqual(TrackSelectionPolicy.languages(remembered: nil, preferredSubtitleLanguages: [], autoSelectSubtitles: false, preferredAudio: ["fr", "original", "en"]).audio, ["fr"])
    }

    func testAFileOpensWithTheLanguagesThePlanWillPick() {
        var remembered = TitlePlaybackSnapshot()
        XCTAssertEqual(TrackSelectionPolicy.languages(remembered: nil, preferredSubtitleLanguages: ["en"], autoSelectSubtitles: false), .init(),
                       "Nothing asked for: the file's own default tracks")
        XCTAssertEqual(TrackSelectionPolicy.languages(remembered: remembered, preferredSubtitleLanguages: ["en", "spa"], autoSelectSubtitles: true),
                       .init(subtitles: ["en", "es"]))
        remembered.audioLanguage = "jpn"
        remembered.subtitleLanguage = "English (CC)"
        XCTAssertEqual(TrackSelectionPolicy.languages(remembered: remembered, preferredSubtitleLanguages: ["es"], autoSelectSubtitles: true),
                       .init(audio: ["ja"], subtitles: ["en"]))
        remembered.subtitlesOff = true
        XCTAssertEqual(TrackSelectionPolicy.languages(remembered: remembered, preferredSubtitleLanguages: ["es"], autoSelectSubtitles: true),
                       .init(audio: ["ja"]))
    }

    func testNonmatchingAudioKeepsWaitingAndMainDefaultWinsOverCommentary() {
        var remembered = TitlePlaybackSnapshot()
        remembered.audioLanguage = "ja"
        let early = TrackSelectionPolicy.plan(audio: [track(1, "audio", lang: "en")], subtitles: [], remembered: remembered, preferredSubtitleLanguages: [], autoSelectSubtitles: false)
        XCTAssertFalse(early.isComplete)
        var commentary = track(2, "audio", lang: "ja")
        commentary.isCommentary = true
        var main = track(3, "audio", lang: "ja")
        main.isDefault = true
        let late = TrackSelectionPolicy.plan(audio: [commentary, main], subtitles: [], remembered: remembered, preferredSubtitleLanguages: [], autoSelectSubtitles: false)
        XCTAssertTrue(late.isComplete)
        XCTAssertEqual(late.audioTrack, 3)
    }

    func testExplicitCommentaryIdentitySurvivesNativeTrackIDChanges() {
        var commentary = track(2, "audio", lang: "ja", title: "Commentary")
        commentary.isCommentary = true
        var remembered = TitlePlaybackSnapshot()
        remembered.audioLanguage = "ja"
        remembered.audioTrackKey = commentary.preferenceKey
        let plan = TrackSelectionPolicy.plan(audio: [track(1, "audio", lang: "ja"), commentary], subtitles: [], remembered: remembered, preferredSubtitleLanguages: [], autoSelectSubtitles: false)
        XCTAssertEqual(plan.audioTrack, 2)
    }

    func testAudioDescriptionRoleIsDistinctAndManualChoiceIsRemembered() {
        var description = track(2, "audio", lang: "en")
        description.isAudioDescription = true
        let main = track(1, "audio", lang: "en")
        description.isSelected = true
        let defaultPlan = TrackSelectionPolicy.plan(audio: [description, main], subtitles: [], remembered: nil, preferredSubtitleLanguages: [], autoSelectSubtitles: false)
        XCTAssertEqual(defaultPlan.audioTrack, 1, "Native automatic selection must not prefer description when main audio is offered")
        var remembered = TitlePlaybackSnapshot()
        remembered.audioLanguage = "en"
        let automatic = TrackSelectionPolicy.plan(audio: [description, main], subtitles: [], remembered: remembered, preferredSubtitleLanguages: [], autoSelectSubtitles: false)
        XCTAssertEqual(automatic.audioTrack, 1)
        XCTAssertTrue(description.label.contains("Audio description"))
        XCTAssertFalse(description.label.contains("Commentary"))
        remembered.audioTrackKey = description.preferenceKey
        let manual = TrackSelectionPolicy.plan(audio: [description, main], subtitles: [], remembered: remembered, preferredSubtitleLanguages: [], autoSelectSubtitles: false)
        XCTAssertEqual(manual.audioTrack, 2)
    }

    func testSubtitlesOffIsRemembered() {
        var remembered = TitlePlaybackSnapshot()
        remembered.subtitlesOff = true
        let plan = TrackSelectionPolicy.plan(audio: [], subtitles: [track(3, "sub", lang: "en")], remembered: remembered, preferredSubtitleLanguages: ["en"], autoSelectSubtitles: true)
        XCTAssertEqual(plan.subtitleTrack, 0)
    }

    func testAutoSelectFollowsLanguageOrderAndWaitsForLateTracks() {
        let early = TrackSelectionPolicy.plan(audio: [], subtitles: [track(1, "sub", lang: "fr")], remembered: nil, preferredSubtitleLanguages: ["es", "en"], autoSelectSubtitles: true)
        XCTAssertNil(early.subtitleTrack)
        XCTAssertFalse(early.isComplete, "keep waiting for the wanted language")

        let late = TrackSelectionPolicy.plan(audio: [], subtitles: [track(1, "sub", lang: "fr"), track(2, "sub", lang: "en"), track(3, "sub", lang: "es")], remembered: nil, preferredSubtitleLanguages: ["es", "en"], autoSelectSubtitles: true)
        XCTAssertEqual(late.subtitleTrack, 3)
    }

    func testNoWishesMeansNoChange() {
        let plan = TrackSelectionPolicy.plan(audio: [track(1, "audio", lang: "en")], subtitles: [track(2, "sub", lang: "en")], remembered: nil, preferredSubtitleLanguages: ["en"], autoSelectSubtitles: false)
        XCTAssertEqual(plan, .init(audioTrack: nil, subtitleTrack: nil, isComplete: true))
    }

    // MARK: Local subtitles & learned intro

    @MainActor
    func testWantedLanguagesAndLocalFilesSurviveALongSubtitleList() throws {
        func remote(_ index: Int, _ language: String, label: String? = nil) throws -> PlaybackSubtitle {
            try .remote(SubtitleDto(url: "https://subs/\(index).srt", language: language, label: label, mimeType: nil))
        }
        var list = try (0..<40).map { try remote($0, "fr") }
        list[30] = try remote(30, "English (CC)")
        list[35] = try remote(35, "und", label: "German")
        list.append(list[0])
        let file = URL(fileURLWithPath: "/tmp/mine.srt")
        let local = try PlaybackSubtitle.authorizedLocal(SubtitleDto(url: file.path, language: "und", label: nil, mimeType: nil), file: file)

        let kept = SubtitleSelection.attachable(remote: list, local: [local], wanted: ["de", "en"])
        var expected = ["https://subs/35.srt", "https://subs/30.srt"]
        expected += (0..<14).map { "https://subs/\($0).srt" }
        expected.append(file.path)
        XCTAssertEqual(kept.map(\.resource.url), expected)
        XCTAssertEqual(SubtitleSelection.attachable(remote: Array(list.prefix(3)), local: [], wanted: []), Array(list.prefix(3)))

        // Late ones: any language up to the cap, then only a few wanted ones.
        XCTAssertTrue(SubtitleSelection.acceptsLate(try remote(50, "fr"), attached: Array(list.prefix(15)) + [local], wanted: ["en"]))
        var attached = Array(list.prefix(SubtitleSelection.cap)) + [local]
        XCTAssertFalse(SubtitleSelection.acceptsLate(try remote(50, "fr"), attached: attached, wanted: ["en"]))
        for index in 60..<(60 + SubtitleSelection.lateAllowance) {
            let late = try remote(index, "en")
            XCTAssertTrue(SubtitleSelection.acceptsLate(late, attached: attached, wanted: ["en"]))
            attached.append(late)
            XCTAssertFalse(SubtitleSelection.acceptsLate(late, attached: attached, wanted: ["en"]), "already there")
        }
        XCTAssertFalse(SubtitleSelection.acceptsLate(try remote(70, "en"), attached: attached, wanted: ["en"]))
    }

    @MainActor
    func testLocalSubtitleFileRecognition() {
        let dto = PlayerViewModel.localSubtitle(for: URL(fileURLWithPath: "/tmp/Show.S01E02.en.srt"))
        XCTAssertEqual(dto?.language, "en")
        XCTAssertEqual(dto?.label, "Show.S01E02.en.srt")
        XCTAssertEqual(PlayerViewModel.localSubtitle(for: URL(fileURLWithPath: "/tmp/Show.ass"))?.language, "und")
        XCTAssertNil(PlayerViewModel.localSubtitle(for: URL(fileURLWithPath: "/tmp/movie.mkv")))
        XCTAssertNil(PlayerViewModel.localSubtitle(for: URL(string: "https://example.com/a.srt")!))
    }

    func testLearnedIntroSanity() {
        var prefs = TitlePlaybackSnapshot()
        prefs.introStart = 30
        prefs.introEnd = 115
        XCTAssertEqual(prefs.introSegment, SkipSegment(kind: .intro, start: 30, end: 115))
        prefs.introEnd = 32
        XCTAssertNil(prefs.introSegment, "too short to be an intro")
        prefs.introEnd = 1000
        XCTAssertNil(prefs.introSegment, "too long to be an intro")
    }

    @MainActor
    func testTitlePlaybackPrefsRoundTrip() throws {
        let store = LibraryStore(inMemory: true)
        XCTAssertNil(try store.playbackPrefs(itemID: "p|u"))
        let before = store.version
        try store.updatePlaybackPrefs(itemID: "p|u") { $0.speed = 1.5; $0.audioLanguage = "ja" }
        try store.updatePlaybackPrefs(itemID: "p|u") { $0.subtitleDelay = -0.4 }
        let prefs = try store.playbackPrefs(itemID: "p|u")
        XCTAssertEqual(prefs?.speed, 1.5)
        XCTAssertEqual(prefs?.audioLanguage, "ja")
        XCTAssertEqual(prefs?.subtitleDelay, -0.4)
        XCTAssertNil(prefs?.rememberedSource)
        try store.updatePlaybackPrefs(itemID: "p|u") { $0.source = "mirrorone"; $0.sourceQuality = 720 }
        XCTAssertEqual(try store.playbackPrefs(itemID: "p|u")?.rememberedSource, RememberedSource(key: "mirrorone", quality: 720))
        XCTAssertEqual(try store.playbackPrefs(itemID: "p|u")?.speed, 1.5)
        XCTAssertEqual(store.version, before, "playback memory must not re-render library views")
    }

    // MARK: Playback sequence

    private func sequenceEpisode(_ number: Int?, season: Int? = 1, audio: String? = nil, data: String? = nil) -> EpisodeDto {
        EpisodeDto(data: data ?? "s\(season ?? -1)e\(number ?? -1)\(audio ?? "")", name: nil, season: season, episode: number,
                   posterUrl: nil, description: nil, score: nil, date: nil, runTimeMinutes: nil, audio: audio)
    }

    private func sequenceDetails(_ episodes: [EpisodeDto]) -> DetailsDto {
        DetailsDto(provider: "P", url: "u", name: "S", type: "Anime", posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil,
                   plot: nil, year: nil, durationMinutes: nil, score: nil, tags: [], actors: [], contentRating: nil,
                   comingSoon: false, episodes: episodes, movieData: nil)
    }

    func testSequenceFollowsEditionAndViewingOrderNotProviderOrder() {
        // Provider order interleaves editions and lists season 2 first.
        let s2 = sequenceEpisode(1, season: 2, audio: "sub")
        let e2sub = sequenceEpisode(2, audio: "sub"), e1dub = sequenceEpisode(1, audio: "dub")
        let e1sub = sequenceEpisode(1, audio: "sub"), e2dub = sequenceEpisode(2, audio: "dub")
        let details = sequenceDetails([s2, e2sub, e1dub, e1sub, e2dub])

        let sub = PlaybackSequence(details: details, containing: e1sub)
        XCTAssertEqual(sub.edition, "sub")
        XCTAssertEqual(sub.episodes, [e1sub, e2sub, s2])
        XCTAssertEqual(sub.next(after: e1sub), e2sub)
        XCTAssertEqual(sub.next(after: e2sub), s2)
        XCTAssertNil(sub.next(after: s2))
        XCTAssertNil(sub.previous(before: e1sub))
        XCTAssertEqual(sub.previous(before: s2), e2sub)

        // An alternate edition the user started stays the session's edition.
        let dub = PlaybackSequence(details: details, containing: e2dub)
        XCTAssertEqual(dub.episodes, [e1dub, e2dub])
        XCTAssertEqual(dub.previous(before: e2dub), e1dub)
        XCTAssertNil(dub.next(after: e2dub), "autoplay must not cross into the other edition")
        XCTAssertNil(dub.next(after: e1sub), "an episode outside the sequence has no neighbours")

        // The details screen and the player agree for the same edition.
        XCTAssertEqual(PlaybackSequence(episodes: details.episodes, edition: "sub"), sub)
    }

    func testSequenceKeepsProviderOrderForMissingCoordinatesAndUnavailableEdition() {
        let special = sequenceEpisode(nil, season: nil, data: "special"), ova = sequenceEpisode(nil, season: nil, data: "ova")
        let one = sequenceEpisode(1, season: nil), two = sequenceEpisode(2, season: nil)
        let sequence = PlaybackSequence(episodes: [special, two, ova, one], edition: "dub")
        XCTAssertNil(sequence.edition, "an edition the title lacks is not applied")
        XCTAssertEqual(sequence.episodes, [one, two, special, ova])
        XCTAssertTrue(PlaybackSequence(details: sequenceDetails([one]), containing: nil).episodes.isEmpty)
    }

    func testSpecialsComeAfterTheSeasonsAndAreNotPlayedNext() {
        let special1 = sequenceEpisode(1, season: 0), special2 = sequenceEpisode(2, season: 0)
        let extra = sequenceEpisode(1, season: nil), one = sequenceEpisode(1), two = sequenceEpisode(1, season: 2)
        let sequence = PlaybackSequence(episodes: [extra, special2, two, special1, one], edition: nil)
        XCTAssertEqual(sequence.episodes, [one, two, special1, special2, extra])
        XCTAssertEqual(PlaybackSequence.regularEpisodes([extra, special2, two, special1, one]), [two, one], "the given order is kept")
        XCTAssertEqual(sequence.next(after: one), two)
        XCTAssertNil(sequence.next(after: two), "the last regular episode does not lead into the specials")
        XCTAssertEqual(sequence.next(after: special1), special2)
        XCTAssertEqual(sequence.next(after: special2), extra)
        XCTAssertEqual(sequence.peers(of: two), [one, two], "marking earlier episodes leaves specials alone")
        XCTAssertEqual(sequence.peers(of: special2), [special1, special2, extra])

        // Without numbered seasons only a marked special is one.
        XCTAssertEqual(PlaybackSequence(episodes: [special1, extra], edition: nil).episodes, [extra, special1])
        XCTAssertEqual(PlaybackSequence.regularEpisodes([special1, extra]), [extra])
        XCTAssertEqual(PlaybackSequence.regularEpisodes([special1, special2]), [special1, special2], "a title of specials only plays them")
    }

    func testPlayStartsWithTheShowUnlessASpecialIsInProgress() {
        func history(_ episode: EpisodeDto, position: Double = 1440, watched: Bool = true) -> EpisodeProgressSnapshot {
            EpisodeProgressSnapshot(episodeData: episode.data, positionSeconds: position, durationSeconds: 1440, watched: watched, updatedAt: Date())
        }
        let special = sequenceEpisode(1, season: 0), one = sequenceEpisode(1), two = sequenceEpisode(2)
        let episodes = PlaybackSequence(episodes: [special, one, two], edition: nil).episodes
        XCTAssertEqual(NextEpisodeResolver.pick(episodes: episodes, progress: [:], lastEpisodeData: nil), .init(episode: one, resumeAt: nil))
        let finished = [one.data: history(one), two.data: history(two)]
        XCTAssertEqual(NextEpisodeResolver.pick(episodes: episodes, progress: finished, lastEpisodeData: two.data),
                       .init(episode: one, resumeAt: nil), "a finished show offers a rewatch, not a special")
        XCTAssertEqual(NextEpisodeResolver.pick(episodes: episodes, progress: [special.data: history(special, position: 300, watched: false)],
                                                lastEpisodeData: special.data), .init(episode: special, resumeAt: 300))
    }

    @MainActor
    func testPlayerNeighboursUseTheSessionSequence() {
        let e2sub = sequenceEpisode(2, audio: "sub"), e1dub = sequenceEpisode(1, audio: "dub")
        let e1sub = sequenceEpisode(1, audio: "sub"), e2dub = sequenceEpisode(2, audio: "dub")
        let details = sequenceDetails([e2sub, e1dub, e1sub, e2dub])
        let link = StreamLinkDto(url: "https://cdn.example/v.mp4", name: "n", source: "s", quality: 720, type: "video")
        let player = PlayerViewModel()
        defer { player.close() }
        player.playResolved(details: details, episode: e1sub, links: [link], persistsProgress: false)
        XCTAssertEqual(player.session?.sequence.episodes, [e1sub, e2sub])
        XCTAssertTrue(player.hasNextEpisode)
        XCTAssertFalse(player.hasPreviousEpisode, "raw provider order would report the dub episode before it")
        player.playResolved(details: details, episode: e2dub, links: [link], persistsProgress: false)
        XCTAssertFalse(player.hasNextEpisode)
        XCTAssertTrue(player.hasPreviousEpisode)
    }

    @MainActor
    func testSeekSymbolFallback() {
        XCTAssertEqual(PlayerHUDView.seekSymbol("goforward", 10), "goforward.10")
        XCTAssertEqual(PlayerHUDView.seekSymbol("goforward", 7), "goforward")
    }
}

/// The source list remembers when and where each source was used,
/// and can forget.
@MainActor
final class SourceListTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_700_000_000)

    private func preferences() -> (UserPreferences, UserDefaults) {
        let suite = AppEnvironment.scratchDefaults("cs-sources-\(UUID().uuidString)")!
        return (UserPreferences(defaults: suite), suite)
    }

    private func link(name: String = "Link", source: String) -> StreamLinkDto {
        StreamLinkDto(url: "https://example.com/\(UUID().uuidString).mp4", name: name, source: source, quality: 1080, type: "video")
    }

    private func source(_ key: String, seen: Date, providers: [String]) -> KnownSource {
        KnownSource(key: key, displayName: key.capitalized, lastSeen: seen, providerIDs: providers)
    }

    func testNotingSkipsFileNamesAndRefreshesTheLastUse() {
        let (prefs, _) = preferences()
        prefs.noteSources([
            link(name: "A", source: "Alpha"),
            link(name: "Episode.1.1080p.mkv", source: ""),
            link(name: "Server 2", source: ""),
            link(name: "Show S01E02 720p", source: ""),
            link(name: "A very long link name that is surely a title", source: ""),
        ], providerID: "provider-1", now: day)
        XCTAssertEqual(prefs.knownSources.map(\.key), ["alpha", "server 2"])

        prefs.noteSources([link(source: " ALPHA ")], providerID: "provider-2", now: day.addingTimeInterval(60))
        XCTAssertEqual(prefs.knownSources.first?.key, "alpha")
        XCTAssertEqual(prefs.knownSources.first?.displayName, "ALPHA")
        XCTAssertEqual(prefs.knownSources.first?.lastSeen, day.addingTimeInterval(60))
        XCTAssertEqual(prefs.knownSources.first?.providerIDs, ["provider-2", "provider-1"])
        XCTAssertEqual(prefs.knownSources.count, 2)
    }

    func testTheCapDropsTheLeastRecentlyUsed() {
        let (prefs, _) = preferences()
        for index in 0..<UserPreferences.knownSourcesLimit {
            prefs.noteSources([link(source: "s\(index)")], providerID: "p", now: day.addingTimeInterval(Double(index)))
        }
        prefs.noteSources([link(source: "s0")], providerID: "p", now: day.addingTimeInterval(1_000))
        for index in 0..<5 {
            prefs.noteSources([link(source: "new\(index)")], providerID: "p", now: day.addingTimeInterval(2_000 + Double(index)))
        }
        let keys = Set(prefs.knownSources.map(\.key))
        XCTAssertEqual(prefs.knownSources.count, UserPreferences.knownSourcesLimit)
        XCTAssertTrue(keys.contains("s0"), "a source used again is kept")
        for index in 1...5 { XCTAssertFalse(keys.contains("s\(index)")) }
        XCTAssertTrue(keys.contains("s6"))
        XCTAssertEqual(prefs.knownSources.first?.key, "new4")
    }

    func testRemoveDropsASourceFromEveryBucket() {
        let (prefs, suite) = preferences()
        prefs.noteSources([link(source: "A"), link(source: "B"), link(source: "C")], providerID: "p", now: day)
        prefs.sourcePriority = ["a", "c"]
        prefs.avoidedSources = ["b"]
        prefs.removeSources(["a", "b"])
        XCTAssertEqual(prefs.knownSources.map(\.key), ["c"])
        XCTAssertEqual(prefs.sourcePriority, ["c"])
        XCTAssertEqual(prefs.avoidedSources, [])
        let reopened = UserPreferences(defaults: suite)
        XCTAssertEqual(reopened.knownSources.map(\.key), ["c"])
        XCTAssertEqual(reopened.sourcePriority, ["c"])
    }

    func testCleanUpOffersExactlyTheExpectedSources() {
        let now = day
        let old = now.addingTimeInterval(-91 * 86_400)
        let recent = now.addingTimeInterval(-10 * 86_400)
        let sources = [
            source("gone", seen: recent, providers: ["removed"]),
            source("gone-ranked", seen: recent, providers: ["removed"]),
            source("stale", seen: old, providers: ["kept"]),
            source("stale-ranked", seen: old, providers: ["kept"]),
            source("shared", seen: recent, providers: ["removed", "kept"]),
            source("legacy", seen: recent, providers: []),
            source("fresh", seen: recent, providers: ["kept"]),
        ]
        let ranked: Set<String> = ["gone-ranked", "stale-ranked"]
        let candidates = SourceCleanup.candidates(sources: sources, ranked: ranked, installedProviders: ["kept"], now: now)
        XCTAssertEqual(candidates.map(\.key), ["gone", "gone-ranked", "stale"])
        XCTAssertEqual(candidates.map(\.reason), [.uninstalled, .uninstalled, .unused])
        XCTAssertEqual(candidates.map(\.ranked), [false, true, false])
        XCTAssertEqual(SourceCleanup.defaultSelection(candidates), ["gone", "stale"], "a ranked source is removed only when ticked")

        let unknown = SourceCleanup.candidates(sources: sources, ranked: ranked, installedProviders: nil, now: now)
        XCTAssertEqual(unknown.map(\.key), ["stale"], "an incomplete extension list makes nothing look uninstalled")
    }

    func testUninstallPrunesOnlyDefaultSources() {
        let (prefs, _) = preferences()
        prefs.knownSources = [
            source("only-removed", seen: day, providers: ["x"]),
            source("ranked-removed", seen: day, providers: ["x"]),
            source("avoided-removed", seen: day, providers: ["x"]),
            source("also-installed", seen: day, providers: ["x", "y"]),
            source("other", seen: day, providers: ["z"]),
            source("legacy", seen: day, providers: []),
        ]
        prefs.sourcePriority = ["ranked-removed"]
        prefs.avoidedSources = ["avoided-removed"]
        prefs.pruneSources(removedProviders: ["x"], installedProviders: ["y"])
        XCTAssertEqual(prefs.knownSources.map(\.key), ["ranked-removed", "avoided-removed", "also-installed", "other", "legacy"])
        XCTAssertEqual(prefs.sourcePriority, ["ranked-removed"])
        XCTAssertEqual(prefs.avoidedSources, ["avoided-removed"])
        let detail = SourcePriorityEditor.detail(for: prefs.knownSources[0], ranked: true, installed: ["y"], names: [:])
        XCTAssertTrue(detail.hasPrefix("Not offered by any installed extension"), detail)
        let named = SourcePriorityEditor.detail(for: prefs.knownSources[2], ranked: false, installed: ["y"], names: ["y": "Ext Y"])
        XCTAssertTrue(named.hasPrefix("From Ext Y · last used "), named)
    }

    func testTheOldListMigratesOnceAndKeepsTheRankings() {
        let suite = AppEnvironment.scratchDefaults("cs-sources-\(UUID().uuidString)")!
        suite.set(["Alpha", "Beta", "gamma"], forKey: "knownSources")
        suite.set(["beta"], forKey: "sourcePriority")
        suite.set(["gamma"], forKey: "avoidedSources")
        let before = Date()
        let prefs = UserPreferences(defaults: suite)
        XCTAssertEqual(prefs.knownSources.map(\.key), ["alpha", "beta", "gamma"])
        XCTAssertEqual(prefs.knownSources.map(\.displayName), ["Alpha", "Beta", "gamma"])
        XCTAssertTrue(prefs.knownSources.allSatisfy { $0.providerIDs.isEmpty && $0.lastSeen >= before })
        XCTAssertEqual(prefs.sourcePriority, ["beta"])
        XCTAssertEqual(prefs.avoidedSources, ["gamma"])
        XCTAssertEqual(prefs.sourcePreferences.priority, ["beta"])

        let migratedAt = prefs.knownSources[0].lastSeen
        let reopened = UserPreferences(defaults: suite)
        XCTAssertEqual(reopened.knownSources.map(\.key), ["alpha", "beta", "gamma"])
        XCTAssertEqual(reopened.knownSources[0].lastSeen.timeIntervalSince1970, migratedAt.timeIntervalSince1970, accuracy: 0.001,
                       "the migration date is kept, not renewed at every launch")
    }

    func testBackupsMergeSourceRecordsAndOldBackupsMapToNames() throws {
        let (exporter, _) = preferences()
        exporter.noteSources([link(source: "Alpha")], providerID: "provider-1", now: day)
        let values = exporter.backupValues()
        XCTAssertNotNil(values["knownSourceRecords"])
        XCTAssertEqual(values["knownSources"], BackupValue.strings(["Alpha"]), "older builds still read the names")

        let (target, _) = preferences()
        target.noteSources([link(source: "alpha")], providerID: "provider-2", now: day.addingTimeInterval(-100))
        try target.applyBackupValues(values)
        XCTAssertEqual(target.knownSources.count, 1)
        let merged = try XCTUnwrap(target.knownSources.first)
        XCTAssertEqual(merged.displayName, "Alpha", "the newer use names it")
        XCTAssertEqual(merged.lastSeen.timeIntervalSince1970, day.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(Set(merged.providerIDs), ["provider-1", "provider-2"])

        let (old, _) = preferences()
        try old.applyBackupValues(["knownSources": .strings(["Beta"])])
        XCTAssertEqual(old.knownSources.map(\.key), ["beta"])
        XCTAssertEqual(old.knownSources.first?.providerIDs, [])
    }
}
