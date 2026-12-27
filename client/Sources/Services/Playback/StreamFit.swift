import Foundation

/// How fast this Mac has recently downloaded from each host, learned from
/// the player's own download rate (mpv `cache-speed`) while its reader is
/// busy, never while a full buffer rests: nothing is fetched to measure it. A source is judged against what the *other* hosts delivered,
/// so a slow source is told apart from a slow connection.
///
/// In memory only. A rate older than `maxAge`, or from before the network
/// went away, changed or the Mac slept, no longer describes the connection.
@MainActor
final class ConnectionSpeed {
    static let shared = ConnectionSpeed()

    var maxAge: Duration = .seconds(20 * 60)
    private var best: [String: (bytesPerSecond: Double, at: ContinuousClock.Instant)] = [:]

    /// Below this share of a host's kept rate, a new rate replaces it.
    nonisolated static let dropRatio = 0.5

    /// A rate (bytes/s) seen from `host` while the player read as fast as it
    /// could. Each host keeps its best recent rate, so ordinary swings do not
    /// lower it; a rate under half of it means the line itself got slower
    /// (another network, a busy evening) and replaces it.
    func record(host: String, bytesPerSecond: Double, now: ContinuousClock.Instant = .now) {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return }
        if let kept = best[host], now - kept.at < maxAge, bytesPerSecond < kept.bytesPerSecond,
           bytesPerSecond >= kept.bytesPerSecond * Self.dropRatio { return }
        best[host] = (bytesPerSecond, now)
        best = best.filter { now - $0.value.at < maxAge }
    }

    /// `host`'s own best recent rate.
    func rate(of host: String, now: ContinuousClock.Instant = .now) -> Double? {
        guard let kept = best[host], now - kept.at < maxAge else { return nil }
        return kept.bytesPerSecond
    }

    /// The best recent rate of any host but `host` (all hosts when nil);
    /// nil when there is none.
    /// It is a lower bound on what the connection carries, never a ceiling:
    /// a host is learned only while it is the bottleneck, so a fast line
    /// mostly learns its slow hosts.
    func bestRate(excluding host: String? = nil, now: ContinuousClock.Instant = .now) -> Double? {
        best.filter { $0.key != host && now - $0.value.at < maxAge }.map(\.value.bytesPerSecond).max()
    }

    func reset() { best = [:] }
}

/// One decision table for a stream that waits on its download: whether the
/// source or the connection is too slow, and how much to buffer. Pure, so
/// tests drive it with numbers from 10 Mbit/s to 1 Gbit/s.
struct StreamFit: Equatable {
    /// What the stream plays (bits/s, video + audio); nil until mpv knows.
    var bitrate: Double?
    /// What this source delivers now (bytes/s); nil before any sample.
    var sourceRate: Double?
    /// The best rate other hosts delivered on this connection (bytes/s).
    var networkRate: Double?

    /// Another host must have shown this much more than the stream needs
    /// before the source, not the connection, is blamed.
    static let headroom = 1.2

    enum Verdict: String {
        /// The download outpaces playback: a stall catches up by itself.
        case keepingUp
        /// Other hosts here have delivered enough: another source helps.
        case sourceSlow
        /// Nothing seen on this connection is fast enough for this stream.
        case connectionSlow
        /// Not enough measured to tell.
        case unknown
    }

    var verdict: Verdict {
        guard let bitrate, bitrate > 0, let sourceRate else { return .unknown }
        if sourceRate * 8 >= bitrate { return .keepingUp }
        guard let networkRate else { return .unknown }
        return networkRate * 8 >= bitrate * Self.headroom ? .sourceSlow : .connectionSlow
    }

    /// Whether another source may load beside this one. It takes from the same
    /// line, so not where the line is what is slow, nor while this source still
    /// sends half of what it plays.
    var leavesRoomForAnother: Bool {
        guard verdict != .connectionSlow else { return false }
        guard let bitrate, bitrate > 0, let sourceRate else { return true }
        return sourceRate * 8 < bitrate / 2
    }

    /// Download speed over playback speed; below 1 the buffer drains.
    var margin: Double? {
        guard let bitrate, bitrate > 0, let sourceRate, sourceRate > 0 else { return nil }
        return sourceRate * 8 / bitrate
    }

    // MARK: Buffer

