import Foundation

/// How a start waits for a better link without waiting for nothing.
///
/// The first usable link loads at once. While the search goes on, one that
/// ranks above it takes its place. A first link with the wrong sound or a low
/// quality keeps loading, but its picture is held back for a moment, since the
/// better ones often come right behind it. After the first picture one plainly
/// better link may still get ready behind it and take over, once.
///
/// Pure: it is told what is so, and says what to do and when to ask again.
struct StartGate: Sendable {
    struct Limits: Sendable {
        /// Links come in bursts: a better one is loaded once none has come for this long.
        var quiet: Duration = .milliseconds(300)
        /// How long a picture is held back, from the first link on, when the
        /// quality is merely low. Many titles have no better one.
        var holdForQuality: Duration = .milliseconds(1500)
        /// The same for another language, or words burned into the picture.
        var holdForAudio: Duration = .seconds(3)
        /// From this height on nothing is held back, whatever may still come.
        var goodQuality = 1080
        /// Changes before the first picture. Each is another request to the
        /// sites, and a burst of them is answered with "too many requests".
        var changes = 2
        /// After the first picture, how long a better link may still take over.
        var lateWindow: Duration = .seconds(20)
    }

    /// What there is to say about the link that loads or plays.
    enum Standing: Equatable, Sendable {
        case good, lowQuality, wrongAudio
    }

    struct Facts: Sendable {
        var standing: Standing
        var isSearching: Bool
        /// A link not tried yet ranks above it, for whatever reason.
        var isOutranked: Bool
        /// One of them has a better sound or a higher quality.
        var isPlainlyOutranked: Bool
        /// Its stream is open: loading another in its place would lose that.
        var isOpened = false
        /// Its first picture is there, shown or held back.
        var hasPicture = false
        var isShown = false
        /// A better link is getting ready behind it.
        var isPreparing = false
        /// There is room for that now.
        var canPrepare = false
    }

    enum Step: Equatable, Sendable {
        case nothing
        /// The better link is loaded in place of this one.
        case reload
        /// The better link gets ready behind this one.
        case prepare
        /// The held picture is shown.
        case show
    }

    var limits = Limits()
    let firstLinkAt: ContinuousClock.Instant
    private var lastBetterAt: ContinuousClock.Instant?
    private var shownAt: ContinuousClock.Instant?
    private(set) var changes = 0
    private(set) var hasChangedLate = false

    init(limits: Limits = Limits(), firstLinkAt: ContinuousClock.Instant = .now) {
        self.limits = limits
        self.firstLinkAt = firstLinkAt
    }

    /// A link arrived that ranks above the one that loads.
    mutating func betterLinkArrived(now: ContinuousClock.Instant = .now) { lastBetterAt = now }

    /// Whether the picture of a link would be held back now.
    func holds(_ standing: Standing, isSearching: Bool, now: ContinuousClock.Instant = .now) -> Bool {
        isSearching && now < holdEnd(standing)
    }

    private func holdEnd(_ standing: Standing) -> ContinuousClock.Instant {
        switch standing {
        case .good: firstLinkAt
        case .lowQuality: firstLinkAt + limits.holdForQuality
        case .wrongAudio: firstLinkAt + limits.holdForAudio
        }
    }

    /// Nothing will change any more, whatever arrives.
    func isOver(now: ContinuousClock.Instant = .now) -> Bool {
        hasChangedLate || shownAt.map { now >= $0 + limits.lateWindow } == true
    }

    /// What to do now, and when to ask again if nothing else happens.
    mutating func next(_ facts: Facts, now: ContinuousClock.Instant = .now) -> (step: Step, again: ContinuousClock.Instant?) {
        let settled = facts.isSearching ? lastBetterAt.map { $0 + limits.quiet } ?? now : now
        if facts.isShown {
            let end = (shownAt ?? now) + limits.lateWindow
            shownAt = shownAt ?? now
            guard !hasChangedLate, now < end else { return (.nothing, nil) }
            guard facts.isPlainlyOutranked, !facts.isPreparing else { return (.nothing, end) }
            guard now >= settled else { return (.nothing, settled) }
            guard facts.canPrepare else { return (.nothing, now + .seconds(1)) }
            hasChangedLate = true
            return (.prepare, nil)
        }
        var again: ContinuousClock.Instant?
        // A good one whose stream is open shows its picture any moment now.
        if facts.isOutranked, !facts.isPreparing, changes < limits.changes, !(facts.isOpened && facts.standing == .good) {
            if now >= settled {
                changes += 1
                return (facts.isOpened && facts.canPrepare ? .prepare : .reload, nil)
            }
            again = settled
        }
        guard facts.hasPicture else { return (.nothing, again) }
        let end = holdEnd(facts.standing)
        if now >= end || !facts.isSearching && !facts.isPreparing && again == nil { return (.show, nil) }
        return (.nothing, min(end, again ?? end))
    }
}

/// What one start found and what it played, for the log: whether better links
/// come at all, and how late. Numbers only, no names.
struct StartChoiceLog: Sendable {
    let firstLinkAt: ContinuousClock.Instant
    /// The best link so far, and when it came.
    private(set) var best: StreamLinkDto
    private(set) var bestAt: ContinuousClock.Instant
    private var heldSince: ContinuousClock.Instant?
    private var held: Duration = .zero

    init(best: StreamLinkDto, firstLinkAt: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) {
        (self.best, self.firstLinkAt, bestAt) = (best, firstLinkAt, now)
    }

    mutating func found(_ link: StreamLinkDto, now: ContinuousClock.Instant = .now) { (best, bestAt) = (link, now) }

    /// A picture that was ready is held back, or shown.
    mutating func holds(_ isHeld: Bool, now: ContinuousClock.Instant = .now) {
        if let since = heldSince { held += now - since }
        heldSince = isHeld ? now : nil
    }

    func fields(links: [StreamLinkDto], playing: StreamLinkDto, gate: StartGate, preferences: SourcePreferences) -> [String: String] {
        func milliseconds(_ duration: Duration) -> String { String(Int(duration / .milliseconds(1))) }
        let (best, played) = (LinkFacts(best, title: preferences.title), LinkFacts(playing, title: preferences.title))
        return [
            "links": String(links.count), "sounds": String(Set(links.map { LinkFacts($0, title: preferences.title).version }).count),
            "best": String(best.quality), "best_ms": milliseconds(bestAt - firstLinkAt), "played": String(played.quality),
            "sound": best.version == played.version ? "best" : "other",
            "changes": String(gate.changes), "late": gate.hasChangedLate ? "1" : "0", "held_ms": milliseconds(held),
        ]
    }
}
