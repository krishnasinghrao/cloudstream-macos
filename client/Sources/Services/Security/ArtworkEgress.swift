import Foundation
import Network

/// Where artwork, subtitle sidecars and saved posters are fetched from.
///
/// Their addresses come from extensions, and the app process is not
/// sandboxed. `LocalDestination` refuses local spellings, but a public name
/// can resolve to a local address (`*.nip.io`, a name whose DNS answer is
/// 192.168.1.1, a rebinding server), and the app would then send requests
/// into the user's network on an extension's behalf, which the worker
/// sandbox and the egress proxy otherwise refuse.
///
/// So these loads go through the engine's web-content SOCKS5 proxy, like
/// extension WebKit content (`WebContentNetworkPolicy`): the proxy resolves
/// names itself and connects only to public addresses, so neither the name
/// nor a later DNS answer can lead elsewhere. Failover is off: when the
/// proxy can't be reached, nothing is fetched directly.
@MainActor
final class ArtworkEgress {
    static let shared = ArtworkEgress()

    /// Where the proxy comes from; tests supply their own.
    var egressSource: @MainActor () async throws -> WebContentEgressDto = { try await DaemonClient.shared.webContentEgress() }
    /// Tests only: a session to use instead (nil: the proxied one).
    var sessionOverride: URLSession?
    /// How long a load waits for the engine's proxy before giving up: the
    /// engine may still be starting when the first cards appear. Unit tests
    /// have no engine, so a load there asks once.
    var waitLimit: Duration = AppEnvironment.isUnitTestHost ? .zero : .seconds(30)
    /// Short, because at launch the first pictures wait for the engine; asking
    /// one that isn't up yet costs nothing.
    var retryInterval: Duration = .milliseconds(250)

    private var generation: UInt64 = 0
    private var cached: (generation: UInt64, session: URLSession)?
    /// A lookup is under way: other loads wait for its answer.
    private var looking = false
    /// When the last lookup failed: loads ask again only after `retryInterval`.
    private var lastFailure: ContinuousClock.Instant?
    /// Logged once until the proxy answers again, not once per card.
    private var reportedUnavailable = false

    /// A new engine has a new proxy (and password): the next load asks again.
    ///
    /// The old session is only let go, not invalidated. A load takes its
    /// session before it waits for its turn, and starting a request on an
    /// invalidated session raises an exception that ends the app. Without a
    /// delegate the session goes with its last user; a load still holding it
    /// fails against the old proxy.
    func reset() {
        generation &+= 1
        lastFailure = nil
        reportedUnavailable = false
        cached = nil
    }

    /// The session for one load, waiting up to `waitLimit` (or `limit`, when
    /// shorter) for the proxy. Throws
    /// `BoundedHTTPResource.Failure.egressUnavailable` when there is none,
    /// and `CancellationError` when the caller stops waiting.
    func session(waitingAtMost limit: Duration? = nil) async throws -> URLSession {
        if let sessionOverride { return sessionOverride }
        // Unit-test fixtures stand in for remote hosts on loopback, which the
        // proxy (rightly) refuses; production never sets this.
        if LocalDestination.testingAllowsLoopback.load(ordering: .relaxed) { return BoundedHTTPResource.session }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: min(waitLimit, limit ?? waitLimit))
        while true {
            try Task.checkCancellation()
            if let session = await proxiedSession() { return session }
            // Another load's lookup answers soon; a failed one is asked again later.
            let pause = looking ? min(.milliseconds(50), retryInterval) : retryInterval
            guard clock.now.advanced(by: pause) < deadline else {
                if !reportedUnavailable {
                    reportedUnavailable = true
                    DaemonLog.client("artwork.egress_unavailable")
                }
                throw BoundedHTTPResource.Failure.egressUnavailable
            }
            try await Task.sleep(for: pause)
        }
    }

    /// The proxied session for the current engine; nil while its proxy
    /// settings can't be read. One lookup at a time serves every load.
    private func proxiedSession() async -> URLSession? {
        if let cached, cached.generation == generation { return cached.session }
        guard !looking else { return nil }
        if let lastFailure, ContinuousClock.now - lastFailure < retryInterval { return nil }
        looking = true
        defer { looking = false }
        let generation = generation
        let settings = try? await egressSource()
        guard self.generation == generation else { return nil }
        guard let settings, let session = Self.makeSession(settings) else {
            lastFailure = .now
            return nil
        }
        lastFailure = nil
        reportedUnavailable = false
        cached = (generation, session)
        return session
    }

    /// A bounded-load session whose every connection goes through the
    /// engine's loopback SOCKS5 proxy. nil for settings that don't name one.
    nonisolated static func makeSession(_ settings: WebContentEgressDto) -> URLSession? {
        guard let configuration = configuration(settings) else { return nil }
        return URLSession(configuration: configuration)
    }

    nonisolated static func configuration(_ settings: WebContentEgressDto) -> URLSessionConfiguration? {
        guard ["127.0.0.1", "::1"].contains(settings.host),
              let port = UInt16(exactly: settings.port).flatMap(NWEndpoint.Port.init(rawValue:)), port.rawValue > 0 else {
            return nil
        }
        let configuration = BoundedHTTPResource.baseConfiguration()
        var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: NWEndpoint.Host(settings.host), port: port))
        proxy.applyCredential(username: settings.username, password: settings.password)
        proxy.allowFailover = false
        // Replaces the system's proxy settings for these connections, so the
        // public-address check always applies.
        configuration.proxyConfigurations = [proxy]
        return configuration
    }
}
