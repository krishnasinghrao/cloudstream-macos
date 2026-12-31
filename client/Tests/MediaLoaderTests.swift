import XCTest
@testable import CloudStream

/// A file on a make-believe host. Its bytes follow from their place, so any
/// mix-up shows. Each connection gets `rate` bytes a second, all together at
/// most `line`.
private final class FakeHost: MediaTransport, @unchecked Sendable {
    struct Rules {
        var size: Int64 = 40 << 20
        var rate = 400 << 20
        var line = 4000 << 20
        /// Refuses a request while this many run.
        var mostOpen = Int.max
        var refusal = 429
        var status: Int?
        var type = "application/octet-stream"
        var answersRanges = true
        /// Sends all that follows, whatever end was asked for.
        var ignoresTheEnd = false
        /// Hangs up after this many bytes of each connection.
        var cut: Int64?
        var redirectsTo: URL?
        var begins = Data()
    }

    final class Connection: MediaTransfer, @unchecked Sendable {
        let request: MediaRequest
        fileprivate let host: FakeHost
        fileprivate let events: MediaTransferEvents
        fileprivate var next: Int64
        fileprivate var open = true, answered = false, held = false
        fileprivate var sent: Int64 = 0

        fileprivate init(_ request: MediaRequest, _ host: FakeHost, _ events: MediaTransferEvents) {
            self.request = request; self.host = host; self.events = events; next = request.from
        }

        func pause() { host.locked { held = true } }
        func resume() { host.locked { held = false } }
        func cancel() { host.locked { open = false } }
    }

    private let lock = NSLock()
    private var rules: Rules
    private var connections: [Connection] = []
    private var mostOpen = 0
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "fake-host")
    private static let tick = 0.005
    private var lastTick = Date()

    init(_ rules: Rules) {
        self.rules = rules
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: Self.tick)
        timer.setEventHandler { [weak self] in self?.pump() }
        timer.resume()
        self.timer = timer
    }

    deinit { timer?.cancel() }

    fileprivate func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    func change(_ body: (inout Rules) -> Void) { locked { body(&rules) } }
    var requests: [MediaRequest] { locked { connections.map(\.request) } }
    var openedAtOnce: Int { locked { mostOpen } }
    /// What each preview's connection sent.
    var sentToPreviews: [Int64] { locked { connections.filter { $0.request.lane == 100 }.map(\.sent) } }
    var openNow: Int { locked { connections.count { $0.open } } }

    func open(_ request: MediaRequest, events: MediaTransferEvents) -> MediaTransfer {
        let connection = Connection(request, self, events)
        locked { connections.append(connection) }
        return connection
    }

    func close() { locked { connections.forEach { $0.open = false } } }

    /// The network went away for a moment.
    func hangUp() {
        let broken = locked { () -> [Connection] in
            defer { connections.forEach { $0.open = false } }
            return connections.filter(\.open)
        }
        for connection in broken { connection.events.end(connection, .connection) }
    }

    private func pump() {
        let (rules, all) = locked { (self.rules, connections.filter(\.open)) }
        let busy = all.filter { connection in locked { connection.answered && !connection.held } }.count
        // By the clock: a busy Mac skips ticks.
        let now = Date(), passed = min(0.25, now.timeIntervalSince(lastTick))
        lastTick = now
        let share = Int64(Double(min(rules.rate, rules.line / max(1, busy))) * passed)
        for connection in all {
            if !locked({ connection.answered }) {
                answer(connection, rules)
                continue
            }
            guard locked({ connection.open && !connection.held }) else { continue }
            let last = rules.ignoresTheEnd ? rules.size : min(rules.size, (connection.request.through ?? .max - 1) + 1)
            let count = min(share, last - connection.next)
            if count > 0 {
                let data = Self.bytes(from: connection.next, count: Int(count), begins: rules.begins)
                locked { connection.next += count; connection.sent += count }
                connection.events.data(connection, data)
            }
            if connection.next >= last {
                if locked({ defer { connection.open = false }; return connection.open }) { connection.events.end(connection, nil) }
            } else if let cut = rules.cut, connection.sent >= cut {
                if locked({ defer { connection.open = false }; return connection.open }) { connection.events.end(connection, .connection) }
            }
        }
    }

    private func answer(_ connection: Connection, _ rules: Rules) {
        let open = locked { connections.count { $0.open && $0.answered } }
        var headers = ["content-type": rules.type]
        var status = rules.answersRanges ? 206 : 200
        if let wrong = rules.status { status = wrong } else if open >= rules.mostOpen { status = rules.refusal }
        if status == 206 { headers["content-range"] = "bytes \(connection.next)-\(rules.size - 1)/\(rules.size)" }
        locked { connection.answered = true; mostOpen = max(mostOpen, status == 206 ? open + 1 : open) }
        let goesOn = connection.events.response(connection, MediaResponse(status: status, url: rules.redirectsTo ?? connection.request.url, headers: headers))
        if !goesOn || status != 206 { locked { connection.open = false } }
    }

    /// Repeats only after a prime number of bytes, so no two places the loader could mix up look alike.
    private static let pattern: Data = {
        var value: UInt64 = 1
        return Data((0..<1_000_003).map { _ in
            value = value &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: value >> 56) | 0x80
        })
    }()

    static func bytes(from start: Int64, count: Int, begins: Data = Data()) -> Data {
        var data = Data(capacity: count)
        var place = Int(start % Int64(pattern.count))
        while data.count < count {
            let end = min(pattern.count, place + count - data.count)
            data.append(pattern[place..<end])
            place = 0
        }
        if start < begins.count { for index in 0..<min(count, begins.count - Int(start)) { data[index] = begins[Int(start) + index] } }
        return data
    }
}

