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
    static let dropRatio = 0.5

    /// A rate (bytes/s) seen from `host` while the player read as fast as it
    /// could. Each host keeps its best recent rate, so ordinary swings do not
    /// lower it; a rate under half of it means the line itself got slower
    /// (another network, a busy evening) and replaces it.
    func record(host: String, bytesPerSecond: Double, now: ContinuousClock.Instant = .now) {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return }
        if let kept = best[host], now - kept.at < maxAge, bytesPerSecond < kept.bytesPerSecond,
           bytesPerSecond >= kept.bytesPerSecond * Self.dropRatio { return }
        best[host] = (bytesPerSecond, now)
    }

    /// `host`'s own best recent rate.
    func rate(of host: String, now: ContinuousClock.Instant = .now) -> Double? {
        guard let kept = best[host], now - kept.at < maxAge else { return nil }
        return kept.bytesPerSecond
    }

    /// The best recent rate of any host but `host` (all hosts when nil);
    /// nil when there is none.
    func bestRate(excluding host: String? = nil, now: ContinuousClock.Instant = .now) -> Double? {
        best = best.filter { now - $0.value.at < maxAge }
        return best.filter { $0.key != host }.map(\.value.bytesPerSecond).max()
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

    /// Download speed over playback speed; below 1 the buffer drains.
    var margin: Double? {
        guard let bitrate, bitrate > 0, let sourceRate, sourceRate > 0 else { return nil }
        return sourceRate * 8 / bitrate
    }

    // MARK: Buffer

    /// What mpv keeps ahead: `demuxer-max-bytes`, `cache-secs` (seconds of
    /// video, whichever limit comes first) and `cache-pause-wait` (how much
    /// is buffered before resuming after a stall).
    struct BufferPlan: Equatable, Sendable {
        var maxBytes: Int
        var readaheadSeconds: Int
        var resumeSeconds: Int

        /// Before the stream's bitrate is known.
        static let standard = BufferPlan(maxBytes: 128 << 20, readaheadSeconds: 30, resumeSeconds: 4)
    }

    /// Never above this, whatever the memory.
    static let bufferCeiling = 1536 << 20

    /// The buffer for this stream on this connection, in seconds of video
    /// rather than bytes. A fast connection needs little; a connection close
    /// to the bitrate needs more to ride out the peaks; one below it keeps
    /// as much as memory allows and waits longer before resuming, so playback
    /// stops seldom instead of every few seconds. Memory caps it at an
    /// eighth of RAM.
    func bufferPlan(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> BufferPlan {
        guard let bitrate, bitrate > 0, let margin else { return .standard }
        let seconds: Int
        switch margin {
        case 2...: seconds = 30
        case 1.5..<2: seconds = 60
        case 1..<1.5: seconds = 120
        default: seconds = 300
        }
        let cap = max(BufferPlan.standard.maxBytes, min(Self.bufferCeiling, Int(min(physicalMemory / 8, UInt64(Int.max)))))
        let wanted = bitrate / 8 * Double(seconds)
        // Whole 64 MiB steps: small swings of the measured bitrate change nothing.
        let step = 64 << 20
        let bytes = min(cap, max(BufferPlan.standard.maxBytes, Int((wanted / Double(step)).rounded(.up)) * step))
        var resume = BufferPlan.standard.resumeSeconds
        if margin < 1 {
            // Waiting W seconds of video plays W / (1 - margin) before the next
            // stall: about 300 s of play between stops, never more than the
            // buffer holds, and a wait of at most 20 s (W / margin): a planned
            // refill must stay well short of the 25 s that reads as a long
            // stall and leaves the source.
            let held = Double(bytes) * 8 / bitrate
            resume = Int(min(20 * margin, held * 0.8, max(4, 300 * (1 - margin))).rounded(.down))
        }
        return BufferPlan(maxBytes: bytes, readaheadSeconds: seconds, resumeSeconds: max(4, resume))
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

    /// The `hls-bitrate` cap that steps an HLS stream playing at `bitrate`
    /// down a variant: what the connection was seen to carry, and never more
    /// than 70 % of what plays now, so a lower variant is picked.
    static func steppedHLSCap(bitrate: Double, networkRate: Double?) -> Int {
        var cap = bitrate * 0.7
        if let networkRate { cap = min(cap, networkRate * 8 / headroom) }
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
