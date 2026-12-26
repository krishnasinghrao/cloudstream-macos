import XCTest
@testable import CloudStream

/// The order of links that differ in sound, and the menus made of them.
final class LinkOrderTests: XCTestCase {
    private var english: SourcePreferences { SourcePreferences(audio: ["original", "en"]) }

    private func link(_ name: String, _ quality: Int = 1080, host: String = "one", source: String? = nil) -> StreamLinkDto {
        StreamLinkDto(url: "https://\(host).example/\(name.hashValue)-\(quality).mp4", name: name, source: source ?? name, quality: quality, type: "VIDEO")
    }

    /// One source with a link for each language and quality, as reported with
    /// a picture on 26 December 2026 (the source's name is invented).
    private var manyLanguages: [StreamLinkDto] {
        [(480, "Server MP4 Russian sub Audio"),
         (1080, "Server [N] MP4 (Original Audio)"), (1080, "Server [N] DASH (Original Audio)"), (1080, "Server [N] MP4 (French Audio)"),
         (1080, "Server [N] MP4 (Russian Audio)"), (1080, "Server [N] MP4 (Russian sub Audio)"), (1080, "Server [N] DASH (Arabic sub Audio)"),
         (1080, "Server [N] MP4 (Arabic sub Audio)"), (720, "Server [N] MP4 (Original Audio)"), (720, "Server [N] MP4 (Russian Audio)"),
         (720, "Server [N] MP4 (ptbr Audio)"), (720, "Server [N] MP4 (Russian sub Audio)"), (720, "Server [N] MP4 (Arabic sub Audio)"),
         (480, "Server MP4 Russian sub Audio"), (480, "Server MP4 (HEVC) (Original Audio)"), (480, "Server MP4 (H264) (Russian sub Audio)"),
         (480, "Server DASH Original Audio"), (480, "Server MP4 Russian Audio"), (480, "Server MP4 French Audio"),
         (480, "Server MP4 (H264) (French Audio)"), (480, "Server MP4 (H264) (Russian Audio)"), (480, "Server [N] MP4 (French Audio)"),
         (480, "Server [N] MP4 (Russian Audio)"), (480, "Server [N] MP4 (Original Audio)"), (480, "Server [N] MP4 (Russian sub Audio)"),
         (480, "Server MP4 (H264) (Arabic sub Audio)"), (480, "Server [N] MP4 (Arabic sub Audio)"), (480, "Server DASH Arabic sub Audio"),
         (360, "Server MP4 Spanish Audio"), (360, "Server MP4 esla Audio")]
            .enumerated().map { StreamLinkDto(url: "https://one.example/\($0).mp4", name: $1.1, source: $1.1, quality: $1.0, type: "VIDEO") }
    }

    // MARK: Order

    func testTheWantedSoundComesBeforeTheQuality() {
        for _ in 0..<20 {
            let first = LinkRanker.rank(manyLanguages.shuffled(), english)[0]
            XCTAssertEqual(first.quality, 1080)
            XCTAssertTrue(first.name.contains("(Original Audio)"), first.name)
        }
        let links = [link("A (French Audio)", 1080), link("A (Russian sub Audio)", 1080), link("A (English Audio)", 480), link("A (Original Audio)", 720)]
        XCTAssertEqual(LinkRanker.rank(links, english).map(\.quality), [720, 1080, 480, 1080], "original, with words in it, English, French")
        XCTAssertEqual(LinkRanker.rank(links, SourcePreferences(audio: ["fr"])).first?.name, "A (French Audio)")
        XCTAssertEqual(LinkRanker.rank(links, .none).first?.name, "A (French Audio)", "nothing wanted: the quality decides")
    }

