import XCTest
@testable import CloudStream

/// What a link's name says: its sound, its quality and its source.
final class LinkFactsTests: XCTestCase {
    private func facts(_ name: String, quality: Int = 0, source: String? = nil, title: String = "") -> LinkFacts {
        LinkFacts(StreamLinkDto(url: "https://a.example/v.mp4", name: name, source: source ?? name, quality: quality, type: "VIDEO"), title: title)
    }

    private func check(_ name: String, _ audio: AudioVersion, burned: String? = nil, title: String = "", line: UInt = #line) {
        let read = facts(name, title: title)
        XCTAssertEqual(read.audio, audio, name, line: line)
        XCTAssertEqual(read.burnedSubtitles, burned, name, line: line)
    }

    func testOneLinkForEachLanguage() {
        check("Server MP4 (French Audio)", .language("fr"))
        check("Server MP4 French Audio", .language("fr"))
        check("Server [NP] DASH (Original Audio)", .original)
        check("Server MP4 (H264) (Russian Audio)", .language("ru"))
        check("Server MP4 (ptbr Audio)", .language("pt-BR"))
        check("Server MP4 esla Audio", .language("es-419"))
        check("Server Original", .original)
        check("Server [Original]", .original)
        check("Audio: Hindi | Server", .language("hi"))
        check("Server - Portuguese (Brazil)", .language("pt-BR"))
        check("Server Spanish Latin America 720p", .language("es-419"))
        check("Server FR Audio", .language("fr"))
        check("Server Icelandic Audio", .language("is"))
        check("Server Brazilian Portuguese Audio", .language("pt-BR"))
        check("Server French VFQ", .language("fr-CA"))
        check("Server Latino Español", .language("es-419"))
        check("Server Français", .language("fr"))
    }

    func testWordsInThePicture() {
        check("Server MP4 (Russian sub Audio)", .original, burned: "ru")
        check("Server DASH Arabic sub Audio", .original, burned: "ar")
        check("Server VOSTFR", .original, burned: "fr")
        check("Server English Hardsub", .original, burned: "en")
    }

    func testSubtitlesThatAreNoSound() {
        check("Server English Subtitles", .unknown)
        check("Movie 1080p ESubs", .unknown)
        check("Movie Hindi 1080p English Subs", .language("hi"))
        check("Server Eng Sub", .original)
        check("Server Multi Subs", .unknown)
        check("Server Sub Español", .original)
        check("Movie 1080p Subs: English, French", .unknown)
        check("Movie Subs English Hindi Audio", .language("hi"))
        check("Server (Sub) English", .language("en"))
    }

    func testSubbedAndDubbed() {
        check("Server (Sub)", .original)
        check("Server (Dub)", .dubbed)
        check("Server English Dub", .language("en"))
        check("Movie [Hindi Dubbed] 720p", .language("hi"))
        XCTAssertEqual(facts("Server (Sub)").family, facts("Server (Dub)").family)
    }

    func testOneFileWithSeveralLanguages() {
        check("Movie Dual Audio [Hindi + English] 1080p x265", .several(["hi", "en"]))
        check("Movie [Hin-Eng] 1080p", .several(["hi", "en"]))
        check("Movie.HIN.ENG.1080p", .several(["hi", "en"]))
        check("Show S01E01 MULTI 1080p", .several([]))
        check("Server Tamil Telugu", .several(["ta", "te"]))
        check("Server [HI/EN]", .several(["hi", "en"]))
    }

    func testNamesThatSayNothing() {
        for name in ["Server", "Server 2160p", "", "Server #2", "HD-1", "Mirror it", "No Limit", "Server [IT]", "In Hi Res", "Server mal",
                     "An Original Series 1080p", "Movie.2024.1080p.WEB-DL.x264", "🎬", "(((", ")] [("] {
            check(name, .unknown)
        }
    }

    func testTheTitlesOwnWordsSayNothing() {
        check("The French Letter 1080p WEB-DL", .unknown, title: "The French Letter")
        check("English Lessons 720p [Hindi]", .language("hi"), title: "English Lessons")
        check("The French Letter (French Audio)", .language("fr"), title: "The French Letter")
        check("Multi 1080p", .unknown, title: "Multi")
        check("Original", .unknown, title: "Original")
        check("Italian Afternoon Italian 1080p", .unknown, title: "Italian Afternoon")
    }

    func testTheQualityComesFromTheNameOnlyWhenTheLinkDoesNotGiveIt() {
        XCTAssertEqual(facts("Server 720p", quality: 1080).quality, 1080)
        XCTAssertEqual(facts("Server 720p").quality, 720)
        XCTAssertEqual(facts("Server 720p", quality: StreamFit.unknownQuality).quality, 720)
        XCTAssertEqual(facts("Server 4K").quality, 2160)
        XCTAssertEqual(facts("Server", quality: StreamFit.unknownQuality).quality, 0)
        XCTAssertEqual(facts("Server 9999p 12p").quality, 0)
    }

    func testTheSourceBehindItsSpellings() {
        for name in ["Server MP4 (French Audio)", "Server DASH Original Audio", "Server MP4 (H264) (Russian sub Audio)", "Server HLS 1080p"] {
            XCTAssertEqual(facts(name).familyKey, "server", name)
        }
        XCTAssertEqual(facts("Server [NP] MP4 (French Audio)").familyKey, "server [np]")
        XCTAssertEqual(facts("MP4").familyKey, "mp4", "never empty")
        XCTAssertEqual(facts("French Audio").familyKey, "french audio")
    }

    func testTheLabelLeavesOutOnlyTheSound() {
        XCTAssertEqual(facts("Server [NP] MP4 (French Audio)").label, "Server [NP] MP4")
        XCTAssertEqual(facts("Server MP4 (HEVC) (Original Audio)").label, "Server MP4 (HEVC)")
        XCTAssertEqual(facts("Audio: Hindi | Server").label, "Server")
        XCTAssertEqual(facts("Movie [Hin-Eng] 1080p").label, "Movie 1080p")
        XCTAssertEqual(facts("Plain - Name [x]").label, "Plain - Name [x]")
        XCTAssertEqual(facts("Server (English Dub 1080p)").label, "Server (1080p)")
        XCTAssertEqual(facts("Movie [Hindi 5.1 + English 5.1]").label, "Movie [5.1 5.1]")
        XCTAssertEqual(facts("French Audio").label, "French Audio", "a name of nothing else stays")
    }

    func testTheSourceSpeaksWhereTheNameDoesNot() {
        let read = facts("Movie 1080p", source: "Server (Hindi Audio)")
        XCTAssertEqual(read.audio, .language("hi"))
        XCTAssertEqual(read.label, "Movie 1080p")
        XCTAssertEqual(read.family, "Server")
    }

    /// Links are read again for every order that is made.
    func testReadingIsFast() {
        let clock = ContinuousClock()
        let took = clock.measure { for index in 0..<2_000 { _ = facts("Server \(index) [NP] MP4 (H264) (Russian sub Audio)", title: "A Title Of Six Words Here") } }
        XCTAssertLessThan(took, .seconds(2))
    }

    /// A name comes from an extension, which can send anything.
    func testANameWithoutEndIsNoWork() {
        let took = ContinuousClock().measure { _ = facts("[" + String(repeating: "en ", count: 30_000) + "]") }
        XCTAssertLessThan(took, .seconds(3))
    }
}
