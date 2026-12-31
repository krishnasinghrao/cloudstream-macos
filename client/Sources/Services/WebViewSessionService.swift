import Foundation
import WebKit

/// Extension-created WebViews. An extension that builds an
/// `android.webkit.WebView` — typically hidden, as a JavaScript engine for
/// decrypting sources — gets a handle in its worker; the engine forwards its
/// operations here, and each session is an offscreen `WKWebView`:
///
/// * one view per session, with its own non-persistent website data store, so
///   sessions and extensions never share cookies or storage;
/// * `load` opens a web URL or an HTML page (with an optional web base URL);
///   only web navigations are allowed;
/// * `eval` runs a script in the page's global scope and returns the
///   JSON-encoded value, as Android's `evaluateJavascript` reports it;
/// * the names the extension registered with `addJavascriptInterface` exist in
///   the page as objects whose methods report their calls to the engine, which
///   invokes only `@JavascriptInterface` methods. Android returns values from
///   such calls synchronously; WebKit cannot, so they return `undefined`;
/// * the addresses the page asks for and, with `finished`, its cookies are
///   reported, for an extension that waits for a video address or a passed check.
///
/// Nothing is shown. The engine bounds sessions, sizes and lifetimes.
@MainActor
final class WebViewSessionService {
    static let shared = WebViewSessionService()
    /// Matches the engine's own limit; a further session is refused.
    static let maxSessions = 16

    private var sessions: [String: Session] = [:]

    var sessionCount: Int { sessions.count }

    func handle(_ command: WebViewCommandDto, client: WebViewSessionClient = DaemonClient.shared) {
        switch command.op {
        case "load":
            let session: Session
            if let existing = sessions[command.session] {
                session = existing
            } else {
                guard sessions.count < Self.maxSessions else {
                    return reply(client, WebViewResultDto(commandId: command.commandId, error: "Too many WebView sessions"))
                }
                session = Session(id: command.session, client: client)
                sessions[command.session] = session
            }
            reply(client, WebViewResultDto(commandId: command.commandId, error: session.load(command)))
        case "eval":
            guard let session = sessions[command.session], let script = command.script else {
                return reply(client, WebViewResultDto(commandId: command.commandId, error: "Unknown WebView session"))
            }
            Task {
                let outcome = await session.evaluate(script)
                reply(client, WebViewResultDto(commandId: command.commandId, result: outcome.result, error: outcome.error))
            }
        case "destroy":
            // No answer: the engine forgets the command when it hands it out.
            sessions.removeValue(forKey: command.session)?.close()
        default:
            reply(client, WebViewResultDto(commandId: command.commandId, error: "Unknown WebView operation"))
        }
    }

    /// Engine generations cannot share sessions.
    func reset() {
        sessions.values.forEach { $0.close() }
        sessions.removeAll()
    }

    private func reply(_ client: WebViewSessionClient, _ result: WebViewResultDto) {
        Task.detached { try? await client.completeWebView(result) }
    }

    @MainActor
    final class Session: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        static let messageHandler = "csInterface"
        let id: String
        private let client: WebViewSessionClient
        private var webView: WKWebView?
        /// Builds the view once its network is confined; nil when it may not exist.
        private var preparation: Task<Bool, Never>?
        /// The last queued page operation: an `eval` runs after the `load` before it.
        private var tail: Task<Void, Never>?
        private var closed = false
        private var requests = MediaResolverService.PageRequests()
        /// Events on their way to the engine, sent one after the other so that
        /// they arrive in the order the page made them.
        private var queue: [WebViewEventPayload] = []
        private var queuedText = 0
        private var queuedCalls = 0
        private var sender: Task<Void, Never>?
        private var droppedSome = false

        /// The engine's own limits for a page's calls.
        static let maxQueuedCalls = 256
        static let maxArgument = 256 * 1_024
        static let maxQueuedText = 4 * 1_024 * 1_024

        init(id: String, client: WebViewSessionClient) {
            self.id = id
            self.client = client
        }

