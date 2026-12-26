import Foundation

/// Which of a title's links plays: the first one, the one beside a source that
/// stays silent, and the one after a source that failed, was refused or was
/// too slow. The order itself is ``LinkRanker``'s; when a link is given up is
/// ``GiveUpPolicy``'s. Pure, so the rules can be read and tested together.
enum SourceChoice {
    // MARK: Starting

    /// Whether a first link starts playback at once: the title's
    /// remembered source at its quality, the user's first-priority source, or
    /// any source not avoided at or below the quality cap (an unknown quality
    /// counts as below). A link that ranks higher and arrives soon after
    /// still replaces it before the first frame. A Dolby Vision-only stream
    /// waits, since every other stream ranks above it.
    /// A source this show learned "often fails" waits too: a better one may
    /// come.
    static func startsImmediately(_ link: StreamLinkDto, remembered: RememberedSource?, preferences: SourcePreferences,
                                  learnedScore: Double? = nil) -> Bool {
        guard !LinkRanker.isDolbyVisionOnly(link) else { return false }
        let key = LinkRanker.sourceKey(link)
        if let remembered, key == remembered.key, remembered.quality == nil || remembered.quality == link.quality { return true }
        if let learnedScore, learnedScore <= SourceLearning.failsScore { return false }
        if key == preferences.priority.first { return true }
        return !preferences.avoided.contains(key) && (preferences.maxQuality == 0 || link.quality <= preferences.maxQuality)
    }

    /// The title's remembered source or the user's first-priority source:
    /// the link a start is really waiting for.
    static func isPreferredSource(_ link: StreamLinkDto, remembered: RememberedSource?, preferences: SourcePreferences) -> Bool {
        let key = LinkRanker.sourceKey(link)
        return key == remembered?.key || key == preferences.priority.first
    }

    /// The link to load beside one that stays silent at the start: a source on
    /// another host, at the same quality when there is one, and one not set
    /// aside before one that is. Only links after `current` are asked, the
    /// others had their turn.
    /// - Parameter canStandBy: whether a second player can load it.
    static func companion(of current: Int, in links: [StreamLinkDto], failed: Set<String>, setAside: SetAsideHosts,
                          canStandBy: (StreamLinkDto) -> Bool) -> Int? {
        guard links.indices.contains(current) else { return nil }
        let silent = links[current], silentHost = SourceLearning.host(of: silent)
        let candidates = links.indices.filter {
            $0 > current && !failed.contains(links[$0].url) && links[$0].url != silent.url
                && SourceLearning.host(of: links[$0]) != silentHost && canStandBy(links[$0])
        }
        // Rank order decides among equals.
        func cost(_ index: Int) -> Int {
            (setAside.contains(links[index]) ? 2 : 0) + (links[index].quality == silent.quality ? 0 : 1)
        }
        return candidates.min { (cost($0), $0) < (cost($1), $1) }
    }

    // MARK: After a failure

    /// The link to move on to after `current`: the next one in rank order
    /// that has not failed and whose host is not set aside. After a busy site,
    /// another site comes first. Links before `current` were tried already,
    /// after a return to an earlier source, and each would cost a load
    /// deadline to fail again.
    static func nextLink(after current: Int, in links: [StreamLinkDto], failed: Set<String>, busyHost: String?,
                         setAside: SetAsideHosts = SetAsideHosts()) -> Int? {
        let untried = links.indices.filter { $0 > current && !failed.contains(links[$0].url) }
        let elsewhere = busyHost.map { busy in untried.filter { SourceLearning.host(of: links[$0]) != busy } } ?? untried
        return elsewhere.first { !setAside.contains(links[$0]) } ?? elsewhere.first ?? untried.first
    }

    /// Another link of `link`'s source that has not failed, at its quality
    /// when there is one: what a failed pick tries before going back.
    static func untriedSameSourceIndex(as link: StreamLinkDto, in links: [StreamLinkDto], current: Int, failed: Set<String>) -> Int? {
        sameSource(as: link, in: links) { $0 != current && links[$0].url != link.url && !failed.contains(links[$0].url) }
    }

    /// The first link after `current` from the same source as `link`, at its
    /// quality when there is one.
    static func sameSourceIndex(as link: StreamLinkDto, in links: [StreamLinkDto], after current: Int) -> Int? {
        sameSource(as: link, in: links) { $0 > current }
    }

    private static func sameSource(as link: StreamLinkDto, in links: [StreamLinkDto], where wanted: (Int) -> Bool) -> Int? {
        let key = LinkRanker.sourceKey(link)
        let same = links.indices.filter { wanted($0) && LinkRanker.sourceKey(links[$0]) == key }
        return same.first { links[$0].quality == link.quality } ?? same.first
    }

