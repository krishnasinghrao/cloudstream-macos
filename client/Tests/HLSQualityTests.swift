import XCTest
@testable import CloudStream

/// Streams with several qualities: reading what they offer, which quality
/// starts, and when it changes.
final class HLSQualityTests: XCTestCase {
    private let base = URL(string: "https://cdn.example/show/master.m3u8?t=1")!

    private let master = """
        #EXTM3U
        #EXT-X-VERSION:4
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="hi",NAME="English, original",LANGUAGE="en",URI="audio/en.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="lo",NAME="English",LANGUAGE="en",URI="audio/en-lo.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Deutsch",LANGUAGE="de",URI="/subs/de.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=8000000,AVERAGE-BANDWIDTH=6000000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2",AUDIO="hi",SUBTITLES="subs"
        1080/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=640x360,AUDIO="lo",SUBTITLES="subs"
        https://other.example/360.m3u8
        #EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=100000,URI="frames.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080,AUDIO="hi"
        backup/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=3500000,RESOLUTION=1280x720,AUDIO="hi"

        720/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=128000,CODECS="mp4a.40.2"
        sound.m3u8
        """

    private func ladder(_ text: String? = nil) throws -> HLSLadder { try XCTUnwrap(HLSLadder(playlist: text ?? master, from: base)) }

    // MARK: Reading

    func testTheQualitiesOfAMasterPlaylist() throws {
        let ladder = try ladder()
        XCTAssertEqual(ladder.qualities.map(\.bandwidth), [1_500_000, 3_500_000, 8_000_000], "lowest first, without sound alone or a second address")
        XCTAssertEqual(ladder.qualities.map(\.label), ["360p", "720p", "1080p"])
        XCTAssertEqual(ladder.top.address.absoluteString, "https://cdn.example/show/1080/index.m3u8")
    }