    /// What mpv keeps ahead: `demuxer-max-bytes`, and `cache-pause-wait`
    /// (how much is buffered before resuming after a stall). Only bytes
    /// limit the read-ahead: `cache-secs` is left at mpv's default (about
    /// 1000 hours), so a fast line fills the whole buffer, as 1.2.0 did, and
    /// a source that pauses for a minute is ridden out.
    struct BufferPlan: Equatable, Sendable {
        var maxBytes: Int
        var resumeSeconds: Int
        /// How far ahead a video kept on disk loads (``ReadAheadDisk``).
        /// `maxBytes` counts only while it is kept in memory.
        var aheadSeconds = 300
        /// And how much of what was played it keeps there.
        var behindSeconds = 60

        /// Before the stream's bitrate is known.
        static let standard = BufferPlan(maxBytes: 128 << 20, resumeSeconds: 4)
        /// For a source that gets ready behind another one.
        static let standby = BufferPlan(maxBytes: 64 << 20, resumeSeconds: 4, aheadSeconds: 60)
        /// Loads nothing more: the line belongs to the source that gets ready.
        static let resting = BufferPlan(maxBytes: 1 << 20, resumeSeconds: 4, aheadSeconds: 1)
    }

    /// Never above this, whatever the memory.
    static let bufferCeiling = 1536 << 20

    /// A wait after a stall shorter than this still reads as a refill, not
    /// as a long stall that leaves the source (`StarvationPolicy.long` is 25 s).
    static let longestPlannedRefill = 24.0

    /// The buffer for this stream on this connection, sized from seconds of
    /// video: never below the standard 128 MiB, more when the connection is
    /// close to the stream's bitrate to ride out its peaks, and as much as
    /// memory allows when the connection is below it, with a longer wait
    /// before resuming, so playback stops seldom instead of every few
    /// seconds. Memory caps it at an eighth of RAM. On disk (`diskBudget`)
    /// it is several times that.
    func bufferPlan(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory, diskBudget: Int64? = nil) -> BufferPlan {
        guard let bitrate, bitrate > 0 else { return .standard }
        // Whole minutes: small swings of the measured bitrate change nothing.
        func onDisk(_ seconds: Double) -> Int {
            guard let diskBudget else { return BufferPlan.standard.aheadSeconds }
            return max(60, Int(min(seconds, ReadAheadDisk.seconds(of: bitrate, in: diskBudget).ahead) / 60) * 60)
        }
        let behind = diskBudget.map { max(15, Int(min(120, ReadAheadDisk.seconds(of: bitrate, in: $0).behind) / 15) * 15) }
            ?? BufferPlan.standard.behindSeconds
        guard let margin else {
            return BufferPlan(maxBytes: BufferPlan.standard.maxBytes, resumeSeconds: BufferPlan.standard.resumeSeconds,
                              aheadSeconds: onDisk(Double(BufferPlan.standard.aheadSeconds)), behindSeconds: behind)
        }
        let seconds: Double, aheadSeconds: Int
        switch margin {
        case 2...: (seconds, aheadSeconds) = (30, onDisk(300))
        case 1.5..<2: (seconds, aheadSeconds) = (60, onDisk(600))
        case 1..<1.5: (seconds, aheadSeconds) = (120, onDisk(600))
        // Loads on while the video is paused, for as long as it lacks.
        default: (seconds, aheadSeconds) = (300, onDisk(1800))
        }
        let cap = max(BufferPlan.standard.maxBytes, min(Self.bufferCeiling, Int(min(physicalMemory / 8, UInt64(Int.max)))))
        let wanted = bitrate / 8 * seconds
        // Whole 64 MiB steps: small swings of the measured bitrate change nothing.
        let step = 64 << 20
        let bytes = min(cap, max(BufferPlan.standard.maxBytes, Int((wanted / Double(step)).rounded(.up)) * step))
        var resume = BufferPlan.standard.resumeSeconds
        if margin < 1 {
            // Waiting W seconds of video plays W / (1 - margin) before the next
            // stall: about 300 s of play between stops, never more than the
            // buffer holds. The refill takes W / (the rate now) seconds, and
            // the rate now may be as low as half the kept best before
            // `ConnectionSpeed` replaces it, so W is sized for that rate.
            let held = diskBudget == nil ? Double(bytes) * 8 / bitrate : Double(aheadSeconds)
            let worstMargin = margin * ConnectionSpeed.dropRatio
            resume = Int(min(Self.longestPlannedRefill * worstMargin, held * 0.8, max(4, 300 * (1 - margin))).rounded(.down))
        }
        return BufferPlan(maxBytes: bytes, resumeSeconds: max(4, resume), aheadSeconds: aheadSeconds, behindSeconds: behind)
    }