        /// Returns an error message, or nil when the load was accepted. The
        /// page itself loads once the view's network is confined.
        func load(_ command: WebViewCommandDto) -> String? {
            let base: URL?
            if let raw = command.baseUrl {
                // The base URL is the page's origin: same-origin requests go there.
                guard let url = URL(string: raw).flatMap(Self.web), WebContentNetworkPolicy.shared.allowsNavigation(to: url) else {
                    return "WebView base URL must be a public web address"
                }
                base = url
            } else { base = nil }
            let target: URL?
            if command.html == nil {
                guard let url = command.url.flatMap(URL.init(string:)).flatMap(Self.web) else { return "WebView load needs a web URL" }
                guard WebContentNetworkPolicy.shared.allowsNavigation(to: url) else { return "WebView URL must be a public web address" }
                target = url
            } else { target = nil }
            enqueue { [weak self] in
                guard let self else { return }
                guard let view = await self.view() else {
                    return self.report(WebViewEventPayload(kind: "finished", url: (target ?? base)?.absoluteString))
                }
                self.requests = MediaResolverService.PageRequests()
                self.install(interfaces: command.interfaces, in: view)
                if let agent = command.userAgent, !agent.isEmpty { view.customUserAgent = agent }
                if let html = command.html { view.loadHTMLString(html, baseURL: base) }
                else if let target {
                    var request = URLRequest(url: target)
                    for (name, value) in command.headers { request.setValue(value, forHTTPHeaderField: name) }
                    view.load(request)
                }
            }
            return nil
        }

