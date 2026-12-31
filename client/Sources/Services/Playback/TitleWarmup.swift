import Foundation

/// Looks for the links of what was just pressed (Continue Watching, a saved
/// episode, a suggestion) while the title's page still loads, so the player
/// doesn't wait for one after the other. What to look for is what the library
/// or the page saved last says; the player asks by the page that came, so an
/// outdated guess costs one request and never plays a wrong video.
///
/// One search at a time: another press replaces it.
@MainActor
final class TitleWarmup {
    static let shared = TitleWarmup()

    // Replaced by tests.
    var linksStream: @MainActor (String, String) -> AsyncThrowingStream<LinksStreamEventDto, Error> = {
        DaemonClient.shared.linksStream(provider: $0, data: $1)
    }

    private struct Search {
        let token: UInt64
        var provider: String
        var detailsURL: String
        let data: String
        let feed: PrefetchFeed
    }
    private var search: Search?
    private var lastToken: UInt64 = 0

    /// - Parameter data: the episode's or film's data; nil or empty starts nothing.
    /// - Returns: what `pageLoaded` and `end` name the search by.
    func startSearch(provider: String, detailsURL: String, data: String?) -> UInt64? {
        guard let data, !data.isEmpty else { return nil }
        reset()
        lastToken += 1
        search = Search(token: lastToken, provider: provider, detailsURL: detailsURL, data: data, feed: PrefetchFeed(linksStream(provider, data)))
        DaemonLog.client("player.early_search")
        return lastToken
    }

    /// The page came: the player asks by its provider and address, which may
    /// be written another way than the library has them.
    func pageLoaded(_ token: UInt64?, details: DetailsDto) {
        guard let token, search?.token == token else { return }
        search?.provider = details.providerKey
        search?.detailsURL = details.url
    }

    /// Nothing will play: a search the player didn't take is stopped.
    func end(_ token: UInt64?) {
        if let token, search?.token == token { reset() }
    }

    /// The search for exactly this episode; the caller owns it from now on.
    /// One for anything else is stopped, as the player begins its own.
    func takeEarlyLinks(provider: String, detailsURL: String, data: String?) -> PrefetchFeed? {
        guard let search, search.provider == provider, search.detailsURL == detailsURL, search.data == data else {
            reset()
            return nil
        }
        self.search = nil
        return search.feed
    }

    /// Drops everything (app locked, profile switch, engine restart).
    func reset() {
        search?.feed.cancel()
        search = nil
    }
}
