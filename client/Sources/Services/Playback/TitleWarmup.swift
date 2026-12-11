import Foundation

/// Gets a show ready to play while its page is open, so pressing Play does
/// not start from cold: its extension's worker is started and kept running
/// while the page is open and for `linger` after (PERF-11).
///
/// One show at a time: opening another page lets go of the previous one.
/// It holds at most one worker pin, so the player's own pin always fits.
@MainActor
final class TitleWarmup {
    static let shared = TitleWarmup()

    /// How long the worker stays pinned after the page closes.
    var linger: Duration = .seconds(10 * 60)

    // Replaced by tests.
    var warmWorker: @MainActor (String) async -> Void = { await DaemonClient.shared.warmWorker(provider: $0) }
    var pinWorker: @MainActor (String) async throws -> String? = { try await DaemonClient.shared.pinWorker(provider: $0) }
    var unpinWorker: @MainActor (String) async -> Void = { await DaemonClient.shared.unpinWorker(pinId: $0) }

    // MARK: Worker (PERF-11)

    private struct Hold {
        let provider: String
        let token: UInt64
        var pinID: String?
    }
    private var hold: Hold?
    private var token: UInt64 = 0
    private var lingerTask: Task<Void, Never>?

    /// The provider whose worker is held, while it is.
    var heldProvider: String? { hold?.provider }

    // MARK: Page events

    /// The show's page opened.
    func pageOpened(_ details: DetailsDto) {
        holdWorker(details.providerKey)
    }

    /// The page closed: the worker stays for `linger`.
    func pageClosed(_ details: DetailsDto) {
        guard hold?.provider == details.providerKey else { return }
        let token = hold?.token
        lingerTask?.cancel()
        let linger = linger
        lingerTask = Task { [weak self] in
            do { try await Task.sleep(for: linger) } catch { return }
            guard let self, self.hold?.token == token else { return }
            self.releaseWorker()
        }
    }

    /// Drops everything (app locked, profile switch, engine restart).
    func reset() {
        lingerTask?.cancel()
        lingerTask = nil
        releaseWorker()
    }

    // MARK: Private

    private func holdWorker(_ provider: String) {
        lingerTask?.cancel()
        lingerTask = nil
        if hold?.provider == provider { return }
        releaseWorker()
        token &+= 1
        let token = token
        hold = Hold(provider: provider, token: token)
        let (warm, pin, unpin) = (warmWorker, pinWorker, unpinWorker)
        Task { [weak self] in
            await warm(provider)
            guard let id = try? await pin(provider) else { return }
            guard let self, self.hold?.token == token else {
                await unpin(id)
                return
            }
            self.hold?.pinID = id
        }
    }

    private func releaseWorker() {
        guard let hold else { return }
        self.hold = nil
        if let id = hold.pinID {
            let unpin = unpinWorker
            Task { await unpin(id) }
        }
    }
}
