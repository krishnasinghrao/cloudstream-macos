import XCTest
@testable import CloudStream

/// Extension-created WebViews run in real WebKit. The engine side
/// is a fake that records what the app reports.
@MainActor
final class WebViewSessionServiceTests: XCTestCase {
    private actor FakeEngine: WebViewSessionClient {
        private(set) var results: [String: WebViewResultDto] = [:]
        private(set) var events: [WebViewEventPayload] = []
        private var slow = false
        func beSlow() { slow = true }
        func completeWebView(_ result: WebViewResultDto) async throws { results[result.commandId] = result }
        func reportWebView(_ event: WebViewEventDto) async throws {
            if slow { try await Task.sleep(for: .milliseconds(Int.random(in: 0...3))) }
            events.append(event.event)
        }
    }

    override func setUp() async throws {
        // No engine here: pages that need the network would fail closed.
        WebContentNetworkPolicy.shared.egressSource = { WebContentEgressDto(host: "127.0.0.1", port: 1, username: "t", password: "t") }
        WebContentNetworkPolicy.shared.reset()
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("timed out")
    }

    private func eval(_ service: WebViewSessionService, _ engine: FakeEngine, session: String, _ script: String) async throws -> String? {
        let id = UUID().uuidString
        service.handle(WebViewCommandDto(commandId: id, session: session, op: "eval", script: script), client: engine)
        try await waitUntil { await engine.results[id] != nil }
        return await engine.results[id]?.result
    }

    func testPagesCallRegisteredInterfacesAndScriptsReturnAndroidStyleJSON() async throws {
        let service = WebViewSessionService.shared
        let engine = FakeEngine()
        let session = UUID().uuidString
        defer { service.handle(WebViewCommandDto(commandId: UUID().uuidString, session: session, op: "destroy"), client: engine) }
        let load = UUID().uuidString
        service.handle(WebViewCommandDto(commandId: load, session: session, op: "load",
            html: "<html><body><script>Bridge.deliver('hello', 42); window.secret = 'k' + 'ey';</script></body></html>",
            baseUrl: "https://example.test/", interfaces: ["Bridge"]), client: engine)
        try await waitUntil { await engine.events.contains { $0.kind == "finished" } }
        let load_ = await engine.results[load]
        XCTAssertNil(load_?.error)
        let call = await engine.events.first { $0.kind == "call" }
        XCTAssertEqual(call?.name, "Bridge")
        XCTAssertEqual(call?.method, "deliver")
        XCTAssertEqual(call?.args, ["hello", "42"])

        let sum = try await eval(service, engine, session: session, "1 + 1")
        XCTAssertEqual(sum, "2")
        let text = try await eval(service, engine, session: session, "window.secret")
        XCTAssertEqual(text, "\"key\"", "strings are JSON-encoded, as on Android")
        let object = try await eval(service, engine, session: session, "({a: 1})")
        XCTAssertEqual(object, "{\"a\":1}")
        let missing = try await eval(service, engine, session: session, "notDefinedAnywhere")
        XCTAssertEqual(missing, "null", "a throwing script reports null")
    }

    func testOnlyWebURLsLoadAndDestroyDropsTheView() async throws {
        let service = WebViewSessionService.shared
        let engine = FakeEngine()
        let session = UUID().uuidString
        let before = service.sessionCount
        let refused = UUID().uuidString
        service.handle(WebViewCommandDto(commandId: refused, session: session, op: "load", url: "file:///etc/hosts"), client: engine)
        try await waitUntil { await engine.results[refused] != nil }
        let result = await engine.results[refused]
        XCTAssertNotNil(result?.error)
        load(service, engine, session: session, html: "<p>page</p>")
        XCTAssertEqual(service.sessionCount, before + 1)
        let destroy = UUID().uuidString
        service.handle(WebViewCommandDto(commandId: destroy, session: session, op: "destroy"), client: engine)
        XCTAssertEqual(service.sessionCount, before)
        try await Task.sleep(for: .milliseconds(200))
        let answer = await engine.results[destroy]
        XCTAssertNil(answer, "the engine waits for none")
    }

