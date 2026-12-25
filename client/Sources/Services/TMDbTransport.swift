import Foundation
import Synchronization

/// How the app reaches TMDB's API.
///
/// Some networks block TMDB. In India several internet providers have done
/// so since 2024, mostly through their DNS, and a blocked request doesn't
/// fail: it waits until it times out. Every TMDB feature (Change Poster's
/// TMDb tab, release dates and runtimes in the background, search
/// suggestions, gallery credits) then stops at once.
///
/// So a request can go two ways:
/// - `engine`: through the engine's web-content proxy, which looks the name
///   up with the engine's resolver (the DNS-over-HTTPS setting), the way
///   artwork is already fetched (`ArtworkEgress`).
/// - `direct`: through macOS's own networking, which follows a system proxy
///   or VPN app.
///
/// The route that answered last goes first; when it hasn't answered after a
/// short head start, or has failed, the other starts too. The first answer
/// from TMDB wins, whatever its status. When neither answers, why each one
/// failed is logged (never the address or key), once until that changes, so
/// diagnostics tell a blocked network from a refused key.
final class TMDbTransport: Sendable {
    enum Route: String, Sendable, CaseIterable {
        case engine, direct
        var other: Route { self == .engine ? .direct : .engine }
    }

    /// Neither route got an answer from TMDB.
    struct Unreachable: Error, Equatable {
        /// Why each route failed, as `reason(for:)` names it.
        let reasons: [Route: String]
    }

    typealias Attempt = @Sendable (Route, URLRequest) async throws -> (Data, Int)
    typealias Log = @Sendable (String, [String: String]) -> Void

    static let shared = TMDbTransport()

    /// How long the first route has to itself before the second starts.
    let headStart: Duration
    private let attempt: Attempt
    private let log: Log
    private let state: Mutex<(preferred: Route, logged: String?)>

    init(headStart: Duration = .milliseconds(1500), preferred: Route = .engine,
         attempt: @escaping Attempt = TMDbTransport.liveAttempt,
         log: @escaping Log = { DaemonLog.client($0, fields: $1) }) {
        self.headStart = headStart
        self.attempt = attempt
        self.log = log
        state = Mutex((preferred: preferred, logged: nil))
    }

    /// The route tried first.
    var preferred: Route { state.withLock { $0.preferred } }

    /// TMDB's answer (body and HTTP status) from whichever route gave one
    /// first. Throws `Unreachable` when neither did, `CancellationError` when
    /// the caller stops waiting.
    func fetch(_ request: URLRequest) async throws -> (Data, Int) {
        let first = preferred
        let startSecond = Flag()
        let outcome = await withTaskGroup(of: Outcome.self) { group -> Result<(Route, Data, Int), Unreachable> in
            group.addTask { await self.run(first, request) }
            group.addTask {
                // Starts after the head start, or as soon as the first route fails.
                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: self.headStart)
                while clock.now < deadline, !startSecond.isSet {
                    do { try await Task.sleep(for: .milliseconds(25)) } catch { return .skipped }
                }
                guard !Task.isCancelled else { return .skipped }
                return await self.run(first.other, request)
            }
            var reasons: [Route: String] = [:]
            for await result in group {
                switch result {
                case let .answered(route, data, status):
                    group.cancelAll()
                    return .success((route, data, status))
                case let .failed(route, reason):
                    reasons[route] = reason
                    startSecond.set()
                case .skipped:
                    break
                }
            }
            return .failure(Unreachable(reasons: reasons))
        }
        try Task.checkCancellation()
        switch outcome {
        case let .success((route, data, status)):
            recordAnswer(from: route)
            return (data, status)
        case let .failure(unreachable):
            recordFailure(unreachable)
            throw unreachable
        }
    }

    private enum Outcome: Sendable {
        case answered(Route, Data, Int)
        case failed(Route, String)
        case skipped
    }

    private func run(_ route: Route, _ request: URLRequest) async -> Outcome {
        do {
            let (data, status) = try await attempt(route, request)
            return .answered(route, data, status)
        } catch {
            if Task.isCancelled { return .skipped }
            return .failed(route, Self.reason(for: error))
        }
    }

    private func recordAnswer(from route: Route) {
        let (changed, recovered) = state.withLock { state -> (Bool, Bool) in
            let changed = state.preferred != route
            let recovered = state.logged != nil
            state.preferred = route
            state.logged = nil
            return (changed, recovered)
        }
        if changed || recovered { log("tmdb.reached", ["route": route.rawValue]) }
    }

    private func recordFailure(_ failure: Unreachable) {
        let fields = Dictionary(uniqueKeysWithValues: failure.reasons.map { ($0.key.rawValue, $0.value) })
        let summary = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        let isNew = state.withLock { state -> Bool in
            guard state.logged != summary else { return false }
            state.logged = summary
            return true
        }
        if isNew { log("tmdb.unreachable", fields) }
    }

    /// A short name for why a request got no answer.
    static func reason(for error: Error) -> String {
        if let failure = error as? BoundedHTTPResource.Failure, failure == .egressUnavailable { return "engine_unavailable" }
        guard let error = error as? URLError else { return "other" }
        switch error.code {
        case .timedOut: return "timeout"
        case .cannotFindHost, .dnsLookupFailed: return "dns"
        case .cannotConnectToHost: return "refused"
        case .networkConnectionLost: return "reset"
        case .notConnectedToInternet: return "offline"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected:
            return "tls"
        case .cancelled: return "cancelled"
        default: return "url_\(error.code.rawValue)"
        }
    }

    /// The direct route keeps nothing on disk: a TMDB address names a title
    /// from the library. A system proxy still applies.
    static let directSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    /// One request over one route.
    static let liveAttempt: Attempt = { route, request in
        let session: URLSession
        switch route {
        case .direct:
            session = TMDbTransport.directSession
        case .engine:
            // The engine may still be starting; the direct route covers that.
            session = try await ArtworkEgress.shared.session(waitingAtMost: .seconds(5))
        }
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private final class Flag: Sendable {
        private let value = Mutex(false)
        var isSet: Bool { value.withLock { $0 } }
        func set() { value.withLock { $0 = true } }
    }
}
