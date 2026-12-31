import Foundation

/// Which of a title's links plays: the first one, and the one after a source
/// that failed or was refused. The order itself is ``LinkRanker``'s; when a link is given up is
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
        return !preferences.avoided.contains(key) && (LinkRanker.qualityRank(link.quality, cap: preferences.maxQuality).0 != 1)
    }

    /// The title's remembered source or the user's first-priority source:
    /// the link a start is really waiting for.
    static func isPreferredSource(_ link: StreamLinkDto, remembered: RememberedSource?, preferences: SourcePreferences) -> Bool {
        let key = LinkRanker.sourceKey(link)
        return key == remembered?.key || key == preferences.priority.first
    }

    // MARK: After a failure

    /// The link to move on to after `current`: the next one in rank order that
    /// has not failed, on a host that delivers when there is one. Links before
    /// `current` were tried already, after a return to an earlier source, and
    /// each would cost a load deadline to fail again.
    static func nextLink(after current: Int, in links: [StreamLinkDto], failed: Set<String>, failedHosts: Set<String> = []) -> Int? {
        let untried = links.indices.filter { $0 > current && !failed.contains(links[$0].url) }
        return untried.first { !failedHosts.contains(SourceLearning.host(of: links[$0]) ?? "") } ?? untried.first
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

    /// Whether a failure says something about the host. A link that is gone or
    /// refused says nothing about the host's other files.
    static func isTheHosts(_ reason: String) -> Bool {
        if ["silent_source", "load_deadline", "no_data"].contains(reason) || reason.hasSuffix("/http_429") { return true }
        if let status = reason.range(of: "/http_") { return reason[status.upperBound...].first == "5" }
        return reason.hasPrefix("loading_failed") || reason.hasPrefix("read_failed")
    }
}