    private func load(_ service: WebViewSessionService, _ engine: FakeEngine, session: String, html: String? = nil, url: String? = nil) {
        service.handle(WebViewCommandDto(commandId: UUID().uuidString, session: session, op: "load", url: url,
            headers: url == nil ? [:] : ["Referer": "https://example.test/"], html: html,
            baseUrl: html == nil ? nil : "https://example.test/", interfaces: ["Bridge"]), client: engine)
    }

    func testCallsArriveInTheOrderThePageMadeThemAndAFloodIsBounded() async throws {
        let service = WebViewSessionService.shared
        let engine = FakeEngine()
        await engine.beSlow()
        let session = UUID().uuidString
        defer { service.handle(WebViewCommandDto(commandId: UUID().uuidString, session: session, op: "destroy"), client: engine) }
        load(service, engine, session: session, html: """
        <html><body><script>
          Bridge.big('x'.repeat(\(WebViewSessionService.Session.maxArgument + 1)));
          for (var i = 0; i < 3000; i++) { Bridge.piece(i); }
        </script></body></html>
        """)
        try await waitUntil(20) { await engine.events.contains { $0.kind == "finished" } }
        let calls = await engine.events.filter { $0.kind == "call" }
        XCTAssertFalse(calls.contains { $0.method == "big" }, "the engine takes no argument of that size")
        let numbers = calls.compactMap { $0.args.first.flatMap(Int.init) }
        XCTAssertEqual(numbers.first, 0)
        XCTAssertEqual(numbers, numbers.sorted())
        XCTAssertGreaterThanOrEqual(numbers.count, WebViewSessionService.Session.maxQueuedCalls)
        let kinds = await engine.events.map(\.kind)
        XCTAssertEqual(kinds.lastIndex(of: "finished"), kinds.count - 1, "complete only after what came before it")
    }

    func testThePagesRequestsAndCookiesReachTheExtension() async throws {
        let service = WebViewSessionService.shared
        let engine = FakeEngine()
        let session = UUID().uuidString
        defer { service.handle(WebViewCommandDto(commandId: UUID().uuidString, session: session, op: "destroy"), client: engine) }
        load(service, engine, session: session, html: """
        <html><body><script>
          document.cookie = 'passed=yes';
          fetch('/api/source.json').catch(function () {});
          fetch('/api/source.json').catch(function () {});
          var x = new XMLHttpRequest(); x.open('POST', 'https://media.example.test/list.m3u8'); try { x.send(); } catch (e) {}
        </script></body></html>
        """)
        try await waitUntil { await engine.events.contains { $0.kind == "finished" } }
        let events = await engine.events
        let requests = events.filter { $0.kind == "request" }
        XCTAssertEqual(requests.filter { $0.url == "https://example.test/api/source.json" }.count, 1, "each address once")
        XCTAssertEqual(requests.first { $0.url == "https://media.example.test/list.m3u8" }?.method, "POST")
        XCTAssertEqual(events.last { $0.kind == "finished" }?.cookies?["example.test"], "passed=yes")
    }

    func testAPageThatCannotLoadIsReportedAsFinished() async throws {
        let service = WebViewSessionService.shared
        let engine = FakeEngine()
        let session = UUID().uuidString
        defer { service.handle(WebViewCommandDto(commandId: UUID().uuidString, session: session, op: "destroy"), client: engine) }
        // The proxy of setUp refuses every connection.
        load(service, engine, session: session, url: "https://example.test/watch")
        try await waitUntil { await engine.events.contains { $0.kind == "finished" } }
        let events = await engine.events
        XCTAssertEqual(events.map(\.kind), ["request", "finished"])
        XCTAssertEqual(events.last?.url, "https://example.test/watch")
    }

    func testAnAddressCountsOnceAndNoFurtherThanTheLimit() {
        var requests = MediaResolverService.PageRequests()
        XCTAssertTrue(requests.insert("https://a.example.test/1"))
        XCTAssertFalse(requests.insert("https://a.example.test/1"))
        XCTAssertFalse(requests.insert("data:text/plain,1"))
        XCTAssertFalse(requests.insert("https://a.example.test/" + String(repeating: "x", count: 8_192)))
        for number in 2...MediaResolverService.PageRequests.limit { XCTAssertTrue(requests.insert("https://a.example.test/\(number)")) }
        XCTAssertFalse(requests.insert("https://b.example.test/late"))
        XCTAssertEqual(requests.hosts, ["a.example.test"])
    }
}
