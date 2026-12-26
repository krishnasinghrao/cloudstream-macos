import Foundation
import Synchronization

/// How requests reach OpenSubtitles: through the engine's web-content proxy
/// like artwork (`ArtworkEgress`), so the app's DNS setting applies and only
/// public addresses are reached, or directly when the engine isn't there or
/// can't reach it. The way that worked last goes first.
///
/// Not `TMDbTransport`: that one asks both ways at once, and here a request
/// that arrives twice would use up two of the day's few downloads. So the
/// second way is tried only after a request that can't have arrived, or one
/// that may be repeated.
///
/// Every address, a redirect's too, must be one of OpenSubtitles' own, and a
/// body is cut off while it arrives once it is larger than allowed.
final class OpenSubtitlesTransport: Sendable {
    typealias Route = TMDbTransport.Route

    static let shared = OpenSubtitlesTransport()

    private let session: @Sendable (Route) async throws -> URLSession
    private let allows: @Sendable (URL) -> Bool
    private let preferred = Mutex(Route.engine)

    init(session: @escaping @Sendable (Route) async throws -> URLSession = OpenSubtitlesTransport.liveSession,
         allows: @escaping @Sendable (URL) -> Bool = { OpenSubtitlesClient.isOwn($0) }) {
        self.session = session
        self.allows = allows
    }

    static let liveSession: @Sendable (Route) async throws -> URLSession = { route in
        switch route {
        case .direct: return TMDbTransport.directSession
        case .engine: return try await ArtworkEgress.shared.session(waitingAtMost: .seconds(3))
        }
    }

    func send(_ request: URLRequest, maxBytes: Int) async throws -> OpenSubtitlesClient.Response {
        guard let url = request.url, allows(url) else { throw OpenSubtitlesError.unreadable }
        let first = preferred.withLock { $0 }
        do {
            return try await attempt(first, request, maxBytes)
        } catch {
            try Task.checkCancellation()
            guard Self.mayRepeat(request, after: error) else { throw Self.failure(error, first) }
        }
        do {
            let response = try await attempt(first.other, request, maxBytes)
            preferred.withLock { $0 = first.other }
            return response
        } catch {
            try Task.checkCancellation()
            throw Self.failure(error, first.other)
        }
    }

    private static func failure(_ error: Error, _ route: Route) -> Error {
        if error is OpenSubtitlesError { return error }
        DaemonLog.client("subtitles.unreachable", fields: ["route": route.rawValue, "reason": TMDbTransport.reason(for: error)])
        return OpenSubtitlesError.unreachable
    }

    /// Whether the request can go the other way after this failure.
    static func mayRepeat(_ request: URLRequest, after error: Error) -> Bool {
        if error is OpenSubtitlesError { return false }
        guard let error = error as? URLError else { return true } // no proxy: nothing was sent
        if (request.httpMethod ?? "GET") == "GET" { return error.code != .cancelled }
        switch error.code {
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .notConnectedToInternet, .secureConnectionFailed,
             .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            return true
        default:
            return false
        }
    }

    private func attempt(_ route: Route, _ request: URLRequest, _ maxBytes: Int) async throws -> OpenSubtitlesClient.Response {
        let session = try await session(route)
        let (bytes, response) = try await session.bytes(for: request, delegate: OwnRedirects(allows: allows))
        guard let http = response as? HTTPURLResponse else { throw OpenSubtitlesError.unreadable }
        guard http.expectedContentLength <= Int64(maxBytes) else {
            bytes.task.cancel()
            throw OpenSubtitlesError.unreadable
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxBytes else {
                bytes.task.cancel()
                throw OpenSubtitlesError.unreadable
            }
            data.append(byte)
        }
        return OpenSubtitlesClient.Response(status: http.statusCode, data: data,
                                            retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
    }

    /// Follows a redirect only of a plain read and only to an allowed
    /// address; any other one ends as the answer it is.
    private final class OwnRedirects: NSObject, URLSessionTaskDelegate {
        private let allows: @Sendable (URL) -> Bool

        init(allows: @escaping @Sendable (URL) -> Bool) { self.allows = allows }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            let isRead = (task.originalRequest?.httpMethod ?? "GET") == "GET"
            completionHandler(isRead && request.url.map(allows) == true ? request : nil)
        }
    }
}
