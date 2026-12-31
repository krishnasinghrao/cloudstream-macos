import Foundation

/// What each host delivered lately, as a stream's start measured it
/// (``HLSScout``): the next stream from there needs no measuring.
///
/// In memory only. A rate older than `maxAge`, or from before the network
/// went away, changed or the Mac slept, no longer describes the connection.
@MainActor
final class ConnectionSpeed {
    static let shared = ConnectionSpeed()

    var maxAge: Duration = .seconds(20 * 60)
    private var rates: [String: (bytesPerSecond: Double, at: ContinuousClock.Instant)] = [:]

    func record(host: String, bytesPerSecond: Double, now: ContinuousClock.Instant = .now) {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return }
        rates[host] = (bytesPerSecond, now)
    }

    func rate(of host: String, now: ContinuousClock.Instant = .now) -> Double? {
        rates[host].flatMap { now - $0.at < maxAge ? $0.bytesPerSecond : nil }
    }

    func reset() { rates = [:] }
}

/// What a link is, and how much of it to buffer. Pure.
enum StreamFit {
    // MARK: Buffer

    /// After a stop to buffer, the video goes on with this much in hand
    /// (`cache-pause-wait`), as the Android app does. The time a slow source
    /// costs is the same with 4 seconds or more, and an uneven one costs about
    /// half with 2, since the wait is no longer than the dip.
    static let resumeSeconds = 2

    /// What mpv keeps ahead: `demuxer-max-bytes`. Only bytes
    /// limit the read-ahead: `cache-secs` is left at mpv's default (about
    /// 1000 hours), so a fast line fills the whole buffer, as 1.2.0 did, and
    /// a source that pauses for a minute is ridden out.
    struct BufferPlan: Equatable, Sendable {
        var maxBytes: Int
        /// How far ahead a video kept on disk loads (``ReadAheadDisk``).
        /// `maxBytes` counts only while it is kept in memory.
        var aheadSeconds = 300
        /// And how much of what was played it keeps there.
        var behindSeconds = 60

        /// Before the stream's bitrate is known.
        static let standard = BufferPlan(maxBytes: 128 << 20)
    }

    /// Never above this, whatever the memory.
    static let bufferCeiling = 1536 << 20

    /// The buffer for a stream of this bitrate (bits/s): a minute of it, never
    /// below the standard 128 MiB nor above an eighth of the memory. On disk
    /// (`diskBudget`) it is ten minutes, as far as they fit.
    static func bufferPlan(bitrate: Double?, physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory, diskBudget: Int64? = nil) -> BufferPlan {
        guard let bitrate, bitrate > 0 else { return .standard }
        var plan = BufferPlan.standard
        if let diskBudget {
            // Whole minutes: small swings of the measured bitrate change nothing.
            let fits = ReadAheadDisk.seconds(of: bitrate, in: diskBudget)
            plan.aheadSeconds = max(60, Int(min(600, fits.ahead) / 60) * 60)
            plan.behindSeconds = max(15, Int(min(120, fits.behind) / 15) * 15)
        }
        let cap = max(plan.maxBytes, min(bufferCeiling, Int(min(physicalMemory / 8, UInt64(Int.max)))))
        // Whole 64 MiB steps, for the same reason.
        let step = 64 << 20
        plan.maxBytes = min(cap, max(plan.maxBytes, Int((bitrate / 8 * 60 / Double(step)).rounded(.up)) * step))
        return plan
    }

    // MARK: Quality

    /// CloudStream's `Qualities.Unknown` is 400, not a picture height: a
    /// link of unknown quality is no step down from 1080p.
    static let unknownQuality = 400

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

}
