import Foundation

/// Learned source ranking per show (3.5): what worked for this show before
/// moves up, what kept failing moves down. Cheap counters, updated only on
/// play events (PLAY-21).
///
/// Trust order, highest first: the title's hand-picked source (the user's
/// explicit choice always wins), the global source order, the quality
/// setting, then the show's learned ranking, then the extension's order.
/// Learning only orders links the user's own settings leave equal. Avoided
/// sources stay last: avoiding one is an explicit choice too.
///
/// A record is kept per source and quality (`key(_:)`): a source's 720p
/// file starting fast says nothing about its 4K file.
enum SourceLearning {
    /// What happened with a source, and what it is worth.
    enum Signal: String, CaseIterable, Sendable {
        case pickedByHand
        case playedToTheEnd
        case fastStart
        case slowStart
        case switchedAway
        case failed

        var weight: Double {
            switch self {
            case .pickedByHand: 3
            case .playedToTheEnd: 2
            case .fastStart: 1
            case .slowStart: -1
            case .switchedAway: -2
            case .failed: -3
            }
        }
    }

    /// An event's weight halves after this long.
    static let halfLife: TimeInterval = 14 * 24 * 60 * 60
    /// A show's own record reorders nothing before this many events.
    static let minimumEvents = 3
    /// How much a source's record in the extension's other shows counts
    /// here, and its limit either way.
    static let headStartShare = 0.25
    static let headStartLimit = 1.0
    /// Scores at or beyond these read "Usually works" / "Often fails".
    static let worksScore = 3.0
    static let failsScore = -3.0

    /// The learning key of a link: its source and its quality, as
    /// "source@quality" (0 when the quality is unknown).
    static func key(_ link: StreamLinkDto) -> String {
        "\(LinkRanker.sourceKey(link))@\(max(0, link.quality))"
    }

    /// Whether `key` is a per-quality learning key; records from before
    /// learning was kept per quality are not.
    static func isLearningKey(_ key: String) -> Bool {
        guard let at = key.lastIndex(of: "@") else { return false }
        return Int(key[key.index(after: at)...]) != nil
    }

    /// The quality part of a learning key.
    private static func quality(ofKey key: String) -> Substring? {
        key.lastIndex(of: "@").map { key[key.index(after: $0)...] }
    }

    /// One source's counters at one quality for one show.
    struct Record: Sendable, Equatable {
        var sourceKey: String
        /// The stream host it was last seen on: a renamed source still
        /// matches by host.
        var host: String?
        /// The quality it last played well at.
        var quality: Int?
        var score: Double
        var events: Int
        var updatedAt: Date
    }

    /// `score` faded from `updatedAt` to `now`.
    static func decayed(_ score: Double, from updatedAt: Date, to now: Date) -> Double {
        let age = max(0, now.timeIntervalSince(updatedAt))
        return score * pow(0.5, age / halfLife)
    }

    /// The record after one more event.
    static func recording(_ signal: Signal, into record: Record?, sourceKey: String, host: String?, quality: Int?,
                          now: Date) -> Record {
        var next = record ?? Record(sourceKey: sourceKey, host: nil, quality: nil, score: 0, events: 0, updatedAt: now)
        next.score = decayed(next.score, from: next.updatedAt, to: now) + signal.weight
        next.events += 1
        next.updatedAt = now
        next.sourceKey = sourceKey
        if let host { next.host = host }
        if let quality, quality > 0, signal == .playedToTheEnd || signal == .pickedByHand { next.quality = quality }
        return next
    }

    /// The score a show's record counts with now; nil before it has enough
    /// events to reorder anything.
    static func effectiveScore(_ record: Record, now: Date) -> Double? {
        guard record.events >= minimumEvents else { return nil }
        return decayed(record.score, from: record.updatedAt, to: now)
    }

    /// Learned score per learning key (`key(_:)`) for `links`: the show's
    /// own record when it has enough events, else a small head start from
    /// the same extension's other shows. A link whose source has no record
    /// but whose host matches a record, at the same quality, of a source not
    /// offered (a rename) uses that record.
    static func scores(for links: [StreamLinkDto], show: [Record], otherShows: [Record], now: Date) -> [String: Double] {
        let offered = Set(links.map(Self.key))
        var byKey = Dictionary(show.map { ($0.sourceKey, $0) }, uniquingKeysWith: { $0.updatedAt > $1.updatedAt ? $0 : $1 })
        for link in links {
            let key = Self.key(link)
            guard byKey[key] == nil, let host = host(of: link), let quality = Self.quality(ofKey: key),
                  let renamed = show.first(where: {
                      $0.host == host && !offered.contains($0.sourceKey) && Self.quality(ofKey: $0.sourceKey) == quality
                  }) else { continue }
            byKey[key] = renamed
        }
        var result: [String: Double] = [:]
        for key in offered {
            if let record = byKey[key], let score = effectiveScore(record, now: now) {
                result[key] = score
                continue
            }
            let elsewhere = otherShows.filter { $0.sourceKey == key }.compactMap { effectiveScore($0, now: now) }
            guard !elsewhere.isEmpty else { continue }
            let average = elsewhere.reduce(0, +) / Double(elsewhere.count)
            result[key] = min(headStartLimit, max(-headStartLimit, average * headStartShare))
        }
        return result
    }

    /// The picker's label for a source with enough history in this show.
    static func label(_ record: Record?, now: Date) -> String? {
        guard let record, let score = effectiveScore(record, now: now) else { return nil }
        if score >= worksScore { return "Usually works" }
        if score <= failsScore { return "Often fails" }
        return nil
    }

    /// The stream host of a link, lowercased.
    static func host(of link: StreamLinkDto) -> String? {
        URL(string: link.url)?.host(percentEncoded: false)?.lowercased()
    }
}
