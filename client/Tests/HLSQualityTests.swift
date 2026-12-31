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

    // MARK: Choosing

    func testTheBestQualityThatNeedsSeventyPercentOfTheLine() throws {
        let ladder = try ladder()
        XCTAssertEqual(ladder.best(for: 100e6).label, "1080p")
        XCTAssertEqual(ladder.best(for: 11.5e6).label, "1080p")
        XCTAssertEqual(ladder.best(for: 11e6).label, "720p", "8 is more than 70 % of 11")
        XCTAssertEqual(ladder.best(for: 0.3e6).label, "360p", "the lowest one is all there is")
    }

    // MARK: Measuring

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
            while sent < body.count, !connection.isCancelled {
                let due = min(body.count, max(sent, Int(Date().timeIntervalSince(began) * Double(page.rate))))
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