    /// The rule that keeps every other source as it was.
    func testLinksThatSayNothingKeepTheirOrder() {
        var seed = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            let links = (0..<12).map { link("Server \($0)", [360, 480, 720, 1080, 2160].randomElement(using: &seed)!) }
            for cap in [0, 720] {
                let priority = ["server 3"]
                XCTAssertEqual(LinkRanker.rank(links, SourcePreferences(priority: priority, avoided: ["server 5"], maxQuality: cap, audio: ["original", "en"])),
                               LinkRanker.rank(links, SourcePreferences(priority: priority, avoided: ["server 5"], maxQuality: cap)))
            }
        }
    }

    func testALinkThatSaysNothingStandsWithTheOriginal() {
        let links = [link("Server A (French Audio)", 2160), link("Server B", 1080), link("Server C (Original Audio)", 720)]
        XCTAssertEqual(LinkRanker.rank(links, english).map(\.quality), [1080, 720, 2160])
        XCTAssertEqual(LinkRanker.rank(links, SourcePreferences(audio: ["fr"])).map(\.quality), [2160, 1080, 720])
        XCTAssertEqual(LinkRanker.rank(links, SourcePreferences(audio: ["fr", "original"])).map(\.quality), [2160, 1080, 720])
    }

    func testAnUnknownQualityComesLast() {
        XCTAssertEqual(LinkRanker.rank([link("a", StreamFit.unknownQuality), link("b", 360)], .none).map(\.quality), [360, 400])
    }

    func testARegionFitsItsLanguageAndItsOwnComesFirst() {
        let links = [link("A Spanish Audio", 1080), link("A Latino Audio", 720)]
        XCTAssertEqual(LinkRanker.rank(links, SourcePreferences(audio: ["es-419", "es"])).first?.quality, 720)
        XCTAssertEqual(LinkRanker.rank(links, SourcePreferences(audio: ["es"])).first?.quality, 1080)
        let regions = [link("A Castellano Audio", 1080), link("A Latino Audio", 720)]
        XCTAssertEqual(LinkRanker.rank(regions, SourcePreferences(audio: ["es-419"])).first?.quality, 720)
        XCTAssertFalse(LinkRanker.keepsAudio(from: regions[1], to: regions[0], SourcePreferences(audio: ["es-419"])))
    }

    func testAFileWithSeveralLanguagesIsNoWorseForAWantedOne() {
        let links = [link("A Server", 360), link("A Dual Audio [Hindi + English]", 1080), link("B Dual Audio [Hindi + Tamil]", 720)]
        XCTAssertEqual(LinkRanker.rank(links, english).map(\.quality), [1080, 720, 360])
        XCTAssertEqual(LinkRanker.rank(links, SourcePreferences(audio: ["en"])).first?.quality, 1080)
    }

    func testAPickedSoundIsOnlyItself() {
        let (dub, sub, plain) = (link("Server (Dub)"), link("Server (Sub)", host: "two"), link("Server", host: "three"))
        var wishes = english
        XCTAssertTrue(LinkRanker.keepsAudio(from: dub, to: sub, wishes), "the original is wanted more")
        wishes.keepsSound = true
        XCTAssertFalse(LinkRanker.keepsAudio(from: dub, to: sub, wishes))
        XCTAssertNil(SourceChoice.afterStarving(in: [dub, sub], current: 0, preferences: wishes))
        XCTAssertTrue(LinkRanker.keepsAudio(from: sub, to: plain, wishes), "a link that says nothing counts as original")
        XCTAssertFalse(LinkRanker.keepsAudio(from: sub, to: link("Server (French Audio)"), .none), "also when nothing is wanted")
    }

    func testTheRememberedSoundIsFoundUnderAnotherSpelling() {
        let remembered = RememberedSource(key: "server mp4 french audio", quality: 480)
        let first = LinkRanker.rank(manyLanguages, english, remembered: remembered)
        XCTAssertEqual(first[0].name, "Server MP4 French Audio")
        XCTAssertTrue(first.prefix(4).allSatisfy { $0.name.contains("French") }, "\(first.prefix(4).map(\.name))")
        let respelled = [link("Server MP4 (Original Audio)", 1080), link("Server DASH (French Audio)", 720), link("Server DASH (French Audio)", 480)]
        XCTAssertEqual(LinkRanker.rank(respelled, english, remembered: remembered).map(\.quality), [480, 720, 1080])
        XCTAssertFalse(LinkRanker.isRemembered(link("Server MP4 (Russian Audio)"), remembered))
        XCTAssertFalse(LinkRanker.isRemembered(link("Server DASH"), RememberedSource(key: "server mp4")), "a name without a language is taken as it is")
    }

    /// The source's own name says nothing, only its links' names do.
    func testTheRememberedSourceKeepsTheSoundBeforeTheQuality() {
        let links = [link("Server (Hindi Audio)", 1080, source: "Server"), link("Server (French Audio)", 720, source: "Server")]
        let wishes = SourcePreferences(audio: ["fr", "original", "en"])
        XCTAssertEqual(LinkRanker.rank(links, wishes, remembered: RememberedSource(key: "server", quality: 1080)).map(\.quality), [720, 1080])
        XCTAssertEqual(LinkRanker.rank(links, .none, remembered: RememberedSource(key: "server", quality: 720)).map(\.quality), [720, 1080], "nothing wanted: the picked quality")
    }

    func testASourceIsOrderedAndAvoidedAsOne() {
        let links = [link("Other", 1080), link("Server MP4 (Original Audio)", 720)]
        XCTAssertEqual(LinkRanker.rank(links, SourcePreferences(priority: ["server"], audio: ["original"])).first?.quality, 720)
        XCTAssertEqual(LinkRanker.rank(links, SourcePreferences(priority: ["server mp4 (original audio)"], audio: ["original"])).first?.quality, 720, "as older versions kept it")
        XCTAssertEqual(LinkRanker.sourceTier(links[1], SourcePreferences(avoided: ["server"])).0, 2)
    }

    // MARK: The first link, and the one after it

    func testHowTheFirstLinkDoes() {
        func standing(_ name: String, _ quality: Int, cap: Int = 0, remembered: String? = nil) -> StartGate.Standing {
            SourceChoice.standing(link(name, quality), remembered: remembered.map { RememberedSource(key: $0) },
                                  preferences: SourcePreferences(maxQuality: cap, audio: ["original", "en"]), goodQuality: 1080)
        }
        XCTAssertEqual(standing("Server", 1080), .good)
        XCTAssertEqual(standing("Server", 480), .lowQuality)
        XCTAssertEqual(standing("Server", 480, cap: 480), .good, "as good as the user allows")
        XCTAssertEqual(standing("Server", 0), .good, "nothing is known against it")
        XCTAssertEqual(standing("Server MP4 Russian sub Audio", 1080), .wrongAudio)
        XCTAssertEqual(standing("Server (French Audio)", 2160), .wrongAudio)
        XCTAssertEqual(standing("Server (French Audio)", 480, remembered: "server (french audio)"), .good, "the user's own pick")
    }

    func testAFailureKeepsTheSoundBeforeTheQuality() {
        let links = LinkRanker.rank([link("A (Original Audio)", 1080), link("A (Original Audio)", 480, host: "two"), link("A (French Audio)", 1080, host: "two")], english)
        XCTAssertEqual(SourceChoice.nextLink(after: 0, in: links, failed: [], busyHost: nil, preferences: english).map { links[$0].quality }, 480)
        var setAside = SetAsideHosts()
        setAside.add(links[1])
        XCTAssertEqual(SourceChoice.nextLink(after: 0, in: links, failed: [], busyHost: nil, setAside: setAside, preferences: english), 1, "also on a host set aside earlier")
    }

    func testAHostThatFailedTwiceComesLast() {
        let links = [link("A (Original Audio)", 1080), link("A (Original Audio)", 720), link("A (Original Audio)", 480), link("A (French Audio)", 1080, host: "two")]
        var setAside = SetAsideHosts()
        setAside.add(links[0])
        func next(after current: Int, busy: String? = nil) -> Int? {
            SourceChoice.nextLink(after: current, in: links, failed: Set(links[...current].map(\.url)), busyHost: busy, setAside: setAside, preferences: english)
        }
        XCTAssertEqual(next(after: 0), 1, "one failure can be the file's")
        XCTAssertEqual(next(after: 1), 3)
        XCTAssertEqual(next(after: 0, busy: "one.example"), 3, "a busy one is left alone")
    }

    func testASlowSourceNeverChangesTheLanguage() {
        let links = [link("A (Original Audio)", 1080), link("A (French Audio)", 720, host: "two"), link("A (Original Audio)", 480, host: "two")]
        XCTAssertEqual(SourceChoice.afterStarving(in: links, current: 0, preferences: english), 2)
        XCTAssertNil(SourceChoice.afterStarving(in: Array(links.prefix(2)), current: 0, preferences: english))
        let lower = StreamFit.lowerQualityIndex(in: links, current: 0, excluding: [], bitrate: nil, networkRate: nil) {
            LinkRanker.keepsAudio(from: links[0], to: $0, english)
        }
        XCTAssertEqual(lower, 2)
    }

    func testTheCompanionOfASilentSourceSoundsTheSame() {
        let links = [link("A (Original Audio)", 1080), link("B (French Audio)", 1080, host: "two"), link("C (Original Audio)", 480, host: "three")]
        XCTAssertEqual(SourceChoice.companion(of: 0, in: links, failed: [], setAside: .init(), preferences: english) { _ in true }, 2)
        XCTAssertEqual(SourceChoice.companion(of: 0, in: Array(links.prefix(2)), failed: [], setAside: .init(), preferences: english) { _ in true }, 1, "better than silence")
    }

    // MARK: Menus

    private func menu(_ links: [StreamLinkDto], _ selected: Int, _ playing: LinkMenu.Playing = .init()) -> LinkMenu {
        LinkMenu(links: links, selected: selected, playing: playing, preferences: english)
    }

    func testThirtyLinksMakeTwoShortMenus() throws {
        let links = LinkRanker.rank(manyLanguages, english)
        let menu = menu(links, 0)
        XCTAssertEqual(menu.sounds.count, 8)
        XCTAssertEqual(menu.sounds.first?.title, "Original")
        XCTAssertEqual(menu.sound, menu.sounds.first?.id)
        XCTAssertTrue(menu.sounds.map(\.title).contains("Original, Russian text in the picture"), "\(menu.sounds.map(\.title))")
        XCTAssertTrue(menu.sounds.map(\.title).contains("Portuguese (Brazil) (720p)"), "\(menu.sounds.map(\.title))")
        XCTAssertEqual(menu.qualities.map(\.title), ["Automatic (1080p)", "1080p", "720p", "480p"])
        XCTAssertEqual(menu.quality, .automatic)
        XCTAssertEqual(menu.sources.map(\.title), ["1080p — Server [N] MP4", "1080p — Server [N] DASH", "720p — Server [N] MP4",
                                                   "480p — Server MP4 (HEVC)", "480p — Server DASH", "480p — Server [N] MP4"])
        XCTAssertEqual(menu.source, 0)
        // Every sound in the menu leads to a link with that sound.
        for row in menu.sounds {
            guard case .version(let version) = row.id else { return XCTFail("no tracks here") }
            let index = try XCTUnwrap(LinkMenu.link(for: version, in: links, selected: 0, failed: [], title: ""))
            XCTAssertEqual(LinkFacts(links[index]).version, version)
        }
    }

    func testNamesWithoutALanguageLeaveTheAudioMenuToTheFile() {
        let links = [link("Server A"), link("Server B", 720)]
        XCTAssertEqual(menu(links, 0).sounds, [])
        XCTAssertNil(menu(links, 0).sound)
        let tracks = [MpvTrack(id: 1, type: "audio", title: nil, lang: "eng", codec: nil), MpvTrack(id: 2, type: "audio", title: nil, lang: "hin", codec: nil)]
        let menu = menu(links, 0, .init(tracks: tracks, activeTrack: 2))
        XCTAssertEqual(menu.sounds.map(\.id), [.track(1), .track(2)])
        XCTAssertEqual(menu.sound, .track(2))
        XCTAssertEqual(menu.sources.map(\.title), ["1080p — Server A", "720p — Server B"])
    }

    func testAFilesTracksAndOtherLinksShareOneMenu() {
        let links = [link("A Dual Audio Hindi English"), link("A (English Audio)"), link("A (French Audio)")]
        let tracks = [MpvTrack(id: 1, type: "audio", title: nil, lang: "hin", codec: nil), MpvTrack(id: 2, type: "audio", title: nil, lang: "eng", codec: nil)]
        let menu = menu(links, 0, .init(tracks: tracks, activeTrack: 1))
        XCTAssertEqual(menu.sounds.map(\.id), [.track(1), .track(2), .version(.init(audio: .language("fr")))], "English is in the file already")
        XCTAssertEqual(menu.sources.count, 2, "and the other link with it is among the sources: \(menu.sources.map(\.title))")
    }

    func testQualitiesInsideTheStreamAndOfOtherLinksAreOneList() {
        let links = [link("A", 1080), link("B", 480), link("C", 2160)]
        let playing = LinkMenu.Playing(streamQualities: [(5_000, "1080p"), (2_000, "720p")], streamQuality: 5_000)
        XCTAssertEqual(menu(links, 0, playing).qualities.map(\.id), [.automatic, .stream(5_000), .stream(2_000), .link(2160), .link(480)])
        var picked = playing
        picked.pickedStreamQuality = 2_000
        XCTAssertEqual(menu(links, 0, picked).quality, .stream(2_000))
        XCTAssertEqual(menu(links, 1, .init(isPicked: true)).quality, .link(480))
        XCTAssertEqual(menu([links[0]], 0).qualities, [], "nothing to choose")
        picked.pickedStreamQuality = nil
        picked.isPicked = true
        XCTAssertNil(menu(links, 0, picked).quality, "no row stands for a picked source with several qualities, so Automatic can be chosen")
    }

    func testAPickCanAlwaysBeGivenBack() {
        let links = [link("Server A"), link("Server B")]
        XCTAssertEqual(menu(links, 0).qualities, [])
        XCTAssertEqual(menu(links, 1, .init(isPicked: true)).qualities.map(\.id), [.automatic, .link(1080)])
    }

    func testTwoSourcesWithTheSameLinkNameStayApart() {
        let links = [link("Movie", source: "Server A"), link("Movie", host: "two", source: "Server B"), link("Movie", host: "three", source: "Server B")]
        XCTAssertEqual(menu(links, 0).sources.map(\.title), ["1080p — Movie · Server A", "1080p — Movie · Server B"])
    }

    func testAPickPlaysTheNearestQualityOfTheSameSource() {
        let links = [link("A MP4 (Original Audio)", 720), link("B (French Audio)", 720), link("A DASH (French Audio)", 720), link("A (Russian Audio)", 1080),
                     link("A (Russian Audio)", 360), link("A (Spanish Audio)", 1080)]
        func pick(_ code: String, failed: Set<String> = []) -> Int? {
            LinkMenu.link(for: .init(audio: .language(code)), in: links, selected: 0, failed: failed, title: "")
        }
        XCTAssertEqual(pick("fr"), 2, "the same source")
        XCTAssertEqual(pick("ru"), 4, "lower before higher")
        XCTAssertEqual(pick("es"), 5)
        XCTAssertEqual(pick("fr", failed: [links[2].url]), 1)
        XCTAssertEqual(pick("es", failed: [links[5].url]), 5, "asked for, so tried again")
        XCTAssertNil(pick("de"))
        XCTAssertNil(LinkMenu.link(ofQuality: 1080, in: links, selected: 0, failed: [], title: ""), "only in another language")
    }
}
