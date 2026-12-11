import Foundation

/// Gets a show ready to play while its page is open, so pressing Play does
/// not start from cold:
/// - its extension's worker is started and kept running while the page is
///   open and for `linger` after (PERF-11);
/// - the links of the episode the Play button would play are searched for
///   while the page is open, and a play of that episode starts from them
///   (PERF-12).
///
/// One show at a time: opening another page lets go of the previous one.
/// It holds at most one worker pin, so the player's own pin always fits.
@MainActor
final class TitleWarmup {
    static let shared = TitleWarmup()

    /// How long the worker stays pinned after the page closes.
    var linger: Duration = .seconds(10 * 60)
    /// How long early links are used: they are tokens with a lifetime.
    var earlyLifetime: Duration = PlayerViewModel.preparedEpisodeLifetime

    // Replaced by tests.
    var warmWorker: @MainActor (String) async -> Void = { await DaemonClient.shared.warmWorker(provider: $0) }
    var pinWorker: @MainActor (String) async throws -> String? = { try await DaemonClient.shared.pinWorker(provider: $0) }
    var unpinWorker: @MainActor (String) async -> Void = { await DaemonClient.shared.unpinWorker(pinId: $0) }
    var linksStream: @MainActor (String, String) -> AsyncThrowingStream<LinksStreamEventDto, Error> = {
        DaemonClient.shared.linksStream(provider: $0, data: $1)
    }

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

    // MARK: Early links (PERF-12)

    private struct Early {
        let provider: String
        let detailsURL: String
        let data: String
        let feed: PrefetchFeed
        let expiresAt: ContinuousClock.Instant
    }
    private var early: Early?

    // MARK: Page events

    /// The show's page opened.
    func pageOpened(_ details: DetailsDto) {
        holdWorker(details.providerKey)
    }

    /// Starts finding the links of `data`, the episode (or movie) the page's
    /// Play button would play. One search per page: a new episode replaces
    /// the old search; the same one still fresh is left running. Live
    /// titles and titles not out yet are skipped.
    func findLinksEarly(_ details: DetailsDto, data: String?) {
        guard let data, !data.isEmpty, PlaybackKind.catalogue(details.type) != .live, !details.comingSoon else { return }
        if let early, early.provider == details.providerKey, early.detailsURL == details.url, early.data == data,
           ContinuousClock.now < early.expiresAt {
            return
        }
        early?.feed.cancel()
        early = Early(provider: details.providerKey, detailsURL: details.url, data: data,
                      feed: PrefetchFeed(linksStream(details.providerKey, data)),
                      expiresAt: ContinuousClock.now.advanced(by: earlyLifetime))
        DaemonLog.client("player.early_search")
    }

    /// The early search for exactly this episode, if it is still fresh. The
    /// caller owns it from now on.
    func takeEarlyLinks(provider: String, detailsURL: String, data: String?) -> PrefetchFeed? {
        guard let early, early.provider == provider, early.detailsURL == detailsURL, early.data == data else { return nil }
        self.early = nil
        guard ContinuousClock.now < early.expiresAt else {
            early.feed.cancel()
            return nil
        }
        return early.feed
    }

    /// The page closed: the worker stays for `linger`; an early search
    /// nobody took is stopped.
    func pageClosed(_ details: DetailsDto) {
        if let early, early.provider == details.providerKey, early.detailsURL == details.url {
            early.feed.cancel()
            self.early = nil
        }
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
        early?.feed.cancel()
        early = nil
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
