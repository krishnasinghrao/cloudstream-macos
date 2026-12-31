import AppKit
import Foundation
import Network

/// System network reachability.
///
/// Drives the offline banner and pauses/resumes the download queue. Path
/// updates are debounced: Wi-Fi hand-offs and VPN reconnects flap the path
/// for a fraction of a second, and pausing a whole season's downloads for
/// that would cost more than it saves.
@MainActor
@Observable
final class ConnectivityMonitor {
    static let shared = ConnectivityMonitor()

    private(set) var isOnline = true
    private(set) var isExpensive = false
    private(set) var isConstrained = false

    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var pendingChange: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    /// When the Mac last woke from sleep.
    @ObservationIgnored private(set) var lastWake: ContinuousClock.Instant?

    /// Just after waking, the network often answers before it works: for
    /// this long, failures are not held against a source or site.
    static let wakeGrace: Duration = .seconds(20)

    /// Online and not just woken from sleep.
    var isSettled: Bool {
        guard let lastWake else { return true }
        return ContinuousClock.now - lastWake >= Self.wakeGrace
    }

    /// Internal for tests.
    func noteWake(at instant: ContinuousClock.Instant = .now) {
        lastWake = instant
        // The Mac may have woken somewhere else, on another network.
        ConnectionSpeed.shared.reset()
        noteNetworkChange()
    }

    /// Tells the engine that connections it still holds may lead nowhere.
    /// Tests replace it.
    @ObservationIgnored var tellEngine: @MainActor () async -> Void = {
        guard AppState.shared.isEngineReady else { return }
        await DaemonClient.shared.networkChanged()
    }
    @ObservationIgnored private var engineNotice: Task<Void, Never>?

    /// One call for a change that arrives in several steps, as a VPN's does.
    private func noteNetworkChange() {
        engineNotice?.cancel()
        engineNotice = Task { [weak self] in
            do { try await Task.sleep(for: Self.engineNoticeDelay) } catch { return }
            await self?.tellEngine()
        }
    }

    static let engineNoticeDelay: Duration = .milliseconds(500)

    /// The network in use: its interfaces, gateways and kind. A change while
    /// online (Wi-Fi to Ethernet, a Wi-Fi with another gateway, a VPN) makes
    /// measured speeds stale. Two Wi-Fi networks with the same gateway address
    /// look alike; the speeds' own expiry covers that case.
    @ObservationIgnored private var networkSignature: String?

    /// Offline must persist this long before the app reacts.
    static let offlineDebounce: Duration = .seconds(2)

    func start() {
        guard !started else { return }
        started = true
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main,
        ) { [weak self] _ in
            Task { @MainActor in self?.noteWake() }
        }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        let current = UUID()
        generation = current
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let expensive = path.isExpensive
            let constrained = path.isConstrained
            let network = (path.availableInterfaces.map(\.name).sorted() + path.gateways.map { "\($0)" }.sorted())
                .joined(separator: ",")
            Task { @MainActor in
                guard let self, self.started, self.generation == current else { return }
                self.handle(online: online, expensive: expensive, constrained: constrained, network: network)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.lagradost.cloudstream.connectivity", qos: .utility))
    }

    func stop() {
        started = false
        generation = UUID()
        pendingChange?.cancel()
        pendingChange = nil
        engineNotice?.cancel()
        engineNotice = nil
        monitor?.cancel()
        monitor = nil
    }

    /// Internal for tests: feeds a path update through the debounce logic.
    func handle(online: Bool, expensive: Bool, constrained: Bool, network: String = "",
                debounce: Duration = ConnectivityMonitor.offlineDebounce) {
        if online {
            let signature = "\(network)|\(expensive)|\(constrained)"
            if isOnline, let previous = networkSignature, previous != signature {
                ConnectionSpeed.shared.reset()
                DaemonLog.client("network.changed")
                noteNetworkChange()
            }
            networkSignature = signature
        }
        isExpensive = expensive
        isConstrained = constrained
        pendingChange?.cancel()
        guard online != isOnline else { return }
        if online {
            // Coming back is applied at once — no reason to make users wait.
            apply(online: true)
        } else {
            pendingChange = Task { [weak self] in
                try? await Task.sleep(for: debounce)
                guard !Task.isCancelled else { return }
                self?.apply(online: false)
            }
        }
    }

    private func apply(online: Bool) {
        guard online != isOnline else { return }
        isOnline = online
        DaemonLog.client("network.path_changed", fields: ["online": String(online)])
        if online {
            noteNetworkChange()
            ArtworkRetry.shared.bump()
            DownloadService.shared.resumeAfterNetworkReturn()
        } else {
            DownloadService.shared.suspendForNetworkLoss()
            // Speeds measured before the network went away describe another connection.
            ConnectionSpeed.shared.reset()
        }
    }
}
