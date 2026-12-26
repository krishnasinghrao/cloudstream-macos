import Foundation

/// When a stream with several qualities changes to another one: up once the
/// line has proven faster for a while, down before the video in hand runs out.
/// Pure, so tests drive it with numbers.
struct QualityWatch: Equatable, Sendable {
    struct Rules: Equatable, Sendable {
        /// With less than this in hand, a source slower than the video is left
        /// for a lower quality …
        var lowOnVideo = 12.0
        /// … and with at least this much a faster line is used.
        var enoughVideo = 15.0
        /// How long a quality plays before a better one is tried. It doubles
        /// each time one had to be left again.
        var beforeUp: Duration = .seconds(12)
        var mostBeforeUp: Duration = .seconds(180)
        /// A change just made shows in the numbers only after this.
        var afterChange: Duration = .seconds(5)
        /// No better quality for the last bit of a video.
        var beforeEnd = 30.0
    }

    struct Facts: Equatable, Sendable {
        /// What the source delivers now (bits/s), read as fast as it could.
        var speed: Double?
        /// The best it delivered lately (bits/s).
        var lately: Double?
        /// What the video plays (bits/s), once measured.
        var bitrate: Double?
        /// Seconds of video in hand.
        var ahead = 0.0
        var remaining = Double.infinity
    }

    var rules = Rules()
    /// The quality that plays, by its bandwidth.
    private(set) var current: Int
    /// Qualities the host didn't deliver. They aren't asked for again.
    private(set) var broken: Set<Int> = []
    private var since: ContinuousClock.Instant
    private var beforeUp: Duration

    init(current: Int, rules: Rules = Rules(), now: ContinuousClock.Instant = .now) {
        self.current = current
        self.rules = rules
        since = now
        beforeUp = rules.beforeUp
    }

    mutating func changed(to bandwidth: Int, now: ContinuousClock.Instant = .now) {
        // A better quality that didn't hold is tried again later and later.
        if bandwidth < current { beforeUp = min(beforeUp * 2, rules.mostBeforeUp) }
        current = bandwidth
        since = now
    }

    /// A change that came to nothing: the next one waits its time again, a longer one.
    mutating func gaveUp(now: ContinuousClock.Instant = .now) {
        beforeUp = min(beforeUp * 2, rules.mostBeforeUp)
        since = now
    }

    mutating func failed(_ bandwidth: Int, now: ContinuousClock.Instant = .now) {
        broken.insert(bandwidth)
        since = now
    }

    /// The quality to change to; nil to stay.
    func next(in ladder: HLSLadder, _ facts: Facts, now: ContinuousClock.Instant = .now) -> HLSLadder.Quality? {
        guard let playing = ladder.quality(current), now - since >= rules.afterChange else { return nil }
        // Playlists promise less than their streams need at times, seldom more.
        let correction = max(1, (facts.bitrate ?? 0) / Double(playing.bandwidth))
        let need = Double(playing.bandwidth) * correction
        if let speed = facts.speed, facts.ahead < rules.lowOnVideo, speed < min(need, facts.bitrate ?? need) {
            let lower = ladder.best(for: speed, correction: correction, except: broken)
            return lower.bandwidth < current ? lower : nil
        }
        guard now - since >= beforeUp, facts.ahead >= rules.enoughVideo, facts.remaining > rules.beforeEnd,
              let speed = facts.speed ?? facts.lately else { return nil }
        let better = ladder.best(for: speed, correction: correction, except: broken)
        return better.bandwidth > current ? better : nil
    }
}
