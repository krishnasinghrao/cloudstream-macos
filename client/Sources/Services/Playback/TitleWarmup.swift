import Foundation
import Network

/// Gets a show ready to play while its page is open, so pressing Play does
/// not start from cold:
/// - its extension's worker is started and kept running while the page is
///   open and for `linger` after (PERF-11);
/// - the links of the episode the Play button would play are searched for
///   once the page has stayed open for `dwell`, and a play of that episode
///   starts from them (PERF-12). A page only glanced at starts no search: a
///   search uses the same worker, site limits and Cloudflare checks as the
///   pages and plays the user is waiting on;
/// - the address of the preferred source's stream is looked up as soon as
///   its link arrives (PERF-13).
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
    /// How long a page stays open before its early search starts.
    var dwell: Duration = .seconds(2)

    // Replaced by tests.
    var warmWorker: @MainActor (String) async -> Void = { await DaemonClient.shared.warmWorker(provider: $0) }
    var pinWorker: @MainActor (String) async throws -> String? = { try await DaemonClient.shared.pinWorker(provider: $0) }
    var unpinWorker: @MainActor (String) async -> Void = { await DaemonClient.shared.unpinWorker(pinId: $0) }
    var linksStream: @MainActor (String, String) -> AsyncThrowingStream<LinksStreamEventDto, Error> = {
        DaemonClient.shared.linksStream(provider: $0, data: $1)
    }
    var lookUpAddress: @Sendable (String) async -> Void = { host in await AddressLookup.warm(host) }
    /// Whether a link's source is the one the user prefers for this title.
    var isPreferred: @MainActor (StreamLinkDto, DetailsDto) -> Bool = { link, details in
        let remembered = UserPreferences.shared.rememberPlaybackPerTitle
            ? LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.playbackPrefs(details: details) })?.rememberedSource
            : nil
        return PlayerViewModel.isPreferredSource(link, remembered: remembered, preferences: UserPreferences.shared.sourcePreferences)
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
        var watcher: Task<Void, Never>?
    }
    private var early: Early?
    /// An early search waiting for the page's dwell.
    private var pendingEarly: (key: String, provider: String, detailsURL: String, task: Task<Void, Never>)?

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
        let key = "\(details.providerKey)|\(details.url)|\(data)"
        if pendingEarly?.key == key { return }
        pendingEarly?.task.cancel()
        pendingEarly = nil
        guard dwell > .zero else {
            startEarlySearch(details, data: data)
            return
        }
        let dwell = dwell
        let task = Task { [weak self] in
            do { try await Task.sleep(for: dwell) } catch { return }
            guard let self, self.pendingEarly?.key == key else { return }
            self.pendingEarly = nil
            self.startEarlySearch(details, data: data)
        }
        pendingEarly = (key, details.providerKey, details.url, task)
    }

    private func startEarlySearch(_ details: DetailsDto, data: String) {
        early?.watcher?.cancel()
        early?.feed.cancel()
        let feed = PrefetchFeed(linksStream(details.providerKey, data))
        var entry = Early(provider: details.providerKey, detailsURL: details.url, data: data, feed: feed,
                          expiresAt: ContinuousClock.now.advanced(by: earlyLifetime))
        // The preferred source's address is looked up as soon as its link is
        // in (PERF-13): one lookup per search, nothing sent to the host.
        let (lookUp, isPreferred) = (lookUpAddress, isPreferred)
        entry.watcher = Task {
            do {
                for try await event in feed.replay() {
                    guard event.type == "link", let link = event.link, isPreferred(link, details),
                          let host = Self.lookupHost(link) else { continue }
                    await lookUp(host)
                    return
                }
            } catch {}
        }
        early = entry
        DaemonLog.client("player.early_search")
    }

    /// The early search for exactly this episode, if it is still fresh. The
    /// caller owns it from now on.
    func takeEarlyLinks(provider: String, detailsURL: String, data: String?) -> PrefetchFeed? {
        // Play pressed before the dwell: the player searches itself.
        if let pending = pendingEarly, pending.provider == provider, pending.detailsURL == detailsURL {
            pending.task.cancel()
            pendingEarly = nil
        }
        guard let early, early.provider == provider, early.detailsURL == detailsURL, early.data == data else { return nil }
        self.early = nil
        early.watcher?.cancel()
        guard ContinuousClock.now < early.expiresAt else {
            early.feed.cancel()
            return nil
        }
        return early.feed
    }

    /// The page closed: the worker stays for `linger`; an early search
    /// nobody took is stopped.
    func pageClosed(_ details: DetailsDto) {
        if let pending = pendingEarly, pending.provider == details.providerKey, pending.detailsURL == details.url {
            pending.task.cancel()
            pendingEarly = nil
        }
        if let early, early.provider == details.providerKey, early.detailsURL == details.url {
            early.watcher?.cancel()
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
        pendingEarly?.task.cancel()
        pendingEarly = nil
        early?.watcher?.cancel()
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

    /// The host whose address is worth looking up for `link`: only a stream
    /// the player opens itself, which uses the system resolver anyway. A
    /// link with credentials plays through the engine's relay and its own
    /// resolver (DNS-over-HTTPS when set), so it is left alone, as are
    /// anything the media policy refuses and addresses that need no lookup.
    static func lookupHost(_ link: StreamLinkDto) -> String? {
        guard (try? MediaResourcePolicy.validate(link)) != nil, !MediaResourcePolicy.carriesCredentials(link),
              !link.isPlaylist, let url = URL(string: link.url), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty,
              host != "localhost", !host.hasSuffix(".localhost"),
              IPv4Address(host) == nil, IPv6Address(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) == nil
        else { return nil }
        return host
    }
}

/// Looks a host's address up through the system resolver, so the player's
/// own lookup a moment later is answered from the cache (PERF-13). Nothing
/// is sent to the host itself; the result is not used.
enum AddressLookup {
    static func warm(_ host: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                var result: UnsafeMutablePointer<addrinfo>?
                var hints = addrinfo()
                hints.ai_socktype = SOCK_STREAM
                if getaddrinfo(host, "443", &hints, &result) == 0, let result { freeaddrinfo(result) }
                continuation.resume()
            }
        }
    }
}
