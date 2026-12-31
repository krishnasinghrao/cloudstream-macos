import WebKit
import XCTest
@testable import CloudStream

/// WebKit content an extension asks for, and
/// artwork it names, never reaches this Mac or the local network.
@MainActor
final class WebContentNetworkPolicyTests: XCTestCase {
    private var previousLoopback = false

    override func setUp() async throws {
        previousLoopback = LocalDestination.testingAllowsLoopback.load(ordering: .relaxed)
        LocalDestination.testingAllowsLoopback.store(false, ordering: .relaxed)
        // No engine in unit tests: a proxy that refuses every connection.
        WebContentNetworkPolicy.shared.egressSource = { WebContentEgressDto(host: "127.0.0.1", port: 1, username: "t", password: "t") }
        WebContentNetworkPolicy.shared.reset()
    }

    override func tearDown() async throws {
        LocalDestination.testingAllowsLoopback.store(previousLoopback, ordering: .relaxed)
    }

    func testLocalHostsAreRecognisedInEveryBrowserSpelling() {
        let local = [
            "localhost", "LOCALHOST.", "api.localhost", "127.0.0.1", "2130706433", "0x7f.1", "0177.0.0.1", "127.1", "0.0.0.0",
            "::1", "[::1]", "::ffff:127.0.0.1", "0:0:0:0:0:0:0:1", "10.1.2.3", "192.168.1.1", "172.16.0.1", "172.31.255.255",
            "100.64.0.1", "169.254.169.254", "fe80::1", "fd00::1", "printer.local", "nas.lan", "db.internal",
            "router.home.arpa", "router", "1.2.3.256",
        ]
        for host in local { XCTAssertTrue(LocalDestination.isLocalHost(host), host) }
        let remote = ["example.com", "93.184.216.34", "8.8.8.8", "2606:4700:4700::1111", "10.example.com", "127.0.0.1.nip.io"]
        for host in remote { XCTAssertFalse(LocalDestination.isLocalHost(host), host) }
        XCTAssertEqual(LocalDestination.ipv4("2130706433"), [127, 0, 0, 1])
        XCTAssertEqual(LocalDestination.ipv4("10.258"), [10, 0, 1, 2])
        XCTAssertNil(LocalDestination.ipv4("4294967296"))
    }

    func testLoopbackFixturesAreAllowedOnlyWhenTestsAskForIt() {
        LocalDestination.testingAllowsLoopback.store(true, ordering: .relaxed)
        XCTAssertFalse(LocalDestination.isLocalHost("127.0.0.1"))
        XCTAssertFalse(LocalDestination.isLocalHost("localhost"))
        XCTAssertTrue(LocalDestination.isLocalHost("192.168.1.1"), "only loopback is relaxed")
        XCTAssertTrue(LocalDestination.isLocalHost("169.254.169.254"))
    }

