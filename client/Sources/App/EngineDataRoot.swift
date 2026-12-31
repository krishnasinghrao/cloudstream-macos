import Foundation

/// The engine's private data root (matches the daemon's default). Extension
/// code runs in per-extension sandboxed worker processes that the engine
/// launches (ADR-0016); each worker may write only its own directory here.
enum EngineDataRoot {
    /// When the app runs as the unit-test host (the scheme sets
    /// `CS_IN_MEMORY_DB`), the engine gets an isolated temporary root so tests
    /// never read, migrate or write the developer's real extension state.
    static func url(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let root = AppEnvironment.root(environment: environment) {
            return root.appendingPathComponent("engine", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cloudstream-macos", isDirectory: true)
    }

    /// Keeps an extension list the engine can't read under another name; the
    /// engine's next start begins with none. The receipts and approvals go
    /// with it, so nothing is trusted that nobody allowed again. An engine
    /// that reports a damaged list no longer writes to it.
    static func setStateAside(in root: URL = url(), at date: Date = Date()) throws {
        let stamp = date.formatted(.iso8601).replacing(":", with: "-")
        try FileManager.default.moveItem(at: root.appendingPathComponent("state", isDirectory: true),
                                         to: root.appendingPathComponent("state damaged \(stamp)", isDirectory: true))
    }
}