    /// Fresh links first, then the untried mirrors they did not replace; the
    /// links already tried keep their places.
    static func withFreshLinks(_ ranked: [StreamLinkDto], in links: [StreamLinkDto], after current: Int) -> [StreamLinkDto] {
        let split = min(current + 1, links.count)
        return Array(links[..<split]) + ranked + links[split...].filter { !ranked.contains($0) }
    }

    // MARK: While playing

    /// The mirror to leave a starved source for: the first later one on
    /// another host (the same host is likely as slow) that is not set aside,
    /// else the next one.
    static func afterStarving(in links: [StreamLinkDto], current: Int, failed: Set<String> = [],
                              setAside: SetAsideHosts = SetAsideHosts()) -> Int? {
        guard links.indices.contains(current) else { return nil }
        let untried = links.indices.filter { $0 > current && !failed.contains(links[$0].url) }
        let starved = SourceLearning.host(of: links[current])
        let elsewhere = untried.filter { SourceLearning.host(of: links[$0]) != starved }
        return elsewhere.first { !setAside.contains(links[$0]) } ?? elsewhere.first ?? untried.first
    }

    /// What to do about an on-demand stream that starved.
    enum StarvedStep: Equatable, Sendable {
        /// It stays. The reason, for the log.
        case hold(String)
        /// Every source would starve: a lower quality, or it stays for this reason.
        case lowerQuality(orHold: String)
        case change(to: Int)
    }

    /// - Parameter starvedSources: how many sources this play already left.
    static func afterStarvation(_ verdict: StreamFit.Verdict, isOnline: Bool, starvedSources: Int, next: Int?,
                                action: StallAction) -> StarvedStep {
        // Waiting, but the data arrives as fast as it plays: it catches up.
        if verdict == .keepingUp { return .hold("keeping_up") }
        if !isOnline { return .hold("offline") }
        // A measured rate is a lower bound: a fast line learns only the
        // hosts that were slow. So one other source is tried before the
        // connection is blamed; once a source has starved and nothing
        // measured here could carry the stream, another source is no likelier
        // to. After two starved sources the line has plainly slowed, whatever
        // an earlier rate said.
        if (verdict == .connectionSlow && starvedSources >= 1) || starvedSources >= 2 { return .lowerQuality(orHold: "network") }
        // No other source to try: a lower quality of this one is the
        // only thing that helps, whichever is slow.
        guard let next else { return .lowerQuality(orHold: "no_mirror") }
        return action == .never ? .hold("setting") : .change(to: next)
    }

    /// The best quality of a stream in pieces to load it at (bits/s): no more
    /// than its own host has delivered (bytes/s), nor than a step down allows.
    /// Nil, the best there is, until that host is measured. Another host's
    /// rate says nothing about this one: a fast line learns mostly its slow hosts.
    static func hlsBitrateCap(hostRate: Double?, stepped: Int?) -> Int? {
        [hostRate.map { Int($0 * 8 / StreamFit.headroom) }, stepped].compactMap { $0 }.min()
    }
}

/// Hosts that just failed to deliver. For five minutes their links come after
/// the others; none is ever left out.
struct SetAsideHosts: Sendable {
    static let duration: Duration = .seconds(5 * 60)
    private var until: [String: ContinuousClock.Instant] = [:]

    /// Whether a failure says something about the host. A link that is gone or
    /// refused says nothing about the host's other files.
    static func isTheHosts(_ reason: String) -> Bool {
        if ["silent_source", "load_deadline", "starved"].contains(reason) || reason.hasSuffix("/http_429") { return true }
        if let status = reason.range(of: "/http_") { return reason[status.upperBound...].first == "5" }
        return reason.hasPrefix("loading_failed") || reason.hasPrefix("read_failed")
    }

    mutating func add(_ link: StreamLinkDto, now: ContinuousClock.Instant = .now) {
        guard let host = SourceLearning.host(of: link) else { return }
        until = until.filter { $0.value > now }
        until[host] = now + Self.duration
    }

    /// It shows a picture after all.
    mutating func remove(_ link: StreamLinkDto) {
        if let host = SourceLearning.host(of: link) { until[host] = nil }
    }

    func contains(_ link: StreamLinkDto, now: ContinuousClock.Instant = .now) -> Bool {
        SourceLearning.host(of: link).flatMap { until[$0] }.map { $0 > now } ?? false
    }
}