    func testArtworkAndSubtitleLoadsRefuseLocalAddresses() throws {
        XCTAssertFalse(BoundedHTTPResource.isAllowed(try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/tags"))))
        XCTAssertFalse(BoundedHTTPResource.isAllowed(try XCTUnwrap(URL(string: "http://192.168.1.1/poster.jpg"))))
        XCTAssertFalse(BoundedHTTPResource.isAllowed(try XCTUnwrap(URL(string: "http://169.254.169.254/latest/meta-data/"))))
        XCTAssertTrue(BoundedHTTPResource.isAllowed(try XCTUnwrap(URL(string: "https://image.example.com/p.jpg"))))
    }

    func testRuleListsCompileInWebKit() async throws {
        for blockLoopback in [true, false] {
            let list = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "cloudstream.web-content.test-\(blockLoopback)",
                encodedContentRuleList: WebContentNetworkPolicy.rulesJSON(blockLoopback: blockLoopback))
            XCTAssertNotNil(list)
        }
        let patterns = WebContentNetworkPolicy.blockedHostPatterns(blockLoopback: true)
        func blocked(_ url: String) -> Bool {
            patterns.contains { url.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
        }
        for url in ["http://127.0.0.1:8080/x", "http://localhost/", "http://a.localhost/", "http://[::1]:80/", "http://[::ffff:7f00:1]/",
                    "http://169.254.169.254/", "http://[fe80::1]/", "http://192.168.0.1/", "http://user:pw@127.0.0.1/",
                    "http://printer.local/", "http://router/", "ws://127.0.0.1:9/",
                    "http://localhost./", "http://a.localhost.:80/", "http://printer.local./", "http://router./"] {
            XCTAssertTrue(blocked(url), url)
        }
        for url in ["https://example.com/", "https://example.com./", "https://10.example.com/", "https://cdn.example.org:8443/a?b", "about:blank",
                    "blob:https://example.com/uuid", "data:text/html,x"] {
            XCTAssertFalse(blocked(url), url)
        }
    }

    func testNothingLoadsWithoutTheEngineProxy() async {
        WebContentNetworkPolicy.shared.egressSource = { throw URLError(.cannotConnectToHost) }
        WebContentNetworkPolicy.shared.reset()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let prepared = await WebContentNetworkPolicy.shared.prepare(configuration)
        XCTAssertFalse(prepared)
    }

    func testConfinedViewsUseTheProxyWithoutFailover() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let prepared = await WebContentNetworkPolicy.shared.prepare(configuration)
        XCTAssertTrue(prepared)
        let proxies = configuration.websiteDataStore.proxyConfigurations
        XCTAssertEqual(proxies.count, 1)
        XCTAssertEqual(proxies.first?.allowFailover, false)
        XCTAssertTrue(configuration.userContentController.userScripts.contains {
            $0.source == WebContentNetworkPolicy.peerConnectionBlock.source && !$0.isForMainFrameOnly
        })
    }

    /// WebRTC connects without the proxy and the rule list, so no frame of an
    /// extension's page may have it, on its first page or a later one.
    func testNoFrameCanOpenPeerConnections() async throws {
        let service = WebViewSessionService.shared
        let engine = RecordingWebViewEngine()
        let session = UUID().uuidString
        defer { service.handle(WebViewCommandDto(commandId: UUID().uuidString, session: session, op: "destroy"), client: engine) }
        for page in ["first", "second"] {
            service.handle(WebViewCommandDto(commandId: UUID().uuidString, session: session, op: "load",
                html: "<title>\(page)</title><body><iframe id='loaded' srcdoc='<p>x</p>'></iframe></body>",
                baseUrl: "https://example.test/"), client: engine)
            let script = """
            (function () {
              if (document.title !== "\(page)" || document.readyState !== "complete") { return null; }
              var empty = document.createElement("iframe");
              document.body.appendChild(empty);
              return [window, document.getElementById("loaded").contentWindow, empty.contentWindow]
                .map(function (frame) { return typeof frame.RTCPeerConnection; }).join();
            })()
            """
            var types: String?
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while ContinuousClock.now < deadline {
                let id = UUID().uuidString
                service.handle(WebViewCommandDto(commandId: id, session: session, op: "eval", script: script), client: engine)
                try await waitUntil { await engine.results[id] != nil }
                types = await engine.results[id]?.result
                if let types, types != "null" { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertEqual(types, "\"undefined,undefined,undefined\"", page)
        }
    }

    func testExtensionWebViewsRefuseLocalPagesAndOrigins() async throws {
        let service = WebViewSessionService.shared
        let engine = RecordingWebViewEngine()
        let session = UUID().uuidString
        defer { service.handle(WebViewCommandDto(commandId: UUID().uuidString, session: session, op: "destroy"), client: engine) }
        for (url, base) in [("http://127.0.0.1:11434/api/tags", nil), ("http://2130706433/", nil), (nil, "http://169.254.169.254/"),
                            (nil, "http://localhost:8080/")] as [(String?, String?)] {
            let id = UUID().uuidString
            service.handle(WebViewCommandDto(commandId: id, session: session, op: "load", url: url,
                html: url == nil ? "<p>x</p>" : nil, baseUrl: base), client: engine)
            try await waitUntil { await engine.results[id] != nil }
            let result = await engine.results[id]
            XCTAssertNotNil(result?.error, "\(url ?? base ?? "") must be refused")
        }
    }

    /// The decisive check: a page may not read a loopback service with a
    /// subresource request either (fetch/XHR never reach a navigation delegate).
    /// The control run proves the page would otherwise reach it.
    func testPagesCannotFetchLoopbackServices() async throws {
        let server = try RangeHTTPServer()
        server.set("/secret", .init(body: Data("secret".utf8), contentType: "text/plain"))

        LocalDestination.testingAllowsLoopback.store(true, ordering: .relaxed)
        let control = try await fetchOutcome(server.url("/secret"))
        XCTAssertEqual(control, "\"reached\"", "control: without the loopback rules the page reaches the service")
        let reached = server.requests.filter { $0.contains("/secret") }.count
        XCTAssertGreaterThan(reached, 0)

        LocalDestination.testingAllowsLoopback.store(false, ordering: .relaxed)
        let outcome = try await fetchOutcome(server.url("/secret"))
        XCTAssertEqual(outcome, "\"blocked\"")
        XCTAssertEqual(server.requests.filter { $0.contains("/secret") }.count, reached, "the loopback service never saw the request")
    }

    private func fetchOutcome(_ target: String) async throws -> String? {
        let service = WebViewSessionService.shared
        let engine = RecordingWebViewEngine()
        let session = UUID().uuidString
        defer { service.handle(WebViewCommandDto(commandId: UUID().uuidString, session: session, op: "destroy"), client: engine) }
        let html = """
        <script>
        fetch('\(target)', { mode: 'no-cors' }).then(() => { document.title = 'reached' }, () => { document.title = 'blocked' });
        </script>
        """
        let load = UUID().uuidString
        service.handle(WebViewCommandDto(commandId: load, session: session, op: "load", html: html, baseUrl: "http://example.test/"), client: engine)
        try await waitUntil { await engine.results[load] != nil }
        let loadResult = await engine.results[load]
        XCTAssertNil(loadResult?.error)
        var title: String?
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            let id = UUID().uuidString
            service.handle(WebViewCommandDto(commandId: id, session: session, op: "eval", script: "document.title"), client: engine)
            try await waitUntil { await engine.results[id] != nil }
            title = await engine.results[id]?.result
            if title == "\"blocked\"" || title == "\"reached\"" { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        return title
    }

    func testResolverAndSolverRefuseLocalTargets() {
        MediaResolverService.shared.start(MediaPendingDto(taskId: UUID().uuidString, url: "http://127.0.0.1:8080/embed", method: "GET",
            headers: [:], userAgent: nil, script: nil, timeoutMs: 10_000))
        XCTAssertTrue(MediaResolverService.shared.activeTaskIds.isEmpty)
        XCTAssertFalse(WebViewSolverService.shared.canSolve(targetUrl: "https://localhost/"))
        XCTAssertFalse(WebViewSolverService.shared.canSolve(targetUrl: "https://192.168.1.1/"))
        XCTAssertTrue(WebViewSolverService.shared.canSolve(targetUrl: "https://example.com/"))
    }

    /// An attempt that ends without a clearance (timeout, page or
    /// network failure) tells the engine, so its parked request ends at once.
    @MainActor
    func testASolveThatGivesUpIsReportedToTheEngine() async throws {
        let solver = WebViewSolverService.shared
        let original = solver.reportFailure
        defer { solver.reportFailure = original }
        var reported: [String] = []
        solver.reportFailure = { reported.append($0) }
        let taskId = UUID().uuidString
        XCTAssertTrue(solver.solve(taskId: taskId, targetUrl: "https://solver-gives-up.example/", timeout: 0.5))
        try await waitUntil(10) { !solver.isSolving }
        XCTAssertEqual(reported, [taskId])
    }

    func testAFirstAttemptAtASiteIsCutShortAndAKnownSiteGetsTheFullTime() async throws {
        XCTAssertEqual(WebViewSolverService.attemptTimeout("new.example", passed: [], first: 18, known: 30), 18)
        XCTAssertEqual(WebViewSolverService.attemptTimeout("known.example", passed: ["known.example"], first: 18, known: 30), 30)
        let solver = WebViewSolverService.shared
        let (original, first, known) = (solver.reportFailure, solver.firstAttemptTimeout, solver.knownSiteTimeout)
        defer { solver.reportFailure = original; solver.firstAttemptTimeout = first; solver.knownSiteTimeout = known }
        XCTAssertLessThan(first, known, "the shipped first attempt is the shorter one")
        solver.reportFailure = { _ in }
        solver.firstAttemptTimeout = 0.5
        solver.knownSiteTimeout = 60
        let started = ContinuousClock.now
        XCTAssertTrue(solver.solve(taskId: UUID().uuidString, targetUrl: "https://first-attempt.example/"))
        try await waitUntil(10) { !solver.isSolving }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "ended at the first-attempt limit, not the full time")
    }

    /// Challenges for different tasks run side by side, up to the
    /// limit, and one task is never solved twice at once.
    @MainActor
    func testSeveralChallengesRunAtOnceUpToTheLimit() async throws {
        let solver = WebViewSolverService.shared
        let (original, limit) = (solver.reportFailure, solver.maxConcurrent)
        defer { solver.reportFailure = original; solver.maxConcurrent = limit }
        XCTAssertGreaterThan(limit, 1, "the shipped limit allows more than one")
        var reported: [String] = []
        solver.reportFailure = { reported.append($0) }
        solver.maxConcurrent = 3
        let tasks = (0..<4).map { _ in UUID().uuidString }
        XCTAssertTrue(solver.solve(taskId: tasks[0], targetUrl: "https://one.example/", timeout: 1))
        XCTAssertFalse(solver.solve(taskId: tasks[0], targetUrl: "https://one.example/", timeout: 1), "same task twice")
        XCTAssertTrue(solver.solve(taskId: tasks[1], targetUrl: "https://two.example/", timeout: 1))
        XCTAssertTrue(solver.solve(taskId: tasks[2], targetUrl: "https://three.example/", timeout: 1))
        XCTAssertTrue(solver.isSolving(taskId: tasks[1]))
        XCTAssertFalse(solver.canStartAnother)
        XCTAssertFalse(solver.solve(taskId: tasks[3], targetUrl: "https://four.example/", timeout: 1), "over the limit")
        let started = ContinuousClock.now
        try await waitUntil(10) { !solver.isSolving }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(4), "they ran together, not one after another")
        XCTAssertEqual(Set(reported), Set(tasks.prefix(3)))
        XCTAssertTrue(solver.canStartAnother)
    }

    /// An attempt whose task the engine withdrew (nobody waits for
    /// it) stops without reporting a failure; one started from a newer list,
    /// or still listed, carries on.
    @MainActor
    func testAnAttemptWhoseTaskWasWithdrawnStopsWithoutReportingAFailure() async throws {
        let solver = WebViewSolverService.shared
        let original = solver.reportFailure
        defer { solver.reportFailure = original; solver.reset() }
        var reported: [String] = []
        solver.reportFailure = { reported.append($0) }
        let (gone, kept) = (UUID().uuidString, UUID().uuidString)
        XCTAssertTrue(solver.solve(taskId: gone, targetUrl: "https://gone.example/", timeout: 30))
        XCTAssertTrue(solver.solve(taskId: kept, targetUrl: "https://kept.example/", timeout: 30))
        solver.withdraw(notListedIn: [kept], askedAt: Date.distantPast)
        XCTAssertTrue(solver.isSolving(taskId: gone), "a list asked for before the attempt began says nothing about it")
        solver.withdraw(notListedIn: [kept], askedAt: Date())
        XCTAssertFalse(solver.isSolving(taskId: gone))
        XCTAssertTrue(solver.isSolving(taskId: kept))
        XCTAssertEqual(reported, [], "a withdrawn task is not a failure")
    }

    /// A challenge that fails while offline or just after waking is
    /// not reported, so the site is not put in the back-off.
    @MainActor
    func testAnAttemptThatFailsWhileTheNetworkIsDownIsNotHeldAgainstTheSite() async throws {
        let solver = WebViewSolverService.shared
        let (original, trusted) = (solver.reportFailure, solver.networkTrusted)
        defer { solver.reportFailure = original; solver.networkTrusted = trusted }
        var reported: [String] = []
        solver.reportFailure = { reported.append($0) }
        solver.networkTrusted = { false }
        XCTAssertTrue(solver.solve(taskId: UUID().uuidString, targetUrl: "https://offline.example/", timeout: 0.5))
        try await waitUntil(10) { !solver.isSolving }
        XCTAssertEqual(reported, [])
    }

    /// Requests to one site share one attempt, whichever extensions they come from.
    @MainActor
    func testTasksForOneSiteShareOneAttempt() async throws {
        let solver = WebViewSolverService.shared
        let (original, limit) = (solver.reportFailure, solver.maxConcurrent)
        defer { solver.reportFailure = original; solver.maxConcurrent = limit; solver.reset() }
        var reported: [String] = []
        solver.reportFailure = { reported.append($0) }
        solver.maxConcurrent = 1
        let started = solver.startedCount
        let tasks = (0..<3).map { _ in UUID().uuidString }
        for (index, task) in tasks.enumerated() {
            XCTAssertTrue(solver.solve(taskId: task, targetUrl: "https://shared.example/\(index)", timeout: 0.5), "joining needs no free place")
        }
        XCTAssertFalse(solver.solve(taskId: UUID().uuidString, targetUrl: "https://elsewhere.example/", timeout: 0.5))
        XCTAssertEqual(solver.startedCount, started + 1)
        XCTAssertTrue(tasks.allSatisfy(solver.isSolving(taskId:)))
        try await waitUntil(10) { !solver.isSolving }
        XCTAssertEqual(Set(reported), Set(tasks), "each of them hears that it failed")
    }

    /// Typing withdraws a search's requests and the next search asks the same
    /// site: it joins the attempt under way. One nobody waits for gives way to
    /// another site.
    @MainActor
    func testAnAttemptOutlivesAReplacedSearchAndGivesWayToAnotherSite() async throws {
        let solver = WebViewSolverService.shared
        let (original, limit) = (solver.reportFailure, solver.maxConcurrent)
        defer { solver.reportFailure = original; solver.maxConcurrent = limit; solver.reset() }
        solver.reportFailure = { _ in }
        solver.maxConcurrent = 1
        let started = solver.startedCount
        let (first, second, other) = (UUID().uuidString, UUID().uuidString, UUID().uuidString)
        XCTAssertTrue(solver.solve(taskId: first, targetUrl: "https://typed.example/a", timeout: 30))
        solver.withdraw(notListedIn: [], askedAt: Date())
        XCTAssertFalse(solver.isSolving(taskId: first))
        if solver.isSolving { // without an engine the page may already have been refused
            XCTAssertTrue(solver.solve(taskId: second, targetUrl: "https://typed.example/b", timeout: 30))
            XCTAssertEqual(solver.startedCount, started + 1, "joined, not started again")
            solver.withdraw(notListedIn: [], askedAt: Date())
        }
        XCTAssertTrue(solver.canStartAnother)
        XCTAssertTrue(solver.solve(taskId: other, targetUrl: "https://other.example/", timeout: 30))
        XCTAssertTrue(solver.isSolving(taskId: other))
    }

    func testOnlyAPageThatSaysSoIsACheck() {
        typealias Page = WebViewSolverService.Page
        XCTAssertEqual(Page(status: 403, headers: ["Cf-Mitigated": "challenge"]), .check)
        XCTAssertEqual(Page(status: 403, headers: ["Server": "cloudflare"]), .refused)
        XCTAssertEqual(Page(status: 503, headers: [:]), .refused)
        XCTAssertEqual(Page(status: 200, headers: ["Server": "cloudflare"]), .ordinary)
        XCTAssertEqual(Page(status: 404, headers: [:]), .ordinary)
    }

    func testAShownCheckStaysOnItsSite() {
        func belongs(_ address: String) -> Bool { WebViewSolverService.belongs(URL(string: address), to: "site.example") }
        XCTAssertTrue(belongs("https://site.example/a"))
        XCTAssertTrue(belongs("https://www.site.example/"))
        XCTAssertTrue(belongs("about:blank"))
        XCTAssertTrue(WebViewSolverService.belongs(URL(string: "https://site.example/"), to: "www.site.example"))
        XCTAssertFalse(belongs("https://othersite.example/"))
        XCTAssertFalse(belongs("https://site.example.evil.test/"))
        XCTAssertFalse(WebViewSolverService.belongs(nil, to: "site.example"))
    }

    /// A check that needs a person is offered once for a site, and not again after a no.
    @MainActor
    func testACheckIsOfferedOnceForASiteAndNotAgainOnceDeclined() async throws {
        let solver = WebViewSolverService.shared
        let lifetime = solver.offerLifetime
        defer { solver.offerLifetime = lifetime; solver.reset() }
        solver.reset()
        let host = "\(UUID().uuidString.lowercased()).example"
        solver.offer(host: host, targetUrl: "https://\(host)/", agent: nil)
        solver.offer(host: host, targetUrl: "https://\(host)/other", agent: nil)
        XCTAssertEqual(solver.offers.map(\.host), [host])
        solver.decline(try XCTUnwrap(solver.offers.first))
        solver.offer(host: host, targetUrl: "https://\(host)/", agent: nil)
        XCTAssertTrue(solver.offers.isEmpty, "they said no")

        solver.offerLifetime = 0.2
        let ignored = "\(UUID().uuidString.lowercased()).example"
        solver.offer(host: ignored, targetUrl: "https://\(ignored)/", agent: nil)
        XCTAssertEqual(solver.offers.count, 1)
        try await waitUntil(5) { solver.offers.isEmpty }
    }

    /// Once the person passed, what waited for the site is not a failure, the
    /// engine hears it, and the next request uses the same clearance.
    @MainActor
    func testAPassedCheckIsUsedForTheNextRequestToTheSite() async throws {
        let solver = WebViewSolverService.shared
        let (failure, passed) = (solver.reportFailure, solver.reportPassed)
        defer { solver.reportFailure = failure; solver.reportPassed = passed; solver.reset() }
        solver.reset()
        var (failed, told) = ([String](), [String]())
        solver.reportFailure = { failed.append($0) }
        solver.reportPassed = { told.append($0) }
        let host = "\(UUID().uuidString.lowercased()).example"
        let target = "https://\(host)/"
        solver.offer(host: host, targetUrl: target, agent: nil)
        let check = try XCTUnwrap(solver.offers.first)
        solver.open(check)
        XCTAssertEqual(solver.openCheck?.id, check.id)
        XCTAssertTrue(solver.offers.isEmpty)
        let waiting = UUID().uuidString
        XCTAssertTrue(solver.solve(taskId: waiting, targetUrl: target), "waits for the person too")
        XCTAssertTrue(solver.isSolving(taskId: waiting))
        solver.pass(check, cookies: ("cf_clearance=fixture", nil))
        XCTAssertNil(solver.openCheck)
        XCTAssertTrue(check.passed)
        XCTAssertEqual(told, [target])
        XCTAssertEqual(failed, [])
        let started = solver.startedCount
        XCTAssertTrue(solver.solve(taskId: UUID().uuidString, targetUrl: target))
        XCTAssertEqual(solver.startedCount, started, "no new attempt")
    }

    @MainActor
    func testAClosedCheckEndsWhatWaitedForIt() throws {
        let solver = WebViewSolverService.shared
        let failure = solver.reportFailure
        defer { solver.reportFailure = failure; solver.reset() }
        solver.reset()
        var failed: [String] = []
        solver.reportFailure = { failed.append($0) }
        let host = "\(UUID().uuidString.lowercased()).example"
        solver.offer(host: host, targetUrl: "https://\(host)/", agent: nil)
        let check = try XCTUnwrap(solver.offers.first)
        solver.open(check)
        let waiting = UUID().uuidString
        XCTAssertTrue(solver.solve(taskId: waiting, targetUrl: "https://\(host)/"))
        solver.close(check)
        XCTAssertEqual(failed, [waiting])
        solver.offer(host: host, targetUrl: "https://\(host)/", agent: nil)
        XCTAssertTrue(solver.offers.isEmpty, "just closed: not asked again at once")
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("timed out")
    }
}

private actor RecordingWebViewEngine: WebViewSessionClient {
    private(set) var results: [String: WebViewResultDto] = [:]
    func completeWebView(_ result: WebViewResultDto) async throws { results[result.commandId] = result }
    func reportWebView(_ event: WebViewEventDto) async throws {}
}
