import AppKit
import Darwin

/// Writes to the diagnostics log what the app costs the processor, so that a
/// report of heat or an empty battery can be followed up: one `app.usage` line
/// for ten minutes in which the app, its engine and the extensions together
/// used more than `share` of one core. A quiet app writes nothing. Hidden web
/// pages (site checks, extensions' own) run in macOS's processes, whose time the
/// app can't read: they are counted, and one still there is reason for a line.
@MainActor
final class UsageLog {
    static let shared = UsageLog()
    static let interval: Duration = .seconds(10 * 60)
    static let share = 0.03

    /// Processor seconds since each process began, by who it is.
    struct Reading: Equatable {
        var app = 0.0
        /// The engine first, then the processes it started: an extension each.
        var engine: [Int32: Double] = [:]
        var extensions: [Int32: Double] = [:]
    }

    private var task: Task<Void, Never>?

    func start() {
        guard task == nil else { return }
        task = Task {
            var (last, at) = (Self.reading(), ContinuousClock.now)
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.interval, tolerance: .seconds(60)) } catch { return }
                // A Mac that slept in between says nothing about the app.
                let (now, time) = (Self.reading(), ContinuousClock.now)
                if time - at < Self.interval * 2, let fields = Self.fields(from: last, to: now, over: time - at, pages: Self.pages) {
                    DaemonLog.client("app.usage", fields: fields.merging(Self.state) { first, _ in first })
                }
                (last, at) = (now, time)
            }
        }
    }

    /// Percent of one core for each part, or nil when they used next to nothing.
    static func fields(from last: Reading, to now: Reading, over time: Duration, pages: Int = 0) -> [String: String]? {
        let seconds = time / .seconds(1)
        guard seconds > 0 else { return nil }
        // A process that began in between counts from its beginning.
        func used(_ then: [Int32: Double], _ now: [Int32: Double]) -> Double {
            now.reduce(0) { $0 + max(0, $1.value - (then[$1.key] ?? 0)) }
        }
        let parts = ["app": max(0, now.app - last.app), "engine": used(last.engine, now.engine), "extensions": used(last.extensions, now.extensions)]
        guard parts.values.reduce(0, +) / seconds >= share || pages > 0 else { return nil }
        return parts.mapValues { String(format: "%.1f", 100 * $0 / seconds) }
            .merging(["running": String(now.extensions.count), "pages": String(pages)]) { first, _ in first }
    }

    private static var pages: Int {
        WebViewSolverService.shared.pageCount + MediaResolverService.shared.activeTaskIds.count + WebViewSessionService.shared.sessionCount
    }

    /// What the app was doing at the end of the ten minutes.
    private static var state: [String: String] {
        let player = AppState.shared.player
        let isSeen = NSApp.windows.contains { $0.styleMask.contains(.titled) && $0.isVisible && $0.occlusionState.contains(.visible) }
        return ["window": NSApp.isActive ? "front" : isSeen ? "behind" : "out_of_sight",
                "video": player.session == nil ? "none" : player.isPlaying ? "playing" : "paused"]
    }

    static func reading() -> Reading {
        var reading = Reading(app: processorSeconds(of: getpid()) ?? 0)
        guard let engine = DaemonSupervisor.shared.ownedEngineProcessID else { return reading }
        reading.engine[engine] = processorSeconds(of: engine)
        var children = [Int32](repeating: 0, count: 64)
        let found = proc_listchildpids(engine, &children, Int32(children.count * MemoryLayout<Int32>.stride))
        for pid in children.prefix(max(0, Int(found))) where pid > 0 { reading.extensions[pid] = processorSeconds(of: pid) }
        return reading
    }

    static func processorSeconds(of pid: Int32) -> Double? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard status == 0 else { return nil }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom) / 1e9
    }
}
