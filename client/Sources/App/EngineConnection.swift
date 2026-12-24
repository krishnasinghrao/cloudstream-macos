import Foundation

/// One readiness authority for client/UI/provider gates. Supervisor state is
/// process diagnostics; it cannot make an unverified client/provider usable.
struct EngineConnection: Sendable {
    struct Unavailable: LocalizedError, Sendable {
        let message: String
        var errorDescription: String? { message }
    }

    /// AsyncStream finishes when its consuming task is cancelled. Never turn
    /// that end into a successful readiness result.
    static func awaitUsable(in changes: AsyncStream<EngineConnection>) async throws {
        for await connection in changes {
            try Task.checkCancellation()
            if case .failed(let message) = connection.phase { throw Unavailable(message: message) }
            if connection.isUsable { return }
        }
        throw CancellationError()
    }
    enum Phase: Equatable, Sendable {
        case launching, verifying, restoring, usable, recovering
        case failed(String)
    }
    private(set) var generation: UInt64 = 0
    private(set) var phase: Phase = .launching
    private(set) var endpoint: DaemonEndpoint?
    private(set) var health: HealthDto?

    var isReady: Bool { phase == .restoring || phase == .usable }
    var isUsable: Bool { phase == .usable }
    var isFailed: Bool { if case .failed = phase { return true }; return false }
    var providersRestored: Bool { ["ready", "safe_mode"].contains(health?.extensions?.phase ?? "") }
    var daemonState: DaemonState {
        switch phase {
        case .launching, .verifying: return .initializing
        case .recovering: return .restarting
        case .restoring, .usable: return endpoint.map { .ready(port: $0.port) } ?? .initializing
        case .failed(let message): return .error(message)
        }
    }

    mutating func invalidate(_ state: DaemonState) {
        generation &+= 1
        endpoint = nil
        health = nil
        switch state {
        case .initializing: phase = .launching
        case .restarting: phase = .recovering
        case .error(let message): phase = .failed(message)
        case .ready: phase = .verifying
        }
    }

    mutating func beginVerification(_ endpoint: DaemonEndpoint) {
        generation &+= 1
        self.endpoint = endpoint
        health = nil
        phase = .verifying
    }

    @discardableResult
    mutating func acceptHealth(_ health: HealthDto, generation: UInt64) -> Bool {
        guard generation == self.generation, endpoint != nil else { return false }
        guard health.ipcVersion == HealthDto.expectedIpcVersion, health.status == "ok" else {
            phase = .failed("The engine's IPC contract is incompatible with this client.")
            return false
        }
        self.health = health
        if let error = health.recoveryError { phase = .failed(error); return false }
        phase = .restoring
        return true
    }

    @discardableResult
    mutating func markUsable(generation: UInt64) -> Bool {
        guard generation == self.generation, (phase == .restoring || phase == .usable), providersRestored else { return false }
        phase = .usable
        return true
    }

    mutating func fail(_ message: String, generation: UInt64) {
        guard generation == self.generation else { return }
        phase = .failed(message)
        endpoint = nil
    }

    /// A verification that failed while the supervisor still reports the
    /// engine ready at the same endpoint runs again after this long: 2, 4, 8
    /// and 16 seconds, then every 30 seconds (APP-02).
    static func reverifyDelay(after failures: Int) -> Duration {
        .seconds(min(30, 1 << min(max(failures, 1), 5)))
    }

    /// Extension restore fails only after it has made no progress for
    /// `stallLimit`, not after a fixed time, so a large set of extensions can
    /// take as long as it keeps moving (APP-02).
    struct RestoreWatch: Sendable {
        static let stallLimit: Duration = .seconds(120)
        private(set) var deadline: ContinuousClock.Instant
        private var settled = -1

        init(now: ContinuousClock.Instant) { deadline = now.advanced(by: Self.stallLimit) }

        mutating func note(_ extensions: ExtensionHealthDto?, at now: ContinuousClock.Instant) {
            let count = extensions.map { $0.restored + $0.failed + $0.quarantined } ?? 0
            guard count > settled else { return }
            settled = count
            deadline = now.advanced(by: Self.stallLimit)
        }

        /// What one look at a reachable engine leads to.
        enum Step: Equatable { case wait, hold, bootstrap }

        /// Behind the lock screen nothing goes on, a finished restore
        /// included: provider credentials are not sent back until the unlock.
        static func step(isLocked: Bool, providersRestored: Bool) -> Step {
            if isLocked { return .hold }
            return providersRestored ? .bootstrap : .wait
        }

        /// Time that doesn't count: behind the lock screen the restore can't
        /// complete, because provider credentials wait for the unlock.
        mutating func hold(at now: ContinuousClock.Instant) { deadline = now.advanced(by: Self.stallLimit) }

        func expired(at now: ContinuousClock.Instant) -> Bool { now >= deadline }
    }
}