        private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
            let previous = tail
            tail = Task { @MainActor in
                _ = await previous?.value
                await operation()
            }
        }

        /// The view, created on first use once ``WebContentNetworkPolicy`` confined it.
        private func view() async -> WKWebView? {
            if let webView { return webView }
            if preparation == nil {
                let configuration = WKWebViewConfiguration()
                configuration.websiteDataStore = .nonPersistent()
                configuration.mediaTypesRequiringUserActionForPlayback = .all
                preparation = Task { @MainActor [weak self] in
                    guard await WebContentNetworkPolicy.shared.prepare(configuration), let self, !self.closed else { return false }
                    self.makeView(configuration)
                    return true
                }
            }
            guard await preparation?.value == true else { return nil }
            return webView
        }

        func evaluate(_ script: String) async -> (result: String?, error: String?) {
            // After every operation queued before it (the load it belongs to).
            _ = await tail?.value
            guard !closed, let webView else { return (nil, "The page is not loaded") }
            // Global scope (indirect eval) and the completion value of the
            // script, JSON-encoded; a throwing script yields null, as on Android.
            guard let literal = String(data: (try? JSONEncoder().encode(script)) ?? Data(), encoding: .utf8) else { return (nil, "Invalid script") }
            let wrapped = """
            (function () { try { var v = (0, eval)(\(literal)); var s = JSON.stringify(v === undefined ? null : v); return s === undefined ? "null" : s; } catch (e) { return "null"; } })()
            """
            do {
                let value = try await webView.evaluateJavaScript(wrapped)
                return ((value as? String) ?? "null", nil)
            } catch {
                return ("null", nil)
            }
        }

        func close() {
            closed = true
            tail?.cancel()
            sender?.cancel()
            queue.removeAll()
            webView?.navigationDelegate = nil
            webView?.stopLoading()
            webView?.configuration.userContentController.removeAllScriptMessageHandlers()
            webView = nil
        }

        private func makeView(_ configuration: WKWebViewConfiguration) {
            configuration.userContentController.add(WeakMessageHandler(self), name: Self.messageHandler)
            configuration.userContentController.add(MediaResolverService.MessageHandler { [weak self] url, method in
                self?.observe(url, method: method)
            }, name: MediaResolverService.MessageHandler.name)
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: configuration)
            view.navigationDelegate = self
            webView = view
        }

        /// The script that reports the page's requests, and one object per
        /// registered name, whose method calls are reported.
        private func install(interfaces: [String], in view: WKWebView) {
            let controller = view.configuration.userContentController
            controller.removeAllUserScripts()
            controller.addUserScript(WebContentNetworkPolicy.peerConnectionBlock)
            controller.addUserScript(WKUserScript(source: MediaResolverService.Session.captureScript,
                                                  injectionTime: .atDocumentStart, forMainFrameOnly: false))
            let names = interfaces.filter { $0.range(of: "^[A-Za-z_$][A-Za-z0-9_$]{0,63}$", options: .regularExpression) != nil }
            guard !names.isEmpty, let json = String(data: (try? JSONEncoder().encode(names)) ?? Data(), encoding: .utf8) else { return }
            let source = """
            (function () {
              var names = \(json);
              names.forEach(function (name) {
                window[name] = new Proxy({}, { get: function (_, method) {
                  if (typeof method !== "string") { return undefined; }
                  return function () {
                    var args = Array.prototype.slice.call(arguments).map(function (a) { return a === undefined || a === null ? "" : String(a); });
                    window.webkit.messageHandlers.\(Self.messageHandler).postMessage({ name: name, method: method, args: args });
                  };
                } });
              });
            })();
            """
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }

        private static func web(_ url: URL) -> URL? {
            ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil ? url : nil
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = navigationAction.request.url else { return .cancel }
            let scheme = url.scheme?.lowercased() ?? ""
            // Never this Mac or the local network, whatever the page navigates to.
            guard ["http", "https", "about", "data", "blob"].contains(scheme),
                  WebContentNetworkPolicy.shared.allowsNavigation(to: url) else { return .cancel }
            observe(url.absoluteString, method: navigationAction.request.httpMethod ?? "GET")
            return .allow
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            report(WebViewEventPayload(kind: "finished", url: webView.url?.absoluteString))
        }

        // Android calls onPageFinished for a page that failed as well, so the
        // extension goes on at once instead of waiting out its own limit.
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            reportFailure(error, in: webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            reportFailure(error, in: webView)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            report(WebViewEventPayload(kind: "finished", url: webView.url?.absoluteString))
        }

        private func reportFailure(_ error: Error, in webView: WKWebView) {
            let error = error as NSError
            // Replaced by a newer load, or stopped by the navigation policy (WebKit's 102).
            if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
            if error.domain == "WebKitErrorDomain" && error.code == 102 { return }
            let failed = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? webView.url
            report(WebViewEventPayload(kind: "finished", url: failed?.absoluteString))
        }

        private func observe(_ url: String, method: String) {
            guard !closed, requests.insert(url) else { return }
            report(WebViewEventPayload(kind: "request", url: url, method: method))
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
                  let name = body["name"] as? String, let method = body["method"] as? String else { return }
            let args = (body["args"] as? [Any])?.prefix(16).map { String(describing: $0) } ?? []
            report(WebViewEventPayload(kind: "call", name: name, method: method, args: Array(args)))
        }

        /// A page can send without end, so what waits is limited. The news that
        /// a page is complete always goes.
        private func report(_ event: WebViewEventPayload) {
            guard !closed else { return }
            let text = Self.textLength(event)
            let isCall = event.kind == "call"
            if event.kind != "finished", queuedText + text > Self.maxQueuedText || (isCall &&
                (queuedCalls >= Self.maxQueuedCalls || event.args.contains { $0.utf16.count > Self.maxArgument })) {
                if !droppedSome { DaemonLog.client("webview.events_dropped", fields: ["kind": event.kind]) }
                droppedSome = true
                return
            }
            if isCall { queuedCalls += 1 }
            queue.append(event)
            queuedText += text
            if sender == nil { sender = Task { [weak self] in await self?.send() } }
        }

        private func send() async {
            while !closed, !queue.isEmpty {
                var event = queue.removeFirst()
                queuedText -= Self.textLength(event)
                if event.kind == "call" { queuedCalls -= 1 }
                if event.kind == "finished", let store = webView?.configuration.websiteDataStore {
                    let page = event.url.flatMap(URL.init(string:))?.host?.lowercased()
                    event.cookies = await MediaResolverService.PageRequests.cookieHeaders(
                        in: store, hosts: requests.hosts + [page].compactMap { $0 })
                }
                try? await client.reportWebView(WebViewEventDto(session: id, event: event))
            }
            sender = nil
        }

        private static func textLength(_ event: WebViewEventPayload) -> Int {
            event.args.reduce(event.url?.utf16.count ?? 0) { $0 + $1.utf16.count }
        }
    }

    /// The content controller retains its handler; the session must not be kept alive by it.
    private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
        weak var target: WKScriptMessageHandler?
        init(_ target: WKScriptMessageHandler) { self.target = target }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(controller, didReceive: message)
        }
    }
}
