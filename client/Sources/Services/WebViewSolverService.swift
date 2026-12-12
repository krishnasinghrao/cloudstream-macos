import Foundation
import WebKit

/// Offscreen WebKit bridge that clears anti-bot challenges on behalf of the
/// Kotlin daemon (Architecture.md §5.2).
///
/// When a scrape hits a Cloudflare Turnstile / JS challenge, the daemon parks
/// the request and the Swift client drives a real WebKit engine through it:
/// 1. An offscreen `WKWebView` loads the challenged URL with a genuine Safari
///    user agent.
/// 2. Page scripts run until the clearance cookie (`cf_clearance`) lands in the
///    shared cookie store.
/// 3. The cookies are POSTed to `/solve-callback`, completing the parked scrape.
///
/// Clearance is bound to the User-Agent that earned it, so the page is loaded
/// with the agent the engine names, a Safari one (WebKit must not claim to be
/// another browser), and the engine sends that agent with the clearance. A clearance is reused for further
/// challenges of the same site and agent while it is fresh. Like Android's
/// CloudflareKiller this never shows anything: a challenge that wants a person
/// times out and that source is simply missing. Every attempt is logged with
/// its outcome.
@MainActor
@Observable
final class WebViewSolverService: NSObject, WKNavigationDelegate {
    static let shared = WebViewSolverService()

    /// One challenge being solved, with its own offscreen page and cookie
    /// store, so attempts never see each other's cookies.
    @MainActor
    private final class Attempt {
        let id = UUID()
        let taskId: String
        let host: String
        let hostClass: String
        let targetUrl: String
        let agent: String
        let startedAt = Date()
        let deadline: Date
        let store = WKWebsiteDataStore.nonPersistent()
        var webView: WKWebView?
        var pollTask: Task<Void, Never>?

        init(taskId: String, host: String, hostClass: String, targetUrl: String, agent: String, deadline: Date) {
            (self.taskId, self.host, self.hostClass, self.targetUrl, self.agent, self.deadline) =
                (taskId, host, hostClass, targetUrl, agent, deadline)
        }
    }

    /// Up to this many challenges are solved at once, instead of one after
    /// another behind a 30 s timeout (PERF-10).
    var maxConcurrent = 3
    private var attempts: [UUID: Attempt] = [:]
    /// True while any attempt runs.
    var isSolving: Bool { !attempts.isEmpty }
    /// Whether another attempt may start now.
    var canStartAnother: Bool { attempts.count < maxConcurrent }
    /// Whether `taskId` is being solved now (the engine keeps listing it).
    func isSolving(taskId: String) -> Bool { attempts.values.contains { $0.taskId == taskId } }
    /// Attempts started (not reused clearances): a start counts the
    /// challenges it waited through (PLAY-13).
    private(set) var startedCount = 0
    /// Hosts that gave a clearance before, in this run of the app. An
    /// attempt is logged by class, never by host (PLAY-13).
    private var passedHosts: Set<String> = []
    /// An attempt at a site that has not given a clearance in this run is
    /// cut short: nearly all such attempts time out (PERF-09). The one
    /// clearance in the maintainer's log took 15 s, hence 18 s, not less.
    var firstAttemptTimeout: TimeInterval = 18
    /// A site that cleared before gets the full time.
    var knownSiteTimeout: TimeInterval = 30
    /// Tells the engine an attempt ended without a clearance, so the parked
    /// request ends now instead of waiting out the engine's own 90 s deadline
    /// and being handed back for another 30 s attempt (ENG-16). Tests replace it.
    var reportFailure: @MainActor (_ taskId: String) -> Void = { taskId in
        Task { await DaemonClient.shared.solveFailed(taskId: taskId) }
    }
    /// False while offline or just after waking from sleep: an attempt that
    /// fails then says nothing about the site (PLAY-17). Tests replace it.
    var networkTrusted: @MainActor () -> Bool = { ConnectivityMonitor.shared.isOnline && ConnectivityMonitor.shared.isSettled }
    /// Fresh clearances by "host|agent", reused instead of a new page load.
    private var clearances: [String: (cookies: String, until: Date)] = [:]