/// Written once, on the loader's side.
private final class Reported: @unchecked Sendable { var reason: String? }

/// Closing a video while its playlist or file is still being asked for.
final class MediaTransportTests: XCTestCase {
    func testClosingWhileRequestsOpenIsHarmless() {
        // Before, a request that came between closing and its session's end
        // raised "Task created in a session that has been invalidated".
        let events = MediaTransferEvents(response: { _, _ in false }, data: { _, _ in }, end: { _, _ in })
        for _ in 0..<150 {
            let transport = URLSessionMediaTransport(redirect: { _ in nil })
            DispatchQueue.concurrentPerform(iterations: 8) { index in
                if index == 4 { return transport.close() }
                for lane in 0..<4 {
                    let url = URL(string: "http://127.0.0.1:9/video.mp4")!
                    transport.open(MediaRequest(url: url, headers: [:], from: 0, through: nil, lane: lane), events: events).cancel()
                }
            }
            transport.close()
        }
    }
}

@MainActor
final class MediaLoaderTests: XCTestCase {
    private let address = URL(string: "https://media.example/film.mkv")!

    /// A tenth of the real times, and pieces to match.
    private var quick: MediaLoader.Limits {
        var limits = MediaLoader.Limits()
        (limits.window, limits.behind, limits.aheadInAll) = (1 << 20, 256 << 10, 6 << 20)
        (limits.firstPiece, limits.largestPiece, limits.shortJump) = (64 << 10, 1 << 20, 32 << 10)
        (limits.sample, limits.trial, limits.silence, limits.helperSilence) = (0.1, 0.4, 1, 0.5)
        limits.starving = 0.5
        return limits
    }

    private func make(_ rules: FakeHost.Rules, headers: [String: String] = [:], hosts: MediaHosts = MediaHosts(), opened: OpenedFiles = OpenedFiles(),
                      more: Bool = true, limits: MediaLoader.Limits? = nil) -> (loader: MediaLoader, host: FakeHost) {
        let host = FakeHost(rules)
        let loader = MediaLoader(source: .init(url: address, headers: headers), hosts: hosts, opened: opened, allowsMoreConnections: more,
                                 limits: limits ?? quick, transport: host)
        addTeardownBlock { loader.close() }
        return (loader, host)
    }

