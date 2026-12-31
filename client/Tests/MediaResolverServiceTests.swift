import Network
import XCTest
@testable import CloudStream

/// The capture script and navigation delegate report the requests real
/// WebKit pages make, served deterministically from a loopback HTTP server.
@MainActor
final class MediaResolverServiceTests: XCTestCase {
    /// Stands in for the engine: records reports, stops at the intercept, receives completion.
    private actor FakeEngine: MediaResolveClient {
        private(set) var observed: [String] = []
        private(set) var completion: MediaCompleteRequestDto?
        let stopOn: String

        init(stopOn: String) { self.stopOn = stopOn }

        func observeMedia(taskId: String, requests: [MediaObservedRequestDto]) async throws -> MediaObserveResponseDto {
            observed += requests.map(\.url)
            return MediaObserveResponseDto(known: true, stop: observed.contains { $0.contains(stopOn) })
        }

        func completeMedia(_ request: MediaCompleteRequestDto) async throws { completion = request }
    }

    /// An engine that dropped the task after its first report.
    private actor ForgetfulEngine: MediaResolveClient {
        private(set) var completed = false

        func observeMedia(taskId: String, requests: [MediaObservedRequestDto]) async throws -> MediaObserveResponseDto {
            MediaObserveResponseDto(known: !requests.isEmpty, stop: false)
        }

        func completeMedia(_ request: MediaCompleteRequestDto) async throws { completed = true }
    }

    /// Minimal HTTP/1.1 server on 127.0.0.1 serving fixed bodies by path.
    private final class FixtureServer: @unchecked Sendable {
        private let listener: NWListener
        private let pages: [String: (String, String)]
        private let queue = DispatchQueue(label: "fixture-server")
        /// Connections for `/hang`, which gets no answer.
        private var held: [NWConnection] = []
        var port: UInt16 { listener.port?.rawValue ?? 0 }

        init(pages: [String: (String, String)]) throws {
            // Fixtures stand in for remote hosts on loopback (LocalDestination).
            LocalDestination.testingAllowsLoopback.store(true, ordering: .relaxed)
            self.pages = pages
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        }

        func start() async throws {
            let ready = AsyncStream<Void> { continuation in
                listener.stateUpdateHandler = { if case .ready = $0 { continuation.yield(); continuation.finish() } }
            }
            listener.start(queue: queue)
            for await _ in ready { return }
        }

        func stop() { listener.cancel() }

        private func serve(_ connection: NWConnection) {
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, pages] data, _, _, _ in
                let line = data.flatMap { String(data: $0, encoding: .utf8) }?.split(separator: "\r\n").first ?? ""
                let path = line.split(separator: " ").dropFirst().first.map(String.init)?.components(separatedBy: "?").first ?? "/"
                if path == "/hang" { self?.held.append(connection); return }
                let (type, body) = pages[path] ?? ("text/plain", "")
                let status = pages[path] == nil ? "404 Not Found" : "200 OK"
                let response = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\n" +
                    "Access-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    override func setUp() async throws {
        // No engine here: a proxy that refuses every connection. Loopback
        // fixtures bypass it, as WebKit does for loopback.
        WebContentNetworkPolicy.shared.egressSource = { WebContentEgressDto(host: "127.0.0.1", port: 1, username: "t", password: "t") }
        WebContentNetworkPolicy.shared.reset()
        LocalDestination.testingAllowsLoopback.store(true, ordering: .relaxed)
    }

    private func task(_ url: String, script: String? = nil, timeoutMs: Int64 = 15_000) -> MediaPendingDto {
        MediaPendingDto(taskId: UUID().uuidString, url: url, method: "GET", headers: [:], userAgent: nil, script: script,
                        timeoutMs: timeoutMs, ageMs: 0)
    }

    private func waitForCompletion(_ engine: FakeEngine, seconds: Double = 20) async -> MediaCompleteRequestDto? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let done = await engine.completion { return done }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    func testScriptGeneratedAndMediaRequestsAreReportedUntilTheEngineStops() async throws {
        let html = """
        <html><head><title>Fixture Player</title></head><body>
        <video id="v"></video>
        <iframe src="/frame"></iframe>
        <script>
          fetch('/api/source.json').then(r => r.text()).then(() => {
            const x = new XMLHttpRequest(); x.open('GET', '/subs/en.vtt'); x.send();
            document.getElementById('v').src = '/media/fallback.mp4';
          });
        </script></body></html>
        """
        let frame = "<html><body><script>setTimeout(() => fetch('/hls/master.m3u8'), 300)</script></body></html>"
        let server = try FixtureServer(pages: [
            "/embed": ("text/html", html), "/frame": ("text/html", frame),
            "/api/source.json": ("application/json", "{}"), "/subs/en.vtt": ("text/vtt", "WEBVTT"),
            "/media/fallback.mp4": ("video/mp4", ""), "/hls/master.m3u8": ("application/vnd.apple.mpegurl", "#EXTM3U"),
        ])
        try await server.start()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        let engine = FakeEngine(stopOn: ".m3u8")
        MediaResolverService.shared.start(task("\(base)/embed", script: "document.title"), client: engine)
        let completion = await waitForCompletion(engine)
        XCTAssertNotNil(completion, "the session completes once the engine says stop")
        let observed = await engine.observed
        for path in ["/embed", "/frame", "/api/source.json", "/subs/en.vtt", "/media/fallback.mp4", "/hls/master.m3u8"] {
            XCTAssertTrue(observed.contains("\(base)\(path)"), "\(path) was not reported; got \(observed)")
        }
        XCTAssertTrue(MediaResolverService.shared.activeTaskIds.isEmpty, "the session is torn down")
    }