    func testThePlayerGetsOneQualityWithItsOwnTracks() throws {
        let ladder = try ladder()
        let text = ladder.playlist(of: ladder.top)
        XCTAssertEqual(text.components(separatedBy: "#EXT-X-STREAM-INF").count, 2)
        XCTAssertTrue(text.contains(#"NAME="English, original",LANGUAGE="en",URI="https://cdn.example/show/audio/en.m3u8""#), text)
        XCTAssertTrue(text.contains(#"URI="https://cdn.example/subs/de.m3u8""#))
        XCTAssertFalse(text.contains("en-lo"), "another quality's sound")
        XCTAssertTrue(text.hasSuffix("https://cdn.example/show/1080/index.m3u8\n"))
        let address = ladder.address(of: ladder.top)
        let held = try XCTUnwrap(Data(base64Encoded: String(address.dropFirst(HLSLadder.addressPrefix.count))))
        XCTAssertEqual(String(decoding: held, as: UTF8.self), text)
    }

    func testWhatThePlayerReadsByItself() {
        let two = "#EXT-X-STREAM-INF:BANDWIDTH=1\n1.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2\n2.m3u8\n"
        XCTAssertNotNil(HLSLadder(playlist: "#EXTM3U\n" + two, from: base))
        for text in ["", "<html>", two, "#EXTM3U\n#EXTINF:4,\n1.ts\n", "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\none.m3u8\n",
                     "#EXTM3U\n#EXT-X-DEFINE:NAME=\"a\",VALUE=\"b\"\n" + two,
                     "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nfile:///etc/hosts\n#EXT-X-STREAM-INF:BANDWIDTH=2\n2.m3u8\n",
                     "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",URI=\"file:///etc/hosts\"\n" + two] {
            XCTAssertNil(HLSLadder(playlist: text, from: base), text)
        }
    }

    /// The library's tests read the same file and hand on its address whole
    /// (`M3u8HelperTest`): this is what the app makes of it.
    func testAStreamAsTheLibraryHandsItOver() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("library/src/test/resources/several-qualities.m3u8")
        let ladder = try ladder(String(contentsOf: file, encoding: .utf8))
        XCTAssertEqual(ladder.qualities.map(\.label), ["360p", "720p", "1080p"])
        XCTAssertTrue(ladder.playlist(of: ladder.top).contains("sound/en.m3u8"), "with its languages")

        // A download gets one quality with its sound.
        let link = StreamLinkDto(url: base.absoluteString, name: "n", source: "s", quality: 1080, type: "M3U8", headers: ["Referer": "https://r.example/"])
        let hd = DownloadPolicy.oneQuality(of: link, in: ladder, preferred: 720)
        XCTAssertEqual(hd.url, "https://cdn.example/show/720/index.m3u8")
        XCTAssertEqual(hd.audioTracks, [AudioTrackDto(url: "https://cdn.example/show/sound/ja.m3u8", label: "Original", language: "ja")], "the stream's own choice")
        XCTAssertEqual(hd.headers, link.headers)
        XCTAssertEqual(DownloadPolicy.oneQuality(of: link, in: ladder, preferred: 0).url, "https://cdn.example/show/1080/index.m3u8")
        let own = [AudioTrackDto(url: "https://cdn.example/own.m4a", label: nil, language: "en")]
        let split = StreamLinkDto(url: link.url, name: "n", source: "s", quality: 1080, type: "M3U8", audioTracks: own)
        XCTAssertEqual(DownloadPolicy.oneQuality(of: split, in: ladder, preferred: 720).audioTracks, own, "sound the extension gave wins")
        let arguments = try DownloadService.ffmpegArguments(link: hd, outputPath: "/tmp/x.part", format: "mp4", hlsInputs: [true, true])
        XCTAssertEqual(arguments.filter { $0 == "-i" }.count, 2)
        XCTAssertTrue(arguments.contains("1:a:0"))
    }

    // MARK: Choosing

    func testTheBestQualityThatNeedsSeventyPercentOfTheLine() throws {
        let ladder = try ladder()
        XCTAssertEqual(ladder.best(for: 100e6, upTo: 0).label, "1080p")
        XCTAssertEqual(ladder.best(for: 11.5e6, upTo: 0).label, "1080p")
        XCTAssertEqual(ladder.best(for: 11e6, upTo: 0).label, "720p", "8 is more than 70 % of 11")
        XCTAssertEqual(ladder.best(for: 0.3e6, upTo: 0).label, "360p", "the lowest one is all there is")
    }

    func testTheLimitInSettingsHoldsInsideAStream() throws {
        let ladder = try ladder()
        XCTAssertEqual(ladder.best(upTo: 720).label, "720p")
        XCTAssertEqual(ladder.best(for: 3e6, upTo: 720).label, "360p", "the line still decides below it")
        XCTAssertEqual(ladder.best(upTo: 240).label, "360p", "the lowest one when all are above")
        let wide = try self.ladder("""
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=854x480
            a.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x536
            b.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x800
            c.m3u8
            """)
        XCTAssertEqual(wide.qualities.map(\.size), [480, 720, 1080], "a wide film counts by its width")
        XCTAssertEqual(wide.best(upTo: 1080).label, "800p")
        XCTAssertEqual(wide.best(upTo: 720).label, "536p")
    }

    // MARK: Measuring

    func testTheLimitSparesMeasuringMoreThanItAllows() async {
        var pages = pages(piece: .init(status: 403))
        pages["https://cdn.example/show/720/index.m3u8"] = .init(text: "#EXTM3U\n#EXTINF:4,\n1.ts\n")
        pages["https://cdn.example/show/720/1.ts"] = .init(size: 8_000_000, rate: 20_000_000)
        let host = ScriptedHost(pages)
        let look = await HLSScout(source: video, transport: host).look(known: nil, upTo: 720)
        XCTAssertEqual(look?.quality.label, "720p")
        XCTAssertFalse(host.requests.contains { $0.url.path.contains("1080") })
    }

    /// A new connection to a distant host sends little at first.
    func testADistantFastLineIsMeasuredUntilItShowsItsSpeed() async throws {
        let host = ScriptedHost(pages(piece: .init(size: 20_000_000, rate: 4_000_000, doublesEvery: 0.2)))
        let look = await HLSScout(source: video, transport: host).look(known: nil)
        XCTAssertEqual(try XCTUnwrap(look).quality.label, "1080p")
    }

    private let video = MediaLoader.Source(url: URL(string: "https://cdn.example/show/master.m3u8")!, headers: ["User-Agent": "test", "X-Own": "1"])

    private func pages(piece: ScriptedHost.Page) -> [String: ScriptedHost.Page] {
        ["https://cdn.example/show/master.m3u8": .init(text: master, headers: ["set-cookie": "pass=1; Path=/"]),
         "https://cdn.example/show/1080/index.m3u8": .init(text: "#EXTM3U\n#EXTINF:4,\n1.ts\n"),
         "https://cdn.example/show/1080/1.ts": piece]
    }

    func testAFastLineStartsAtTheBestQuality() async throws {
        let host = ScriptedHost(pages(piece: .init(size: 8_000_000, rate: 20_000_000)))
        let began = Date()
        let look = await HLSScout(source: video, transport: host).look(known: nil)
        let found = try XCTUnwrap(look)
        XCTAssertEqual(found.quality.label, "1080p")
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.7, "seen at once")
        XCTAssertEqual(found.ladder.cookies?.contains("pass=1"), true)
        XCTAssertTrue(host.requests.allSatisfy { $0.headers["User-Agent"] == "test" })
    }

    func testASlowLineStartsAtTheQualityItCarries() async throws {
        let host = ScriptedHost(pages(piece: .init(size: 8_000_000, rate: 750_000)))
        let look = await HLSScout(source: video, transport: host).look(known: nil)
        let found = try XCTUnwrap(look)
        XCTAssertEqual(found.quality.label, "720p", "6 Mbit/s: 3.5 fits, 8 doesn't")
        XCTAssertEqual(try XCTUnwrap(found.rate), 750_000, accuracy: 200_000)
    }

    func testAKnownHostIsNotMeasuredAgain() async {
        let host = ScriptedHost(pages(piece: .init(size: 1, rate: 1)))
        let look = await HLSScout(source: video, transport: host).look(known: 750_000)
        XCTAssertEqual(look?.quality.label, "720p")
        XCTAssertEqual(host.requests.count, 1)
    }

    func testAHostThatTurnsTheMeasuringAwayPlaysAsBefore() async {
        let look = await HLSScout(source: video, transport: ScriptedHost(pages(piece: .init(status: 403)))).look(known: nil)
        XCTAssertEqual(look?.quality.label, "1080p")
        XCTAssertNil(look?.rate)
        let none = await HLSScout(source: video, transport: ScriptedHost([:])).look(known: nil)
        XCTAssertNil(none)
        let pieces = ScriptedHost(["https://cdn.example/show/master.m3u8": .init(text: "#EXTM3U\n#EXTINF:4,\n1.ts\n")])
        let single = await HLSScout(source: video, transport: pieces).look(known: nil)
        XCTAssertNil(single)
    }

    func testABusyHostSaysHowLongToLeaveItAlone() async {
        func asked(_ status: Int, _ headers: [String: String]) async -> TimeInterval? {
            let scout = HLSScout(source: video, transport: ScriptedHost(["https://cdn.example/show/master.m3u8":
                .init(text: "busy", status: status, headers: headers)]))
            let look = await scout.look(known: nil)
            XCTAssertNil(look)
            return scout.askedToWait
        }
        let some = await asked(429, ["retry-after": "12"]), long = await asked(429, ["retry-after": "3600"])
        XCTAssertEqual(some, 12)
        XCTAssertEqual(long, 30, "never longer than half a minute")
        let silent = await asked(429, [:]), other = await asked(503, ["retry-after": "12"])
        XCTAssertNil(silent)
        XCTAssertNil(other)
    }

    func testAHostThatStaysSilentStartsLow() async {
        var limits = HLSScout.Limits()
        limits.sampleAnswer = 0.1
        let look = await HLSScout(source: video, transport: ScriptedHost(pages(piece: .init(size: 8_000_000, rate: 0))), limits: limits).look(known: nil)
        XCTAssertEqual(look?.quality.label, "360p")
    }

    func testTheFirstPieceMayBeAPartOfAFile() {
        let text = "#EXTM3U\n#EXT-X-MAP:URI=\"a.mp4\",BYTERANGE=\"800@0\"\n#EXTINF:4,\n#EXT-X-BYTERANGE:5000@800\na.mp4\n"
        let piece = HLSScout.firstPiece(in: text, from: base)
        XCTAssertEqual(piece?.url.absoluteString, "https://cdn.example/show/a.mp4")
        XCTAssertEqual(piece?.offset, 800)
    }
}

/// Answers from a list of pages, each as fast as it says.
private final class ScriptedHost: MediaTransport, @unchecked Sendable {
    struct Page {
        var text: String?
        var size = 0
        /// Bytes a second; 0 never sends any.
        var rate = 100_000_000
        /// Begins at 60 kB a second and grows to `rate`, twice as fast after each of these.
        var doublesEvery: TimeInterval?
        var status = 200
        var headers: [String: String] = [:]
    }

    private final class Connection: MediaTransfer, @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func pause() {}
        func resume() {}
        func cancel() { lock.withLock { cancelled = true } }
        var isCancelled: Bool { lock.withLock { cancelled } }
    }

    private let pages: [String: Page]
    private let lock = NSLock()
    private var asked: [MediaRequest] = []

    init(_ pages: [String: Page]) { self.pages = pages }

    var requests: [MediaRequest] { lock.withLock { asked } }

    func open(_ request: MediaRequest, events: MediaTransferEvents) -> MediaTransfer {
        lock.withLock { asked.append(request) }
        let connection = Connection()
        let page = pages[request.url.absoluteString] ?? Page(status: 404)
        Task.detached {
            guard events.response(connection, MediaResponse(status: page.status, url: request.url, headers: page.headers)) else { return }
            let body = page.text.map { Data($0.utf8) } ?? Data(count: page.size)
            guard page.rate > 0 else { return }
            var sent = 0
            let began = Date()
            func arrived(after time: TimeInterval) -> Double {
                guard let double = page.doublesEvery else { return time * Double(page.rate) }
                let first = 60_000.0, full = double * log2(Double(page.rate) / first)
                let grown = first * double / M_LN2 * (exp2(min(time, full) / double) - 1)
                return grown + max(0, time - full) * Double(page.rate)
            }
            while sent < body.count, !connection.isCancelled {
                let due = min(body.count, max(sent, Int(arrived(after: Date().timeIntervalSince(began)))))
                if due > sent { events.data(connection, body[sent..<due]) }
                sent = due
                try? await Task.sleep(for: .milliseconds(5))
            }
            if !connection.isCancelled { events.end(connection, nil) }
        }
        return connection
    }

    func close() {}
}
