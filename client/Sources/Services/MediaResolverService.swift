import Foundation
import WebKit

/// Native JavaScript media resolution. An extension's
/// `WebViewResolver` asks the engine for a page load; the engine parks it and
/// this service runs it in an offscreen `WKWebView`:
///
/// 1. Each task gets its own non-persistent website data store, so two
///    extensions (or two tasks) never share cookies or storage.
/// 2. A document-start script in every frame reports the requests the page
///    makes (fetch, XHR, media/source/iframe `src`, and resource timing
///    entries); navigations are reported by the navigation delegate.
/// 3. Reports go to the engine, which matches the extension's patterns and
///    answers `stop` at the intercept match. The page's script result and the
///    cookies of the hosts it used are returned on completion.
///
/// WebKit does not expose every request to page scripts or delegates; what is
/// not observed is not reported, and the extension sees no match rather than
/// a fabricated one.
@MainActor
final class MediaResolverService {
    static let shared = MediaResolverService()
    static let maxConcurrent = 2

    private var sessions: [String: Session] = [:]

    private init() {}

    var activeTaskIds: Set<String> { Set(sessions.keys) }

    func start(_ task: MediaPendingDto, client: MediaResolveClient = DaemonClient.shared) {
        guard sessions[task.taskId] == nil else { return }
        guard task.timeoutMs > 0,
              let url = URL(string: task.url), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil,
              WebContentNetworkPolicy.shared.allowsNavigation(to: url) else {
            Task {
                try? await client.completeMedia(MediaCompleteRequestDto(
                    taskId: task.taskId, scriptResult: nil, cookies: [:], userAgent: nil, pageUrl: nil))
            }
            return
        }
        guard sessions.count < Self.maxConcurrent else { return }
        let session = Session(task: task, url: url, client: client) { [weak self] id in self?.sessions[id] = nil }
        sessions[task.taskId] = session
        session.begin()
    }

    /// Engine generations cannot share page sessions.
    func reset() {
        sessions.values.forEach { $0.cancel() }
        sessions.removeAll()
    }

    /// One page load. Owned by the service until it finishes.
    @MainActor
    final class Session: NSObject, WKNavigationDelegate {
        private let task: MediaPendingDto
        private let url: URL
        private let client: MediaResolveClient
        private let onFinish: (String) -> Void
        private let store = WKWebsiteDataStore.nonPersistent()
        private var webView: WKWebView?
        private var buffer: [MediaObservedRequestDto] = []
        private var requests = PageRequests()
        private var scriptResult: String?
        private var pageCommitted = false
        private var pageFinished = false
        private var flushTask: Task<Void, Never>?
        private var deadlineTask: Task<Void, Never>?
        private var finished = false
        private var lastReport = ContinuousClock.now
        /// How often a page with nothing new asks whether the engine still
        /// wants it: one dropped there must not keep its slot here.
        static let idleReportInterval: Duration = .seconds(2)

        init(task: MediaPendingDto, url: URL, client: MediaResolveClient, onFinish: @escaping (String) -> Void) {
            self.task = task
            self.url = url
            self.client = client
            self.onFinish = onFinish
        }

        /// When to stop waiting and report what the page did. The engine
        /// gives up at `timeoutMs` (what is left of its wait), so the report
        /// (a last flush, the cookies, one request) must leave in time to
        /// arrive before it: 2 s early, or half the time when less is left.
        static func completionDeadline(timeoutMs: Int64) -> Duration {
            let left = Duration.milliseconds(timeoutMs)
            return max(min(left / 2, .seconds(1)), left - .seconds(2))
        }

        func begin() {
            let deadline = Self.completionDeadline(timeoutMs: task.timeoutMs)
            deadlineTask = Task { [weak self] in
                try? await Task.sleep(for: deadline)
                guard let self, !Task.isCancelled else { return }
                await self.complete()
            }
            Task { [weak self] in await self?.load() }
        }

