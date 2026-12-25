import Synchronization

/// Whether the app is asking the engine for anything: the health check runs
/// often while it is, and seldom while the app is idle.
enum EngineDemand {
    struct Lease: Sendable {
        fileprivate let counted: Bool
        func end() { if counted { EngineDemand.finish() } }
    }

    /// Requests that are themselves polling and say nothing about demand.
    static let passivePaths: Set<String> = ["solve/pending", "media/pending", "webview/pending", "health"]
    /// How long after the last request it counts as in use.
    static let lingering: Duration = .seconds(20)

    private static let state = Mutex<(inFlight: Int, lastEnded: ContinuousClock.Instant?)>((0, nil))

    static func begin(_ path: String) -> Lease {
        guard !passivePaths.contains(path) else { return Lease(counted: false) }
        state.withLock { $0.inFlight += 1 }
        return Lease(counted: true)
    }

    fileprivate static func finish(now: ContinuousClock.Instant = .now) {
        state.withLock { $0.inFlight = max(0, $0.inFlight - 1); $0.lastEnded = now }
    }

    static func isActive(now: ContinuousClock.Instant = .now) -> Bool {
        state.withLock { $0.inFlight > 0 || ($0.lastEnded.map { now - $0 < lingering } ?? false) }
    }

    /// Tests: forget earlier requests.
    static func reset() { state.withLock { $0 = (0, nil) } }
}