    private override init() {
        super.init()
    }

    func canSolve(targetUrl: String) -> Bool {
        guard let url = URL(string: targetUrl), url.scheme == "https",
              url.host != nil, url.user == nil, url.password == nil,
              WebContentNetworkPolicy.shared.allowsNavigation(to: url) else { return false }
        return true
    }

    @discardableResult
    func solve(taskId: String, targetUrl: String, userAgent: String? = nil, timeout: TimeInterval? = nil) -> Bool {
        guard canStartAnother, !isSolving(taskId: taskId), canSolve(targetUrl: targetUrl), let url = URL(string: targetUrl)
        else { return false }
        let host = url.host?.lowercased() ?? ""
        let agent = userAgent.flatMap { $0.isEmpty ? nil : $0 } ?? safariUserAgent
        if let reuse = clearances["\(host)|\(agent)"], reuse.until > Date() {
            DaemonLog.client("solve.reused")
            Task { try? await DaemonClient.shared.submitSolve(taskId: taskId, targetUrl: targetUrl, cookies: reuse.cookies) }
            return true
        }
        startedCount += 1
        let timeout = timeout ?? Self.attemptTimeout(host, passed: passedHosts, first: firstAttemptTimeout, known: knownSiteTimeout)
        let attempt = Attempt(taskId: taskId, host: host, hostClass: Self.hostClass(host, passed: passedHosts),
                              targetUrl: targetUrl, agent: agent, deadline: Date().addingTimeInterval(timeout))
        attempts[attempt.id] = attempt
        DaemonLog.client("solve.started", fields: ["class": attempt.hostClass])

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = attempt.store
        // The page is never in a window, so WebKit counts it as hidden and
        // slows or suspends its scripts: the challenge script then cannot
        // finish within the attempt. It runs at full speed instead.
        configuration.preferences.inactiveSchedulingPolicy = .none

        // The page loads only through the confined network (H1); the attempt
        // ends at once when that is unavailable.
        pollForClearance(attempt)
        Task { [weak self] in
            guard await WebContentNetworkPolicy.shared.prepare(configuration) else {
                self?.finish(attempt.id, outcome: "unconfined")
                return
            }
            guard let self, self.attempts[attempt.id] != nil else { return }
            let webView = WKWebView(frame: .init(x: 0, y: 0, width: 1280, height: 800), configuration: configuration)
            webView.navigationDelegate = self
            webView.customUserAgent = attempt.agent
            attempt.webView = webView
            webView.load(URLRequest(url: url))
        }
        return true
    }

    /// Polls the attempt's cookie store until a clearance cookie appears,
    /// then reports it to the daemon and tears the (offscreen) web view down.
    private func pollForClearance(_ attempt: Attempt) {
        attempt.pollTask = Task { [weak self] in
            while let self, self.attempts[attempt.id] != nil, !Task.isCancelled {
                if Date() > attempt.deadline {
                    self.finish(attempt.id, outcome: "timeout")
                    return
                }
                let cookies = await Self.clearanceCookies(for: attempt.targetUrl, in: attempt.store)
                guard self.attempts[attempt.id] != nil, !Task.isCancelled else { return }
                if let cookies, !cookies.isEmpty {
                    self.clearances["\(attempt.host)|\(attempt.agent)"] = (cookies, Date().addingTimeInterval(4 * 60))
                    do {
                        try await DaemonClient.shared.submitSolve(taskId: attempt.taskId, targetUrl: attempt.targetUrl, cookies: cookies)
                    } catch { /* The waiting daemon retains its own bounded deadline. */ }
                    self.finish(attempt.id, outcome: "cleared")
                    return
                }
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            }
        }
    }

    /// Engine generations cannot share a solve attempt or website data store.
    func reset() {
        for id in Array(attempts.keys) { finish(id, outcome: "reset") }
        clearances.removeAll()
        passedHosts.removeAll()
    }