    // MARK: Head start

    /// Shorter waits aren't worth a word, longer ones no advice.
    static let worthSaying = 20.0...(20 * 60.0)

    /// How long to let the video load before it plays to its end without a
    /// stop, for a source a little slower than the video. Nil when it needs
    /// no wait, or one too long to suggest, or more than may be held ahead.
    func headStart(remaining: Double, ahead: Double, limit: Double) -> Double? {
        guard let margin, margin < 1, margin > 0, remaining.isFinite, remaining > 0, ahead.isFinite else { return nil }
        // Playing R seconds takes R seconds, in which R * margin arrive; the
        // rest must be there before. A tenth more, since no source is steady.
        let missing = (remaining * (1 - margin)) * 1.1
        guard missing <= limit else { return nil }
        let wait = (missing - max(0, ahead)) / margin
        return Self.worthSaying.contains(wait) ? wait : nil
    }

    // MARK: Quality

    /// CloudStream's `Qualities.Unknown` is 400, not a picture height: a
    /// link of unknown quality is no step down from 1080p.
    static let unknownQuality = 400

    static func isKnownQuality(_ quality: Int) -> Bool { quality > 0 && quality != unknownQuality }

    /// An HLS link, whose master playlist may offer lower variants of the
    /// same stream (mpv `hls-bitrate` picks among them).
    static func isAdaptive(_ link: StreamLinkDto) -> Bool {
        if link.type.uppercased() == "M3U8" { return true }
        let path = (URL(string: link.url)?.path ?? link.url).lowercased()
        return path.hasSuffix(".m3u8") || path.hasSuffix(".m3u")
    }

    /// One file, not a list of pieces: what ``MediaLoader`` reads.
    static func isSingleFile(_ link: StreamLinkDto) -> Bool {
        link.type.uppercased() == "VIDEO" && link.audioTracks.isEmpty && !link.isPlaylist && !isAdaptive(link) && !isDASH(link)
    }

    static func isDASH(_ link: StreamLinkDto) -> Bool {
        link.type.uppercased() == "DASH" || (URL(string: link.url)?.path ?? link.url).lowercased().hasSuffix(".mpd")
    }

    /// The `hls-bitrate` cap that steps an HLS stream playing at `bitrate`
    /// down a variant: what this source was seen to deliver, and never more
    /// than 70 % of what plays now, so a lower variant is picked.
    static func steppedHLSCap(bitrate: Double, sourceRate: Double?) -> Int {
        var cap = bitrate * 0.7
        if let sourceRate, sourceRate > 0 { cap = min(cap, sourceRate * 8 / headroom) }
        return max(1, Int(cap))
    }

    /// The link to step down to when the connection cannot carry this one:
    /// the best lower quality expected to fit, else the next lower quality.
    /// A link's bitrate is guessed from picture area (half the lines, about a
    /// quarter of the data); what it really needs is measured once it plays,
    /// and the step repeats if it is still too much. Ties go to the same
    /// source, then the better ranked link. Nil when no lower quality is left.
    static func lowerQualityIndex(in links: [StreamLinkDto], current: Int, excluding failed: Set<String>,
                                  bitrate: Double?, networkRate: Double?) -> Int? {
        guard links.indices.contains(current) else { return nil }
        let quality = links[current].quality
        guard isKnownQuality(quality) else { return nil }
        let lower = links.indices.filter {
            isKnownQuality(links[$0].quality) && links[$0].quality < quality && !failed.contains(links[$0].url)
        }
        // Among equal qualities the same source comes first (it already
        // played), then the better ranked link.
        let source = links[current].source
        func best(_ indices: [Int]) -> Int? {
            indices.max {
                if links[$0].quality != links[$1].quality { return links[$0].quality < links[$1].quality }
                let same0 = links[$0].source == source, same1 = links[$1].source == source
                return same0 != same1 ? same1 : $0 > $1
            }
        }
        if let bitrate, bitrate > 0, let networkRate {
            let fitting = lower.filter {
                let scale = Double(links[$0].quality) / Double(quality)
                return bitrate * scale * scale * headroom <= networkRate * 8
            }
            if let pick = best(fitting) { return pick }
        }
        return best(lower)
    }
}
