import Foundation

/// How long an on-demand stream has stood still for want of data lately, and
/// when that is long enough to do something about it.
struct StarvationWatch: Sendable {
    typealias Rules = GiveUpPolicy.Starvation
    typealias Instant = ContinuousClock.Instant

    var rules = Rules()
    /// Counted parts of the current file's ended stalls, oldest first.
    private var spans: [(start: Instant, end: Instant)] = []
    /// When the stall in progress began.
    private(set) var stalledSince: Instant?
    /// The latest load, seek or resume.
    private var disrupted: Instant?

    var isStalled: Bool { stalledSince != nil }

    /// Another file, or the same one from scratch.
    mutating func reset() {
        spans = []
        stalledSince = nil
    }

    /// A load, seek or resume: buffering right after one is expected.
    mutating func noteDisruption(now: Instant = .now) { disrupted = now }

    /// Long enough after a load, seek or resume for its numbers to mean something.
    func isSettled(now: Instant = .now) -> Bool { disrupted.map { now - $0 >= rules.settle } ?? true }

    mutating func stallBegan(now: Instant = .now) { if stalledSince == nil { stalledSince = now } }

    /// How long the stall was; nil when none was in progress.
    mutating func stallEnded(now: Instant = .now) -> Duration? {
        guard let since = stalledSince else { return nil }
        stalledSince = nil
        let start = countedStart(since)
        if now > start { spans.append((start: start, end: now)) }
        spans.removeAll { now - $0.end > rules.window }
        return now - since
    }

    /// Whatever was decided, the next decision needs as much starvation again.
    mutating func startOver(now: Instant = .now) {
        spans = []
        if stalledSince != nil { stalledSince = now }
    }

    mutating func forgetStall() { stalledSince = nil }

    /// Where a stall starts counting: never within `settle` of a disruption.
    private func countedStart(_ start: Instant) -> Instant { disrupted.map { max(start, $0 + rules.settle) } ?? start }

    /// Stalled time within the window (the stall in progress included), and
    /// how long the stall in progress has counted.
    func starved(now: Instant = .now) -> (total: Duration, current: Duration) {
        let from = now - rules.window
        var total = Duration.zero
        for span in spans where span.end > from { total += span.end - max(span.start, from) }
        var current = Duration.zero
        if let stalledSince {
            let start = countedStart(stalledSince)
            if now > start {
                current = now - start
                total += now - max(start, from)
            }
        }
        return (total, current)
    }

    enum Level: Equatable, Sendable {
        case fine
        /// Another source gets ready, in case this goes on.
        case prepare
        /// Enough to leave the source for. The reason, for the log.
        case leave(String)
    }

    func level(now: Instant = .now) -> Level {
        let (total, current) = starved(now: now)
        if current >= rules.long { return .leave("long_stall") }
        if total >= rules.starvedTotal { return .leave("starved") }
        return current >= rules.prepareLong || total >= rules.prepareTotal ? .prepare : .fine
    }

    /// Time until the stall in progress could reach the next level; nil when
    /// none is in progress or the last one is reached.
    func nextCheck(now: Instant = .now) -> Duration? {
        guard isStalled else { return nil }
        let (total, current) = starved(now: now)
        let waits = [rules.long - current, rules.starvedTotal - total, rules.prepareLong - current, rules.prepareTotal - total]
        guard waits[0] > .zero, waits[1] > .zero else { return nil }
        return waits.filter { $0 > .zero }.min()
    }
}