    private func finish(_ id: UUID, outcome: String) {
        guard let attempt = attempts.removeValue(forKey: id) else { return }
        var outcome = outcome
        if outcome == "timeout" || outcome == "navigation_failed", !networkTrusted() { outcome = "offline" }
        if outcome == "cleared" { passedHosts.insert(attempt.host) }
        DaemonLog.client("solve.finished", fields: [
            "class": attempt.hostClass, "outcome": outcome,
            "seconds": String(Int(Date().timeIntervalSince(attempt.startedAt))),
        ])
        // A reset belongs to an engine generation that is gone; a clearance
        // completed the task. Anything else is a give-up the engine must hear.
        if outcome != "cleared", outcome != "reset", outcome != "withdrawn", outcome != "offline" { reportFailure(attempt.taskId) }
        attempt.pollTask?.cancel()
        attempt.pollTask = nil
        attempt.webView?.navigationDelegate = nil
        attempt.webView?.stopLoading()
        attempt.webView = nil
    }

    /// Stops attempts whose task the engine no longer lists: nobody waits for
    /// them any more (ENG-19). Only attempts started before the list was
    /// asked for, so one started from a newer list is never stopped. Not a
    /// failure: nothing is reported.
    func withdraw(notListedIn listed: Set<String>, askedAt: Date) {
        for (id, attempt) in attempts where !listed.contains(attempt.taskId) && attempt.startedAt < askedAt {
            finish(id, outcome: "withdrawn")
        }
    }

    /// The attempt whose page `webView` is.
    private func attemptID(for webView: WKWebView) -> UUID? {
        attempts.first { $0.value.webView === webView }?.key
    }

    /// How long an attempt at `host` may take (PERF-09).
    nonisolated static func attemptTimeout(_ host: String, passed: Set<String>, first: TimeInterval, known: TimeInterval) -> TimeInterval {
        passed.contains(host) ? known : first
    }

    /// "passed_before" for a host that gave a clearance before in this run, else "new".
    nonisolated static func hostClass(_ host: String, passed: Set<String>) -> String {
        passed.contains(host) ? "passed_before" : "new"
    }

    private static func clearanceCookies(for targetUrl: String, in dataStore: WKWebsiteDataStore) async -> String? {
        guard let url = URL(string: targetUrl) else { return nil }
        let host = url.host?.lowercased() ?? ""
        let store = dataStore.httpCookieStore
        let cookies = await store.allCookies()
        let chosen = cookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let matchesDomain = cookie.domain.hasPrefix(".") ? (host == domain || host.hasSuffix("." + domain)) : host == domain
            // Only root-scoped clearance can safely be reused by the daemon
            // for this origin. Never export login/session or path-limited cookies.
            return !host.isEmpty && matchesDomain && cookie.name == "cf_clearance" && cookie.path == "/" &&
                (cookie.expiresDate.map { $0 > Date() } ?? true) &&
                cookie.value.utf8.count <= 4000 && cookie.value.unicodeScalars.allSatisfy { $0.value >= 33 && $0.value <= 126 && $0 != ";" }
        }
        guard !chosen.isEmpty else { return nil }
        return chosen
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
    }

    nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                             decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        MainActor.assumeIsolated {
            let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
            // SEC-05: Offscreen challenge solver may only navigate to HTTPS or about: URLs, preventing external app handoffs,
            // and never to this Mac or the local network (H1).
            decisionHandler(["https", "about"].contains(scheme) &&
                WebContentNetworkPolicy.shared.allowsNavigation(to: navigationAction.request.url) ? .allow : .cancel)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            // Let the challenge script complete its run inside the page.
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, let id = self.attemptID(for: webView) else { return }
            self.finish(id, outcome: "navigation_failed")
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, let id = self.attemptID(for: webView) else { return }
            self.finish(id, outcome: "navigation_failed")
        }
    }

    /// Only when the engine did not say which agent to use. The engine
    /// always asks for its `SolveBridge.SOLVER_USER_AGENT`, which this matches.
    private var safariUserAgent: String {
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    }
}
