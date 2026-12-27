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
/// with the agent the engine names (its `SolveBridge.SOLVER_USER_AGENT`, a
/// Safari one: WebKit must not claim to be another browser), and the engine
/// sends that agent with the clearance. A clearance is reused for further
/// challenges of the same site and agent while it is fresh. Requests to one
/// site share one attempt, whichever extensions they come from. An attempt
/// itself never shows anything. A page that still shows the site's check late
/// in an attempt wants a person: the app then offers it (`offers`, shown by
/// `SiteCheckBanner`), and the person answers it in a visible page. Nothing
/// answers a check for them. Every attempt is logged with its outcome.
@MainActor
@Observable
final class WebViewSolverService: NSObject, WKNavigationDelegate {
    static let shared = WebViewSolverService()

    /// What the site answered the page's own request with.
    enum Page: String {
        /// Nothing yet: still connecting, or the site doesn't answer.
        case none
        /// The site says that this page is its check.
        case check
        /// Refused by the network that runs such checks, without saying that this is one.
        case refused
        /// An ordinary page: there is no check to pass here.
        case ordinary

        /// `cf-mitigated: challenge` marks every page that is a check.
        init(status: Int, headers: [AnyHashable: Any]) {
            func header(_ name: String) -> String {
                headers.first { ($0.key as? String)?.caseInsensitiveCompare(name) == .orderedSame }.map { "\($0.value)".lowercased() } ?? ""
            }
            if header("cf-mitigated").contains("challenge") { self = .check }
            else if status == 403 || status == 503 || status == 429 { self = .refused }
            else { self = .ordinary }
        }
    }

    /// One site being solved, with its own offscreen page and cookie store,
    /// so attempts never see each other's cookies.
    @MainActor
    private final class Attempt {
        let id = UUID()
        /// The engine's tasks that wait for this site, with when each joined;
        /// empty once nobody waits any more.
        var tasks: [String: (targetUrl: String, joinedAt: Date)]
        let host: String
        let hostClass: String
        let targetUrl: String
        /// The engine's agent; nil leaves WebKit's own.
        let agent: String?
        let startedAt = Date()
        let deadline: Date
        var page = Page.none
        /// When the site answered with `page`.
        var answeredAt: Date?
        let store = WKWebsiteDataStore.nonPersistent()
        var webView: WKWebView?
        var pollTask: Task<Void, Never>?

        init(taskId: String, host: String, hostClass: String, targetUrl: String, agent: String?, deadline: Date) {
            tasks = [taskId: (targetUrl, Date())]
            (self.host, self.hostClass, self.targetUrl, self.agent, self.deadline) = (host, hostClass, targetUrl, agent, deadline)
        }
    }

