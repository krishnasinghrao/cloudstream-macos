import Foundation

/// Where the time of one start goes, from the play request to the first
/// frame (PLAY-13). Every stage is recorded once, as an offset from the
/// request; the whole timeline is logged as one `player.start` event at the
/// first frame. Counts and milliseconds only: no URL, title, host or source
/// name ever goes into it.
struct StartTimeline: Equatable {
    /// How the links of this start were obtained.
    enum Path: String {
        /// Resolved now, link by link.
        case resolved
        /// The next-episode prefetch was still running and was awaited.
        case prefetched
        /// The prefetch had finished: its links were used at once.
        case prepared
        /// A downloaded file.
        case local
        /// The show's page began finding these links before Play (PERF-12).
        case early
    }

    enum Stage: String, CaseIterable {
        /// The extension was asked for links.
        case linksRequested = "links_ms"
        /// The first usable link arrived.
        case firstLink = "first_link_ms"
        /// A link of the user's preferred (or remembered) source arrived.
        case preferredLink = "preferred_ms"
        /// The player was handed a stream to open.
        case loadIssued = "load_ms"
        /// mpv began opening it (its start-file).
        case streamStarted = "started_ms"
        /// The player opened the stream (mpv's file-loaded).
        case streamOpened = "opened_ms"
        /// The first frame was shown.
        case firstFrame = "frame_ms"
    }

    let requestedAt: ContinuousClock.Instant
    var path: Path
    private(set) var offsets: [Stage: Duration] = [:]
    /// Usable links in hand when the player was handed its first stream.
    var linksAtLoad = 0
    /// Challenges the app started while this start was in progress.
    var challenges = 0
    /// Which mirror (1-based) produced the first frame.
    var mirror = 0
    /// This start was already logged as ended (it failed); a first frame
    /// after that (Try Again, a late link) is marked `retried`.
    var ended = false

    init(path: Path, requestedAt: ContinuousClock.Instant = .now) {
        self.path = path
        self.requestedAt = requestedAt
    }

    /// Records `stage` the first time it happens; later calls keep the first.
    mutating func mark(_ stage: Stage, at instant: ContinuousClock.Instant = .now) {
        guard offsets[stage] == nil else { return }
        offsets[stage] = instant - requestedAt
    }

    func offset(_ stage: Stage) -> Duration? { offsets[stage] }

    /// The log fields: each recorded stage in milliseconds, the path and the
    /// counts. A stage that did not happen is left out.
    var fields: [String: String] {
        var fields = [
            "path": path.rawValue,
            "links": String(linksAtLoad),
            "challenges": String(challenges),
            "mirror": String(mirror),
        ]
        if ended { fields["retried"] = "1" }
        for (stage, offset) in offsets {
            fields[stage.rawValue] = String(Int(offset / .milliseconds(1)))
        }
        return fields
    }
}