        /// The page loads only once its network is confined; otherwise
        /// the engine hears at once that nothing was found.
        private func load() async {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = store
            configuration.mediaTypesRequiringUserActionForPlayback = []
            guard await WebContentNetworkPolicy.shared.prepare(configuration) else {
                await complete()
                return
            }
            guard !finished else { return }
            let handler = MessageHandler { [weak self] url, method in self?.observe(url, method: method) }
            configuration.userContentController.add(handler, name: MessageHandler.name)
            configuration.userContentController.addUserScript(WKUserScript(
                source: Self.captureScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            let webView = WKWebView(frame: .init(x: 0, y: 0, width: 1280, height: 800), configuration: configuration)
            webView.navigationDelegate = self
            webView.customUserAgent = task.userAgent ?? Self.safariUserAgent
            self.webView = webView

            var request = URLRequest(url: url)
            request.httpMethod = task.method == "POST" ? "POST" : "GET"
            if request.httpMethod == "POST" { request.httpBody = Data() }
            for (name, value) in task.headers { request.setValue(value, forHTTPHeaderField: name) }
            webView.load(request)

            flushTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard let self, !self.finished else { return }
                    await self.flush()
                }
            }
        }

        private func observe(_ raw: String, method: String) {
            guard !finished, requests.insert(raw) else { return }
            buffer.append(MediaObservedRequestDto(url: raw, method: method))
        }

        private func flush() async {
            guard !finished, !buffer.isEmpty || ContinuousClock.now - lastReport >= Self.idleReportInterval else { return }
            let batch = buffer
            buffer.removeAll()
            lastReport = .now
            // Android runs the script at each request the page makes.
            if !batch.isEmpty, pageCommitted, !hasScriptResult { runScript() }
            guard let response = try? await client.observeMedia(taskId: task.taskId, requests: batch) else { return }
            if !response.known { cancel() } else if response.stop {
                // The engine has its match; what came since is not needed.
                buffer.removeAll()
                await complete()
            }
        }

        /// Reports remaining requests, the script result and cookies, then tears down.
        private func complete() async {
            guard !finished else { return }
            if !buffer.isEmpty { await flush() }
            guard !finished else { return }
            finished = true
            let cookies = await PageRequests.cookieHeaders(in: store, hosts: requests.hosts + [url.host?.lowercased()].compactMap { $0 })
            let pageUrl = webView?.url?.absoluteString
            let userAgent = webView?.customUserAgent
            try? await client.completeMedia(MediaCompleteRequestDto(
                taskId: task.taskId, scriptResult: scriptResult, cookies: cookies, userAgent: userAgent, pageUrl: pageUrl))
            tearDown()
        }

        func cancel() {
            guard !finished else { return }
            finished = true
            tearDown()
        }

        private func tearDown() {
            flushTask?.cancel()
            deadlineTask?.cancel()
            webView?.stopLoading()
            webView?.navigationDelegate = nil
            webView?.configuration.userContentController.removeAllScriptMessageHandlers()
            webView = nil
            onFinish(task.taskId)
        }

        private var hasScriptResult: Bool { ![nil, "null", "\"\""].contains(scriptResult) }

        /// Runs the extension's script and keeps the first answer that says
        /// something: before the page is complete, nothing found means "not yet".
        private func runScript() {
            guard let script = task.script, !finished, let webView else { return }
            webView.evaluateJavaScript(script) { [weak self] value, error in
                MainActor.assumeIsolated {
                    guard let self, !self.finished else { return }
                    // Android hands scriptCallback the JSON encoding of the value.
                    let result = error == nil ? Self.jsonValue(value) : "null"
                    let saysSomething = result != "null" && result != "\"\""
                    if saysSomething || (self.pageFinished && self.scriptResult == nil) { self.scriptResult = result }
                }
            }
        }

        // MARK: Navigation

        nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            MainActor.assumeIsolated {
                let url = navigationAction.request.url
                let method = navigationAction.request.httpMethod ?? "GET"
                let scheme = url?.scheme?.lowercased() ?? ""
                if let url { self.observe(url.absoluteString, method: method) }
                // Pages may not hand off to other apps or local files, nor
                // navigate to this Mac or the local network.
                decisionHandler(["http", "https", "about", "blob", "data"].contains(scheme) &&
                    WebContentNetworkPolicy.shared.allowsNavigation(to: url) ? .allow : .cancel)
            }
        }

        nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            MainActor.assumeIsolated { self.pageCommitted = true }
        }

        nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            MainActor.assumeIsolated {
                // The complete page's own answer counts, also over an earlier one.
                guard !self.pageFinished || !self.hasScriptResult else { return }
                self.pageFinished = true
                self.runScript()
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {}
        nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {}

        static func jsonValue(_ value: Any?) -> String {
            guard let value, !(value is NSNull) else { return "null" }
            if let string = value as? String {
                let data = try? JSONSerialization.data(withJSONObject: [string], options: [.fragmentsAllowed])
                return data.flatMap { String(data: $0, encoding: .utf8) }.map { String($0.dropFirst().dropLast()) } ?? "null"
            }
            if let number = value as? NSNumber { return CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue }
            if JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value) {
                return String(data: data, encoding: .utf8) ?? "null"
            }
            return "null"
        }

        static let safariUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"

        /// Reports requests made by page scripts and media elements, in every frame.
        static let captureScript = """
        (() => {
          if (window.__csCapture) return; window.__csCapture = true;
          const report = (u, m) => {
            try {
              if (!u) return;
              const href = new URL(String(u), document.baseURI).href;
              window.webkit.messageHandlers.\(MessageHandler.name).postMessage({ u: href, m: String(m || 'GET').toUpperCase() });
            } catch (e) {}
          };
          const fetch0 = window.fetch;
          if (fetch0) window.fetch = function (input, init) {
            try { report(typeof input === 'string' ? input : (input && input.url) || input, (init && init.method) || (input && input.method)); } catch (e) {}
            return fetch0.apply(this, arguments);
          };
          const open0 = XMLHttpRequest.prototype.open;
          XMLHttpRequest.prototype.open = function (method, url) { report(url, method); return open0.apply(this, arguments); };
          for (const proto of [HTMLMediaElement.prototype, HTMLSourceElement.prototype, HTMLIFrameElement.prototype]) {
            const d = Object.getOwnPropertyDescriptor(proto, 'src');
            if (d && d.set) Object.defineProperty(proto, 'src', { configurable: true, enumerable: d.enumerable, get: d.get,
              set(v) { report(v); return d.set.call(this, v); } });
          }
          const setAttribute0 = Element.prototype.setAttribute;
          Element.prototype.setAttribute = function (name, value) {
            if (String(name).toLowerCase() === 'src' && (this instanceof HTMLMediaElement || this instanceof HTMLSourceElement || this instanceof HTMLIFrameElement)) report(value);
            return setAttribute0.apply(this, arguments);
          };
          try { new PerformanceObserver(list => list.getEntries().forEach(e => report(e.name))).observe({ type: 'resource', buffered: true }); } catch (e) {}
        })();
        """
    }

    /// The different web addresses one page asked for, and their hosts.
    struct PageRequests {
        static let limit = 5_000
        private var seen = Set<String>()
        private(set) var hosts: [String] = []

        /// Whether `raw` is a web address not seen before and there is room for it.
        mutating func insert(_ raw: String) -> Bool {
            guard seen.count < Self.limit, raw.utf8.count <= 8_192, let url = URL(string: raw),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""), seen.insert(raw).inserted else { return false }
            if let host = url.host?.lowercased(), !hosts.contains(host) { hosts.append(host) }
            return true
        }

        /// The cookies in `store` as a `Cookie` header for each of the last 16 `hosts`.
        @MainActor
        static func cookieHeaders(in store: WKWebsiteDataStore, hosts: [String]) async -> [String: String] {
            let all = await store.httpCookieStore.allCookies()
            var result: [String: String] = [:]
            for host in hosts.suffix(16) {
                let matching = all.filter { cookie in
                    let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    let hostMatches = cookie.domain.hasPrefix(".") ? (host == domain || host.hasSuffix("." + domain)) : host == domain
                    return hostMatches && (cookie.expiresDate.map { $0 > Date() } ?? true) &&
                        cookie.value.unicodeScalars.allSatisfy { $0.value >= 33 && $0.value <= 126 && $0 != ";" }
                }
                let header = matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                if !header.isEmpty, header.utf8.count <= 8000 { result[host] = header }
            }
            return result
        }
    }

    /// Separate object: a user content controller retains its handlers.
    final class MessageHandler: NSObject, WKScriptMessageHandler {
        static let name = "csObserve"
        private let onRequest: @MainActor (String, String) -> Void

        init(onRequest: @escaping @MainActor (String, String) -> Void) { self.onRequest = onRequest }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let url = body["u"] as? String else { return }
            let method = (body["m"] as? String).map { String($0.prefix(7)) } ?? "GET"
            MainActor.assumeIsolated { onRequest(url, method) }
        }
    }
}