    /// Up to this many challenges are solved at once, instead of one after
    /// another behind a 30 s timeout.
    var maxConcurrent = 3
    private var attempts: [UUID: Attempt] = [:]
    /// True while any attempt runs.
    var isSolving: Bool { !attempts.isEmpty }
    /// Web pages this service has loaded now.
    var pageCount: Int { attempts.count + (openCheck == nil ? 0 : 1) }
    /// Whether another attempt may start now. One that nobody waits for gives way.
    var canStartAnother: Bool { attempts.values.count(where: { !$0.tasks.isEmpty }) < maxConcurrent }
    /// Whether `taskId` is being solved now (the engine keeps listing it).
    func isSolving(taskId: String) -> Bool {
        attempts.values.contains { $0.tasks[taskId] != nil } || openCheck?.tasks[taskId] != nil
    }
    /// Attempts started (not reused clearances): a start counts the
    /// challenges it waited through.
    private(set) var startedCount = 0
    /// Hosts that gave a clearance before, in this run of the app. An
    /// attempt is logged by class, never by host.
    private var passedHosts: Set<String> = []
    /// An attempt at a site that has not given a clearance in this run is
    /// cut short: nearly all such attempts time out. The one
    /// clearance in the maintainer's log took 15 s, hence 18 s, not less.
    var firstAttemptTimeout: TimeInterval = 18
    /// A site that cleared before gets the full time.
    var knownSiteTimeout: TimeInterval = 30
    /// An attempt whose tasks were all withdrawn goes on until it is this old:
    /// each letter typed replaces the search and withdraws its tasks, and the
    /// next search asks the same site, which then joins this attempt instead
    /// of beginning at zero. In the maintainer's December log 80 of 191
    /// attempts ended withdrawn, 29 of them after 2 s, while all 20 that
    /// cleared did so within 10 s.
    var unwaitedTimeout: TimeInterval = 10
    /// An ordinary page gives its clearance this soon after loading or not at all.
    var ordinaryPageGrace: TimeInterval = 5
    /// A check still standing after this long wants a person.
    var offerAfter: TimeInterval = 12
    /// Tells the engine an attempt ended without a clearance, so the parked
    /// request ends now instead of waiting out the engine's own 90 s deadline
    /// and being handed back for another 30 s attempt. Tests replace it.
    var reportFailure: @MainActor (_ taskId: String) -> Void = { taskId in
        Task { await DaemonClient.shared.solveFailed(taskId: taskId) }
    }
    /// False while offline or just after waking from sleep: an attempt that
    /// fails then says nothing about the site. Tests replace it.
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
        guard !isSolving(taskId: taskId), canSolve(targetUrl: targetUrl), let url = URL(string: targetUrl) else { return false }
        let host = url.host?.lowercased() ?? ""
        let agent = userAgent.flatMap { $0.isEmpty ? nil : $0 }
        if let reuse = clearances["\(host)|\(agent ?? "")"], reuse.until > Date() {
            DaemonLog.client("solve.reused")
            deliver(taskId, targetUrl, reuse.cookies)
            return true
        }
        if let check = openCheck, check.host == host, check.agent == agent {
            check.tasks[taskId] = (targetUrl, Date())
            return true
        }
        if let running = attempts.values.first(where: { $0.host == host && $0.agent == agent }) {
            running.tasks[taskId] = (targetUrl, Date())
            DaemonLog.client("solve.joined", fields: ["tasks": "\(running.tasks.count)"])
            return true
        }
        guard canStartAnother else { return false }
        if attempts.count >= maxConcurrent,
           let unwaited = attempts.values.filter({ $0.tasks.isEmpty }).min(by: { $0.startedAt < $1.startedAt }) {
            finish(unwaited.id, outcome: "withdrawn")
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

        // The page loads only through the confined network; the attempt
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
                if attempt.tasks.isEmpty, Date().timeIntervalSince(attempt.startedAt) > self.unwaitedTimeout {
                    self.finish(attempt.id, outcome: "withdrawn")
                    return
                }
                let cookies = await Self.clearanceCookies(for: attempt.targetUrl, in: attempt.store)
                guard self.attempts[attempt.id] != nil, !Task.isCancelled else { return }
                if let cookies {
                    self.keepClearance(cookies.header, host: attempt.host, agent: attempt.agent, until: Date().addingTimeInterval(4 * 60))
                    for (taskId, task) in attempt.tasks { self.deliver(taskId, task.targetUrl, cookies.header) }
                    self.finish(attempt.id, outcome: "cleared")
                    return
                }
                if attempt.page == .ordinary, let answered = attempt.answeredAt, Date().timeIntervalSince(answered) > self.ordinaryPageGrace {
                    self.finish(attempt.id, outcome: "no_check")
                    return
                }
                if attempt.page == .check, !attempt.tasks.isEmpty, Date().timeIntervalSince(attempt.startedAt) > self.offerAfter {
                    self.offer(host: attempt.host, targetUrl: attempt.targetUrl, agent: attempt.agent)
                }
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            }
        }
    }

    private func deliver(_ taskId: String, _ targetUrl: String, _ cookies: String) {
        // The waiting engine keeps its own bounded deadline.
        Task { try? await DaemonClient.shared.submitSolve(taskId: taskId, targetUrl: targetUrl, cookies: cookies) }
    }

    /// Engine generations cannot share a solve attempt or website data store.
    func reset() {
        for id in Array(attempts.keys) { finish(id, outcome: "reset") }
        openCheck?.tasks.removeAll()
        if let openCheck { close(openCheck) }
        offers.removeAll()
        clearances.removeAll()
        passedHosts.removeAll()
    }

    private func finish(_ id: UUID, outcome: String) {
        guard let attempt = attempts.removeValue(forKey: id) else { return }
        var outcome = outcome
        if outcome == "timeout" || outcome == "navigation_failed", !networkTrusted() { outcome = "offline" }
        if outcome == "cleared" {
            passedHosts.insert(attempt.host)
            offers.removeAll { $0.host == attempt.host }
        }
        DaemonLog.client("solve.finished", fields: [
            "class": attempt.hostClass, "outcome": outcome,
            "seconds": String(Int(Date().timeIntervalSince(attempt.startedAt))),
            // Why it ended so: what the site showed, and how many requests waited.
            "page": attempt.page.rawValue, "tasks": String(attempt.tasks.count),
        ])
        // A reset belongs to an engine generation that is gone; a clearance
        // completed the task. Anything else is a give-up the engine must hear.
        if outcome != "cleared", outcome != "reset", outcome != "withdrawn", outcome != "offline" {
            for taskId in attempt.tasks.keys { reportFailure(taskId) }
        }
        attempt.pollTask?.cancel()
        attempt.pollTask = nil
        attempt.webView?.navigationDelegate = nil
        attempt.webView?.stopLoading()
        attempt.webView = nil
    }

    /// Forgets tasks the engine no longer lists: nobody waits for them any
    /// more. Only ones taken on before the list was asked for, so one from a
    /// newer list is never dropped. Not a failure: nothing is reported. The
    /// attempt itself goes on for a moment (`unwaitedTimeout`).
    func withdraw(notListedIn listed: Set<String>, askedAt: Date) {
        func gone(_ taskId: String, _ joinedAt: Date) -> Bool { !listed.contains(taskId) && joinedAt < askedAt }
        for attempt in attempts.values { attempt.tasks = attempt.tasks.filter { !gone($0.key, $0.value.joinedAt) } }
        if let openCheck { openCheck.tasks = openCheck.tasks.filter { !gone($0.key, $0.value.joinedAt) } }
    }

    // MARK: - Checks that need a person

    /// A site's check that only a person can answer.
    @MainActor
    @Observable
    final class SiteCheck: Identifiable {
        nonisolated let id = UUID()
        let host: String
        let targetUrl: String
        let agent: String?
        /// The page to show, once it may load.
        fileprivate(set) var webView: WKWebView?
        /// The page can't be shown (no confined network).
        fileprivate(set) var unavailable = false
        /// The site let the person through.
        fileprivate(set) var passed = false
        @ObservationIgnored fileprivate var tasks: [String: (targetUrl: String, joinedAt: Date)] = [:]
        @ObservationIgnored fileprivate var pollTask: Task<Void, Never>?

        fileprivate init(host: String, targetUrl: String, agent: String?) {
            (self.host, self.targetUrl, self.agent) = (host, targetUrl, agent)
        }
    }

    /// Checks offered to the person, oldest first; one per site.
    private(set) var offers: [SiteCheck] = []
    /// The one being answered in a visible page.
    private(set) var openCheck: SiteCheck?
    /// Sites not to offer again before the date.
    @ObservationIgnored private var quietUntil: [String: Date] = [:]
    /// An offer nobody takes up goes away after this long.
    var offerLifetime: TimeInterval = 60
    /// Tells the engine that a site's check was passed, so that it asks the site again. Tests replace it.
    var reportPassed: @MainActor (_ targetUrl: String) -> Void = { targetUrl in
        Task { await DaemonClient.shared.siteCheckPassed(targetUrl: targetUrl) }
    }

    func offer(host: String, targetUrl: String, agent: String?) {
        guard openCheck?.host != host, !offers.contains(where: { $0.host == host }), quietUntil[host].map({ $0 <= Date() }) ?? true
        else { return }
        let check = SiteCheck(host: host, targetUrl: targetUrl, agent: agent)
        offers.append(check)
        DaemonLog.client("solve.offered")
        Task { [weak self, lifetime = offerLifetime] in
            try? await Task.sleep(for: .seconds(lifetime))
            self?.drop(check, quietFor: 30 * 60, outcome: "ignored")
        }
    }

    /// The person doesn't want to answer `check`: that site isn't offered again until the app is restarted.
    func decline(_ check: SiteCheck) { drop(check, quietFor: .infinity, outcome: "declined") }

    private func drop(_ check: SiteCheck, quietFor: TimeInterval, outcome: String) {
        guard let index = offers.firstIndex(where: { $0.id == check.id }) else { return }
        offers.remove(at: index)
        quietUntil[check.host] = quietFor.isFinite ? Date().addingTimeInterval(quietFor) : .distantFuture
        DaemonLog.client("solve.offer_ended", fields: ["outcome": outcome])
    }

    /// Loads `check` in a page to show, and watches for its clearance. The
    /// attempt still running for that site ends; what waits for it now waits
    /// for the person.
    func open(_ check: SiteCheck) {
        guard openCheck == nil, let url = URL(string: check.targetUrl), canSolve(targetUrl: check.targetUrl) else { return }
        offers.removeAll { $0.id == check.id }
        openCheck = check
        if let running = attempts.values.first(where: { $0.host == check.host && $0.agent == check.agent }) {
            check.tasks = running.tasks
            running.tasks.removeAll()
            finish(running.id, outcome: "handed_over")
        }
        let configuration = WKWebViewConfiguration()
        let store = WKWebsiteDataStore.nonPersistent()
        configuration.websiteDataStore = store
        check.pollTask = Task { [weak self] in
            guard await WebContentNetworkPolicy.shared.prepare(configuration) else { check.unavailable = true; return }
            guard let self, self.openCheck?.id == check.id else { return }
            let webView = WKWebView(frame: .init(x: 0, y: 0, width: 720, height: 520), configuration: configuration)
            webView.navigationDelegate = self
            webView.customUserAgent = check.agent
            check.webView = webView
            webView.load(URLRequest(url: url))
            while self.openCheck?.id == check.id, !Task.isCancelled {
                if let cookies = await Self.clearanceCookies(for: check.targetUrl, in: store), self.openCheck?.id == check.id {
                    self.pass(check, cookies: cookies)
                    return
                }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }

    /// The person passed: everything waiting for the site goes on, and the
    /// clearance is kept longer than one a page earned by itself, so that
    /// nobody is asked again for every title.
    func pass(_ check: SiteCheck, cookies: (header: String, expires: Date?)) {
        check.passed = true
        passedHosts.insert(check.host)
        let longest = Date().addingTimeInterval(30 * 60)
        keepClearance(cookies.header, host: check.host, agent: check.agent, until: min(cookies.expires ?? longest, longest))
        for (taskId, task) in check.tasks { deliver(taskId, task.targetUrl, cookies.header) }
        check.tasks.removeAll()
        reportPassed(check.targetUrl)
        close(check)
    }

    /// The visible page is gone, answered or not. What still waited for it ends as unsolved.
    func close(_ check: SiteCheck) {
        guard openCheck?.id == check.id else { return }
        openCheck = nil
        DaemonLog.client("solve.offer_ended", fields: ["outcome": check.passed ? "passed" : "closed"])
        if !check.passed { quietUntil[check.host] = Date().addingTimeInterval(5 * 60) }
        for taskId in check.tasks.keys { reportFailure(taskId) }
        check.tasks.removeAll()
        check.pollTask?.cancel()
        check.webView?.navigationDelegate = nil
        check.webView?.stopLoading()
        check.webView = nil
    }

    private func keepClearance(_ cookies: String, host: String, agent: String?, until: Date) {
        clearances["\(host)|\(agent ?? "")"] = (cookies, until)
    }

    /// The attempt whose page `webView` is.
    private func attemptID(for webView: WKWebView) -> UUID? {
        attempts.first { $0.value.webView === webView }?.key
    }

    /// How long an attempt at `host` may take.
    nonisolated static func attemptTimeout(_ host: String, passed: Set<String>, first: TimeInterval, known: TimeInterval) -> TimeInterval {
        passed.contains(host) ? known : first
    }

    /// "passed_before" for a host that gave a clearance before in this run, else "new".
    nonisolated static func hostClass(_ host: String, passed: Set<String>) -> String {
        passed.contains(host) ? "passed_before" : "new"
    }

    /// The site's clearance as a Cookie header, with when it ends; nil while there is none.
    private static func clearanceCookies(for targetUrl: String, in dataStore: WKWebsiteDataStore) async
        -> (header: String, expires: Date?)? {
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
        return (chosen.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), chosen.compactMap(\.expiresDate).min())
    }

    nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                             decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        MainActor.assumeIsolated {
            let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
            // A shown check is there to be answered, not to browse from, and
            // the page says whose it is: a redirect can't put another site there.
            if let check = self.openCheck, webView === check.webView,
               navigationAction.navigationType == .linkActivated
                || navigationAction.targetFrame?.isMainFrame != false && !Self.belongs(navigationAction.request.url, to: check.host) {
                decisionHandler(.cancel)
                return
            }
            // SEC-05: Offscreen challenge solver may only navigate to HTTPS or about: URLs, preventing external app handoffs,
            // and never to this Mac or the local network.
            decisionHandler(["https", "about"].contains(scheme) &&
                WebContentNetworkPolicy.shared.allowsNavigation(to: navigationAction.request.url) ? .allow : .cancel)
        }
    }

    /// The site itself, or with or without its "www": a clearance is good for no other.
    nonisolated static func belongs(_ url: URL?, to host: String) -> Bool {
        guard let url else { return false }
        if url.scheme?.lowercased() == "about" { return true }
        guard let other = url.host?.lowercased(), !other.isEmpty else { return false }
        return other == host || other.hasSuffix("." + host) || host.hasSuffix("." + other)
    }

    /// What the site shows decides how the attempt goes on.
    nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                             decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        MainActor.assumeIsolated {
            if navigationResponse.isForMainFrame, let response = navigationResponse.response as? HTTPURLResponse,
               let attempt = self.attemptID(for: webView).flatMap({ self.attempts[$0] }) {
                attempt.page = Page(status: response.statusCode, headers: response.allHeaderFields)
                attempt.answeredAt = Date()
            }
            decisionHandler(navigationResponse.canShowMIMEType ? .allow : .cancel)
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
            guard let self, let webView else { return }
            // Without a first page the sheet would stay empty.
            if let check = self.openCheck, webView === check.webView, webView.backForwardList.currentItem == nil { check.unavailable = true }
            guard let id = self.attemptID(for: webView) else { return }
            self.finish(id, outcome: "navigation_failed")
        }
    }
}
