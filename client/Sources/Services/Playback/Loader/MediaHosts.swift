import CryptoKit
import Foundation
import Synchronization

/// What the loader learned about each host: which of them allow one
/// connection only, where more of them brought nothing, and how many
/// requests each got lately. Only the first outlives the app, as hashes, so
/// the file names no host.
final class MediaHosts: Sendable {
    static let shared = MediaHosts(store: .standard)

    /// Requests a host may get in `window` before the loader stops opening
    /// more connections. Hosts that answer "too many requests" count from
    /// about eight on.
    static let requestBudget = 12
    static let window: TimeInterval = 30
    static let noGainFor: TimeInterval = 10 * 60
    /// A host may have changed its mind by then.
    static let singleFor: TimeInterval = 30 * 24 * 60 * 60
    static let singleLimit = 200
    static let storeKey = "singleConnectionHosts"

    private struct State {
        var single: [String: Date] = [:]
        var noGain: [String: Date] = [:]
        var stepsAside: Set<String> = []
        var requests: [String: [Date]] = [:]
    }

    private let state: Mutex<State>
    // UserDefaults is thread-safe; the SDK doesn't say so.
    private nonisolated(unsafe) let store: UserDefaults?

    init(store: UserDefaults? = nil) {
        self.store = store
        let kept = store?.dictionary(forKey: Self.storeKey)?.compactMapValues { $0 as? Date } ?? [:]
        state = Mutex(State(single: kept))
    }

    /// The host refused a second connection, or a request too many.
    func allowsOne(_ host: String, now: Date = .now) {
        let single = state.withLock { state in
            state.single[Self.hash(host)] = now
            state.single = state.single.filter { now.timeIntervalSince($0.value) < Self.singleFor }
            if state.single.count > Self.singleLimit, let oldest = state.single.min(by: { $0.value < $1.value }) {
                state.single[oldest.key] = nil
            }
            return state.single
        }
        store?.set(single, forKey: Self.storeKey)
    }

    /// More connections were no faster: the line, not the host, is the limit.
    func broughtNothing(_ host: String, now: Date = .now) {
        state.withLock { $0.noGain[host] = now }
    }

    func isSingle(_ host: String, now: Date = .now) -> Bool {
        let key = Self.hash(host)
        return state.withLock { $0.single[key].map { now.timeIntervalSince($0) < Self.singleFor } ?? false }
    }

    /// The loader can't read from this host; until the app quits its files
    /// load through FFmpeg from the start.
    func stepAside(_ host: String) { _ = state.withLock { $0.stepsAside.insert(host) } }
    func isSteppedAside(_ host: String) -> Bool { state.withLock { $0.stepsAside.contains(host) } }

    func noteRequest(_ host: String, now: Date = .now) {
        state.withLock { state in
            state.requests[host, default: []].removeAll { now.timeIntervalSince($0) > Self.window }
            state.requests[host, default: []].append(now)
        }
    }

    /// Whether another connection to this host may be opened now.
    func allowsMore(_ host: String, now: Date = .now) -> Bool {
        guard !isSingle(host, now: now) else { return false }
        return state.withLock { state in
            if let since = state.noGain[host], now.timeIntervalSince(since) < Self.noGainFor { return false }
            return (state.requests[host] ?? []).count { now.timeIntervalSince($0) <= Self.window } < Self.requestBudget
        }
    }

    private static func hash(_ host: String) -> String { SHA256.hash(data: Data(host.utf8)).hexString }
}
