import Foundation
import Synchronization

/// One request for a part of a file, open-ended when `through` is nil.
struct MediaRequest: Equatable, Sendable {
    var url: URL
    var headers: [String: String]
    var from: Int64
    /// The last byte wanted.
    var through: Int64?
    /// Requests on different lanes never share a connection.
    var lane: Int
}

struct MediaResponse: Sendable {
    var status: Int
    /// Where the answer came from, after redirects.
    var url: URL?
    /// Names in lower case.
    var headers: [String: String]

    /// The seconds a busy host asks to be left alone for, 30 at most.
    var retryAfter: TimeInterval? {
        headers["retry-after"].flatMap(TimeInterval.init).flatMap { $0 >= 0 ? min($0, 30) : nil }
    }
}

enum MediaTransferFailure: Error, Equatable {
    /// A redirect to an address the app doesn't open.
    case redirectRefused
    /// No connection could be made, or it broke.
    case connection
    /// The two sides couldn't agree on encryption.
    case encryption
}

/// What becomes of a request. Called one after another, never on the thread
/// that opened it.
struct MediaTransferEvents: Sendable {
    /// False ends the transfer before its body.
    var response: @Sendable (MediaTransfer, MediaResponse) -> Bool
    var data: @Sendable (MediaTransfer, Data) -> Void
    /// Not called after `cancel`.
    var end: @Sendable (MediaTransfer, MediaTransferFailure?) -> Void
}

protocol MediaTransfer: AnyObject, Sendable {
    func pause()
    func resume()
    func cancel()
}

/// Opens requests for ``MediaLoader``. Tests replace it.
protocol MediaTransport: AnyObject, Sendable {
    func open(_ request: MediaRequest, events: MediaTransferEvents) -> MediaTransfer
    /// Ends everything; nothing is opened afterwards.
    func close()
}

/// Apple's networking: TLS 1.3, HTTP/2 and the Mac's own proxy settings,
/// none of which the player's FFmpeg has.
final class URLSessionMediaTransport: NSObject, MediaTransport, URLSessionDataDelegate {
    private struct Key: Hashable { let session: ObjectIdentifier; let task: Int }
    private struct State {
        var sessions: [Int: URLSession] = [:]
        var transfers: [Key: Transfer] = [:]
        var closed = false
    }

    private let state = Mutex(State())
    private let queue = OperationQueue()
    private let configuration: @Sendable () -> URLSessionConfiguration
    /// Whether a redirect may lead there, and the request headers it gets.
    private let redirect: @Sendable (URL) -> [String: String]?

    init(redirect: @escaping @Sendable (URL) -> [String: String]?) {
        self.redirect = redirect
        // One cookie jar, in memory: a host that hands one out with a
        // redirect expects it with every request for the file.
        let template = URLSessionConfiguration.ephemeral
        let jar = template.httpCookieStorage
        configuration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = jar
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpMaximumConnectionsPerHost = 1
            // The loader has its own, shorter limits.
            configuration.timeoutIntervalForRequest = 60
            return configuration
        }
        super.init()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        queue.name = "com.cloudstream.macos.media-loader"
    }

    func open(_ request: MediaRequest, events: MediaTransferEvents) -> MediaTransfer {
        let transfer = Transfer(events: events)
        var wanted = URLRequest(url: request.url)
        for (name, value) in request.headers { wanted.setValue(value, forHTTPHeaderField: name) }
        let range = "bytes=\(request.from)-\(request.through.map(String.init) ?? "")"
        wanted.setValue(range, forHTTPHeaderField: "Range")
        // The task is made under the lock that `close` takes first: a session
        // that was just invalidated answers with an exception, which ends the
        // app. Resuming a task that `close` cancelled meanwhile does nothing.
        let task = state.withLock { [wanted] state -> URLSessionDataTask? in
            guard !state.closed else { return nil }
            let session = state.sessions[request.lane] ?? URLSession(configuration: configuration(), delegate: self, delegateQueue: queue)
            state.sessions[request.lane] = session
            let task = session.dataTask(with: wanted)
            transfer.start(task, range: range)
            state.transfers[Key(session: ObjectIdentifier(session), task: task.taskIdentifier)] = transfer
            return task
        }
        task?.resume()
        return transfer
    }

    func close() {
        let sessions = state.withLock { state -> [URLSession] in
            state.closed = true
            defer { state.sessions = [:]; state.transfers = [:] }
            return Array(state.sessions.values)
        }
        for session in sessions { session.invalidateAndCancel() }
    }

    private func transfer(_ session: URLSession, _ task: URLSessionTask) -> Transfer? {
        state.withLock { $0.transfers[Key(session: ObjectIdentifier(session), task: task.taskIdentifier)] }
    }

    // MARK: URLSession

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let transfer = transfer(session, task) else { return completionHandler(nil) }
        guard let target = request.url, let headers = redirect(target) else {
            transfer.refuseRedirect()
            task.cancel()
            return completionHandler(nil)
        }
        // Not what URLSession carried over: only what this host may get.
        var next = URLRequest(url: target)
        for (name, value) in headers { next.setValue(value, forHTTPHeaderField: name) }
        next.setValue(transfer.range, forHTTPHeaderField: "Range")
        completionHandler(next)
    }

    /// Hosts whose certificate doesn't check out play, as they always did
    /// (docs/adr/0028-player-base.md): credentials never come this way.
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        #if canImport(Darwin)
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            return completionHandler(.useCredential, URLCredential(trust: trust))
        }
        #endif
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let transfer = transfer(session, dataTask), let http = response as? HTTPURLResponse else { return completionHandler(.cancel) }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
        }
        let goesOn = transfer.events.response(transfer, MediaResponse(status: http.statusCode, url: http.url, headers: headers))
        completionHandler(goesOn ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = transfer(session, dataTask), !transfer.isCancelled else { return }
        transfer.events.data(transfer, data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let key = Key(session: ObjectIdentifier(session), task: task.taskIdentifier)
        guard let transfer = state.withLock({ $0.transfers.removeValue(forKey: key) }), !transfer.isCancelled else { return }
        transfer.events.end(transfer, transfer.refusedRedirect ? .redirectRefused : error.map(Self.failure))
    }

    static func failure(_ error: Error) -> MediaTransferFailure {
        switch (error as? URLError)?.code {
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired,
             .appTransportSecurityRequiresSecureConnection: return .encryption
        default: return .connection
        }
    }

    private final class Transfer: MediaTransfer {
        private struct State {
            var task: URLSessionDataTask?
            var range: String?
            var cancelled = false
            var refusedRedirect = false
        }

        let events: MediaTransferEvents
        private let state = Mutex(State())

        init(events: MediaTransferEvents) { self.events = events }

        func start(_ task: URLSessionDataTask, range: String?) { state.withLock { $0.task = task; $0.range = range } }

        var range: String? { state.withLock { $0.range } }
        var isCancelled: Bool { state.withLock { $0.cancelled } }
        var refusedRedirect: Bool { state.withLock { $0.refusedRedirect } }

        func refuseRedirect() { state.withLock { $0.refusedRedirect = true } }
        func pause() { state.withLock { $0.task }?.suspend() }
        func resume() { state.withLock { $0.task }?.resume() }
        func cancel() { state.withLock { $0.cancelled = true; return $0.task }?.cancel() }
    }
}