    /// F-005: the engine stops waiting at `timeoutMs`. A page that never
    /// reaches the intercept must still report its script result and cookies
    /// before then, or the engine has already let the task go.
    func testAPageThatNeverMatchesReportsBeforeTheEngineGivesUp() async throws {
        typealias S = MediaResolverService.Session
        XCTAssertEqual(S.completionDeadline(timeoutMs: 20_000), .seconds(18))
        XCTAssertEqual(S.completionDeadline(timeoutMs: 2_500), .seconds(1))
        XCTAssertEqual(S.completionDeadline(timeoutMs: 800), .milliseconds(400))

        let server = try FixtureServer(pages: ["/slow": ("text/html", "<html><head><title>Still loading</title></head></html>")])
        try await server.start()
        defer { server.stop() }
        let engine = FakeEngine(stopOn: "never")
        let started = ContinuousClock.now
        // Room for WebKit's first start in a fresh process; the report is due
        // 2 s before the engine's 8 s are up.
        MediaResolverService.shared.start(task("http://127.0.0.1:\(server.port)/slow", script: "document.title", timeoutMs: 8_000),
                                          client: engine)
        let completion = await waitForCompletion(engine, seconds: 10)
        let took = ContinuousClock.now - started
        XCTAssertNotNil(completion)
        XCTAssertGreaterThanOrEqual(took, .milliseconds(5_900), "it waited for the page, took \(took)")
        XCTAssertLessThan(took, .milliseconds(7_500), "reported with time to spare, took \(took)")
        XCTAssertEqual(completion?.scriptResult, #""Still loading""#)
    }

    /// On Android the script runs at each request, so a page that never ends
    /// loading (an advertisement that hangs) still gives its answer.
    func testTheScriptAnswersOnAPageThatNeverFinishesLoading() async throws {
        let html = """
        <html><body><script>setTimeout(() => { window.answer = 'early'; fetch('/api/source.json'); }, 500)</script>
        <img src="/hang"></body></html>
        """
        let server = try FixtureServer(pages: ["/page": ("text/html", html), "/api/source.json": ("application/json", "{}")])
        try await server.start()
        defer { server.stop() }
        let engine = FakeEngine(stopOn: "never")
        MediaResolverService.shared.start(task("http://127.0.0.1:\(server.port)/page", script: "window.answer || ''", timeoutMs: 8_000),
                                          client: engine)
        let completion = await waitForCompletion(engine, seconds: 10)
        XCTAssertEqual(completion?.scriptResult, #""early""#)
    }

    func testAQuietPageTheEngineNoLongerWantsGivesItsSlotBack() async throws {
        let server = try FixtureServer(pages: ["/quiet": ("text/html", "<html><head><title>Quiet</title></head></html>")])
        try await server.start()
        defer { server.stop() }
        let engine = ForgetfulEngine()
        let page = task("http://127.0.0.1:\(server.port)/quiet", timeoutMs: 60_000)
        MediaResolverService.shared.start(page, client: engine)
        XCTAssertTrue(MediaResolverService.shared.activeTaskIds.contains(page.taskId))
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, MediaResolverService.shared.activeTaskIds.contains(page.taskId) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertFalse(MediaResolverService.shared.activeTaskIds.contains(page.taskId), "long before its own time runs out")
        let completed = await engine.completed
        XCTAssertFalse(completed, "a dropped task gets no report")
        MediaResolverService.shared.reset()
    }

    func testScriptResultIsJsonEncodedLikeAndroid() {
        typealias S = MediaResolverService.Session
        XCTAssertEqual(S.jsonValue("He said \"hi\""), #""He said \"hi\"""#)
        XCTAssertEqual(S.jsonValue(NSNumber(value: 3)), "3")
        XCTAssertEqual(S.jsonValue(NSNumber(value: true)), "true")
        XCTAssertEqual(S.jsonValue(nil), "null")
        XCTAssertEqual(S.jsonValue(["a": 1]), #"{"a":1}"#)
    }

    func testOnlyWebURLsAreLoadedAndConcurrencyIsBounded() async {
        let engine = FakeEngine(stopOn: "never")
        MediaResolverService.shared.start(task("file:///etc/passwd"), client: engine)
        MediaResolverService.shared.start(task("javascript:alert(1)"), client: engine)
        XCTAssertTrue(MediaResolverService.shared.activeTaskIds.isEmpty)
        for _ in 0..<(MediaResolverService.maxConcurrent + 2) {
            MediaResolverService.shared.start(task("http://127.0.0.1:9/never", timeoutMs: 60_000), client: engine)
        }
        XCTAssertEqual(MediaResolverService.shared.activeTaskIds.count, MediaResolverService.maxConcurrent)
        MediaResolverService.shared.reset()
        XCTAssertTrue(MediaResolverService.shared.activeTaskIds.isEmpty)
    }
}