    /// Reads `count` bytes on a thread of its own, as mpv does, and checks each.
    @discardableResult
    private func read(_ reader: MediaLoader.Reader, from start: Int64? = nil, count: Int, timeout: TimeInterval = 20,
                      file: StaticString = #filePath, line: UInt = #line) async -> Int {
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { reader.cancel() }
        return await withCheckedContinuation { done in
            Thread.detachNewThread {
                var total = 0
                defer { done.resume(returning: total) }
                if let start { _ = reader.seek(to: start) }
                var place = start ?? 0
                let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 << 10, alignment: 16)
                defer { buffer.deallocate() }
                while total < count {
                    let got = reader.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[0..<min(buffer.count, count - total)]))
                    guard got > 0 else { return }
                    if start != nil, FakeHost.bytes(from: place, count: got) != Data(buffer[0..<got]) {
                        XCTFail("wrong bytes near \(place)", file: file, line: line)
                        return
                    }
                    place += Int64(got)
                    total += got
                }
            }
        }
    }

    // MARK: Reading

    func testOneConnectionIsEnoughForAFastSource() async throws {
        let (loader, host) = make(.init())
        let reader = try XCTUnwrap(loader.openReader(.video))
        XCTAssertEqual(reader.size(), 40 << 20)
        loader.noteLoaded()
        loader.noteDuration(10) // 4 MiB a second
        let got = await read(reader, from: 0, count: 40 << 20)
        XCTAssertEqual(got, 40 << 20)
        XCTAssertEqual(host.requests.count, 1)
        let after = await read(reader, count: 1)
        XCTAssertEqual(after, 0, "the end of the file is an end, not an error")
        XCTAssertEqual(loader.outcome, .open)
    }

    func testReadsStopWhereThePlayerDoes() async throws {
        let (loader, host) = make(.init())
        let reader = try XCTUnwrap(loader.openReader(.video))
        await read(reader, from: 0, count: 1 << 20)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertLessThan(loader.log.bytes, 6 << 20, "a player that rests isn't loaded further ahead than the window")
        await read(reader, from: 1 << 20, count: 8 << 20)
        XCTAssertEqual(host.requests.count, 1, "the held request goes on")
    }

    func testJumpsAroundBringTheRightBytes() async throws {
        let (loader, _) = make(.init(rate: 60 << 20))
        let reader = try XCTUnwrap(loader.openReader(.video))
        var random = SystemRandomNumberGenerator()
        var place: Int64 = 0
        for step in 0..<40 {
            let target = step % 4 == 0 ? Int64.random(in: 0..<(39 << 20), using: &random)
                : min(39 << 20, max(0, place + Int64.random(in: -600_000...600_000, using: &random)))
            await read(reader, from: target, count: 200_000)
            place = target
        }
    }

    func testTheIndexAtTheEndCostsOneRequestMore() async throws {
        let (loader, host) = make(.init())
        let reader = try XCTUnwrap(loader.openReader(.video))
        await read(reader, from: 0, count: 100_000)
        await read(reader, from: (40 << 20) - 50_000, count: 50_000)
        await read(reader, from: 100_000, count: 3 << 20)
        XCTAssertEqual(host.requests.count, 2, "back to the request it left")
    }

    /// Opening a film again, also by a fresh link, doesn't wait for its index.
    func testAFileOpenedBeforeHasItsIndexAtOnce() async throws {
        let opened = OpenedFiles()
        func requests(_ rules: FakeHost.Rules) async throws -> Int {
            let (loader, host) = make(rules, opened: opened)
            let reader = try XCTUnwrap(loader.openReader(.video))
            await read(reader, from: 0, count: 100_000)
            await read(reader, from: (40 << 20) - 300_000, count: 300_000)
            loader.noteLoaded()
            await read(reader, from: 100_000, count: 1 << 20)
            return host.requests.count
        }
        var counts = [Int]()
        for rules in [FakeHost.Rules(), .init(rate: 4 << 20), .init(size: 41 << 20), .init()] { counts.append(try await requests(rules)) }
        XCTAssertEqual(counts, [2, 1, 2, 1], "the third file is another one")
    }

    func testABrokenConnectionGoesOnWhereItStopped() async throws {
        let (loader, host) = make(.init(rate: 80 << 20, cut: 3 << 20))
        let reader = try XCTUnwrap(loader.openReader(.video))
        let got = await read(reader, from: 0, count: 20 << 20)
        XCTAssertEqual(got, 20 << 20)
        XCTAssertLessThanOrEqual(host.requests.count, 9)
    }

    // MARK: More connections

    /// 2 MiB a second for each connection, a video that needs 4.
    private var slow: FakeHost.Rules { .init(rate: 2 << 20) }

    private func play(_ loader: MediaLoader, seconds: TimeInterval) async throws -> Int {
        let reader = try XCTUnwrap(loader.openReader(.video))
        _ = reader.size()
        loader.noteLoaded()
        loader.noteDuration(10)
        let start = Date()
        Task.detached { try await Task.sleep(for: .seconds(seconds)); reader.cancel() }
        let got = await read(reader, from: 0, count: 40 << 20)
        XCTAssertLessThan(Date().timeIntervalSince(start), seconds + 2)
        return got
    }

    func testASlowSourceGetsMoreConnections() async throws {
        let (loader, host) = make(slow)
        let got = try await play(loader, seconds: 4)
        XCTAssertGreaterThan(got, 11 << 20, "one connection brings 8 MiB in that time")
        XCTAssertGreaterThan(host.openedAtOnce, 1)
        XCTAssertLessThanOrEqual(host.openedAtOnce, quick.mostConnections)
        XCTAssertTrue(host.requests.allSatisfy { $0.through == nil }, "a refusal later must leave a request that can run on")
    }

    func testTheSettingKeepsItAtOne() async throws {
        let (loader, host) = make(slow, more: false)
        _ = try await play(loader, seconds: 2)
        XCTAssertEqual(host.requests.count, 1)
    }

    func testAHostThatRefusesIsLeftAtOneAndRemembered() async throws {
        let hosts = MediaHosts()
        let (loader, host) = make(.init(rate: 2 << 20, mostOpen: 1), hosts: hosts)
        let got = try await play(loader, seconds: 3)
        XCTAssertGreaterThan(got, 5 << 20, "the refusal costs nothing: one connection brings 6 MiB")
        XCTAssertTrue(hosts.isSingle("media.example"))
        XCTAssertEqual(loader.outcome, .open)
        let asked = host.requests.count

        let (again, second) = make(.init(rate: 2 << 20, mostOpen: 1), hosts: hosts)
        _ = try await play(again, seconds: 1.5)
        XCTAssertEqual(second.requests.count, 1)
        XCTAssertGreaterThan(asked, 1)
    }

    func testMoreConnectionsGoWhenTheLineIsTheLimit() async throws {
        let hosts = MediaHosts()
        let (loader, host) = make(.init(rate: 2 << 20, line: 2 << 20), hosts: hosts)
        let got = try await play(loader, seconds: 4)
        XCTAssertFalse(hosts.allowsMore("media.example"))
        XCTAssertFalse(hosts.isSingle("media.example"), "nothing was refused")
        XCTAssertLessThanOrEqual(host.openNow, 1)
        XCTAssertGreaterThan(got, 4 << 20)
    }

    // MARK: What it can't read

    func testStepsAsideWhereFFmpegMayDoBetter() async throws {
        for (rules, why) in [
            (FakeHost.Rules(answersRanges: false), "no_ranges"), (.init(status: 403), "http_403"),
            (.init(type: "application/vnd.apple.mpegurl"), "playlist"), (.init(begins: Data("#EXTM3U\n".utf8)), "playlist"),
            (.init(begins: Data("\n <!doctype html>".utf8)), "playlist"),
        ] {
            let (loader, _) = make(rules)
            let reader = try XCTUnwrap(loader.openReader(.video))
            let got = await read(reader, count: 1000)
            XCTAssertEqual(got, 0)
            XCTAssertEqual(loader.outcome, .stepsAside(why))
        }
        let (loader, _) = make(.init(status: 404))
        let reader = try XCTUnwrap(loader.openReader(.video))
        XCTAssertNil(reader.size())
        XCTAssertEqual(loader.outcome, .failed("http_404"))
    }

    func testABusyHostGetsAFewTries() async throws {
        let (loader, host) = make(.init(status: 503))
        let reader = try XCTUnwrap(loader.openReader(.video))
        Task.detached { try await Task.sleep(for: .milliseconds(500)); host.change { $0.status = nil } }
        let got = await read(reader, from: 0, count: 100_000)
        XCTAssertEqual(got, 100_000)
    }

    // MARK: Trouble on the way

    func testALinkThatExpiresFailsOnlyWhenThePlayerRunsDry() async throws {
        let (loader, host) = make(.init(rate: 80 << 20, redirectsTo: URL(string: "https://cdn.example/a")!))
        let reported = Reported()
        loader.onFailure = { reported.reason = $0 }
        let reader = try XCTUnwrap(loader.openReader(.video))
        await read(reader, from: 0, count: 1 << 20)
        loader.noteLoaded()
        host.change { $0.status = 410; $0.cut = 1 }
        let reading = Task { await self.read(reader, from: 1 << 20, count: 30 << 20) }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(loader.outcome, .open, "the player still has video to show")
        XCTAssertEqual(host.requests.map(\.url.host), ["media.example", "cdn.example", "media.example"], "the link itself is asked once more")
        loader.noteStarving(true)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(reported.reason, "http_410")
        XCTAssertEqual(loader.outcome, .failed("http_410"))
        _ = await reading.value
    }

    /// The front piece can't be opened again while a later one, held at its
    /// window, takes the host's only place.
    func testALaterPieceMakesRoomForTheOneThatPlays() async throws {
        let (loader, host) = make(slow)
        let reader = try XCTUnwrap(loader.openReader(.video))
        _ = reader.size()
        loader.noteLoaded()
        loader.noteDuration(10)
        await read(reader, from: 0, count: 3 << 20)
        XCTAssertGreaterThan(host.openedAtOnce, 1)
        host.change { $0.mostOpen = 1; $0.cut = 1 << 20 }
        let got = await read(reader, from: 3 << 20, count: 6 << 20, timeout: 12)
        XCTAssertEqual(got, 6 << 20)
    }

    func testAPausedPlayerLoadsNoFurtherAfterConnectionsBroke() async throws {
        let (loader, host) = make(slow)
        let reader = try XCTUnwrap(loader.openReader(.video))
        _ = reader.size()
        loader.noteLoaded()
        loader.noteDuration(10)
        await read(reader, from: 0, count: 2 << 20)
        host.hangUp()
        await read(reader, from: 2 << 20, count: 100_000)
        host.change { $0.rate = 100 << 20 }
        try await Task.sleep(for: .seconds(1))
        XCTAssertLessThan(loader.log.bytes, 14 << 20, "what is held in all stays within its limit")
    }

    func testAJumpJustPastAHeldRequestWakesIt() async throws {
        let (loader, _) = make(.init())
        let reader = try XCTUnwrap(loader.openReader(.video))
        await read(reader, from: 0, count: 100_000)
        try await Task.sleep(for: .milliseconds(200)) // held at its window
        let edge = loader.log.bytes
        let got = await read(reader, from: edge + 10_000, count: 100_000, timeout: 3)
        XCTAssertEqual(got, 100_000)
    }

    func testClosingEndsAWaitingRead() async throws {
        let (loader, host) = make(.init(rate: 0))
        let reader = try XCTUnwrap(loader.openReader(.video))
        Task.detached { try await Task.sleep(for: .milliseconds(200)); loader.close() }
        let got = await read(reader, count: 1000, timeout: 3)
        XCTAssertEqual(got, 0)
        XCTAssertEqual(host.openNow, 0)
        XCTAssertNil(loader.openReader(.video))
    }

    // MARK: Previews

    func testPreviewsUseWhatIsThereAndSmallRequests() async throws {
        let (loader, host) = make(.init())
        let reader = try XCTUnwrap(loader.openReader(.video))
        await read(reader, from: 0, count: 200_000)
        await read(reader, from: (40 << 20) - 100_000, count: 100_000)
        await read(reader, from: 200_000, count: 100_000)
        loader.noteLoaded()
        let asked = host.requests.count
        let preview = try XCTUnwrap(loader.openReader(.preview))
        XCTAssertEqual(preview.size(), 40 << 20)
        await read(preview, from: 0, count: 100_000)
        await read(preview, from: (40 << 20) - 100_000, count: 100_000)
        XCTAssertEqual(host.requests.count, asked, "start and index are there already")
        await read(preview, from: 20 << 20, count: 500_000)
        let request = try XCTUnwrap(host.requests.last)
        XCTAssertEqual(host.requests.count, asked + 1)
        XCTAssertEqual(request.through, (21 << 20) - 1, "no more than a preview needs")
        XCTAssertFalse(host.requests.dropLast().map(\.lane).contains(request.lane), "never on the video's connection")
        await read(reader, from: 300_000, count: 2 << 20)
    }

    func testAPreviewEndsAServerThatSendsMoreThanItAskedFor() async throws {
        let (loader, host) = make(.init())
        let reader = try XCTUnwrap(loader.openReader(.video))
        await read(reader, from: 0, count: 200_000)
        loader.noteLoaded()
        host.change { $0.ignoresTheEnd = true; $0.rate = 40 << 20 }
        let preview = try XCTUnwrap(loader.openReader(.preview))
        await read(preview, from: 10 << 20, count: 500_000)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(host.sentToPreviews.count, 1)
        XCTAssertLessThan(host.sentToPreviews.first ?? 0, 4 << 20, "it doesn't take the rest of the file")
        let got = await read(preview, from: (10 << 20) + 500_000, count: 200_000)
        XCTAssertEqual(got, 200_000, "what came is kept")
    }

    func testPreviewsWaitWhileTheVideoRunsDry() async throws {
        let (loader, host) = make(.init())
        let reader = try XCTUnwrap(loader.openReader(.video))
        await read(reader, from: 0, count: 200_000)
        loader.noteLoaded()
        loader.noteStarving(true)
        let preview = try XCTUnwrap(loader.openReader(.preview))
        let reading = Task { await self.read(preview, from: 20 << 20, count: 1000) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(host.requests.count, 1)
        loader.noteStarving(false)
        let got = await reading.value
        XCTAssertEqual(got, 1000)
    }

    // MARK: Rules

    func testHeadersStayWithTheirHost() {
        let source = MediaLoader.Source(url: address, headers: ["Referer": "https://site.example/", "X-Token": "secret", "Range": "bytes=5-",
                                                                "User-Agent": "player", "Accept-Encoding": "gzip"])
        let own = MediaLoader.headers(source, for: URL(string: "https://media.example/other")!)
        XCTAssertEqual(own["X-Token"], "secret")
        XCTAssertEqual(own["Accept-Encoding"], "identity")
        XCTAssertNil(own["Range"])
        let other = MediaLoader.headers(source, for: URL(string: "https://cdn.example/film.mkv")!)
        XCTAssertNil(other["X-Token"])
        XCTAssertEqual(other["Referer"], "https://site.example/")
        XCTAssertEqual(other["User-Agent"], "player")
        XCTAssertNil(MediaLoader.headers(source, for: URL(string: "http://media.example/film.mkv")!)["X-Token"], "another scheme is another origin")
    }

    func testContentRange() {
        XCTAssertEqual(MediaLoader.contentRange("bytes 0-99/1234")?.total, 1234)
        XCTAssertEqual(MediaLoader.contentRange("bytes 100-1233/1234")?.start, 100)
        XCTAssertNil(MediaLoader.contentRange("bytes 5-9/*")?.total)
        XCTAssertNil(MediaLoader.contentRange("bytes 0-99/9223372036854775807"), "no file is that large")
        for wrong in [nil, "", "bytes */1234", "items 0-9/10", "bytes 0-9", "bytes 10-19/10", "bytes x-9/10"] {
            XCTAssertNil(MediaLoader.contentRange(wrong), wrong ?? "nil")
        }
    }

    func testHostsAreRememberedWithoutTheirNames() throws {
        let name = "media-hosts-\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let hosts = MediaHosts(store: store)
        let now = Date()
        hosts.allowsOne("media.example", now: now)
        XCTAssertFalse(hosts.allowsMore("media.example"))
        XCTAssertTrue(MediaHosts(store: store).isSingle("media.example"))
        XCTAssertFalse(MediaHosts(store: store).isSingle("media.example", now: now + MediaHosts.singleFor + 1))
        XCTAssertFalse("\(store.dictionaryRepresentation())".contains("media.example"))
        for _ in 0..<MediaHosts.requestBudget { hosts.noteRequest("other.example", now: now) }
        XCTAssertFalse(hosts.allowsMore("other.example", now: now + 1))
        XCTAssertTrue(hosts.allowsMore("other.example", now: now + MediaHosts.window + 1))
    }
}
