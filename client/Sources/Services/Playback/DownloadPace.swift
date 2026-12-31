import Foundation

/// What the player reports about the download of the playing file: how fast it
/// has to be, and whether anything arrives at all. Reset with each load.
struct DownloadPace {
    /// mpv `demuxer-cache-idle`: the buffer is full and the reader rests; nil
    /// until mpv reports it.
    private(set) var isIdle: Bool?
    /// When the reader last started fetching after resting.
    private var busySince: ContinuousClock.Instant?
    /// mpv `video-bitrate` / `audio-bitrate` (bits/s) of the current file.
    private var videoBitrate: Double = 0
    private var audioBitrate: Double = 0
    /// Size over length (bits/s), known as the file opens.
    private var fileBitrate: Double = 0
    /// The newest data in hand (seconds), and when something last arrived.
    private var arrival: (end: Double, at: ContinuousClock.Instant)?

    mutating func reset() { self = DownloadPace() }

    // MARK: Reports

    mutating func noteIdle(_ idle: Bool, now: ContinuousClock.Instant = .now) {
        if idle {
            busySince = nil
        } else if isIdle != false {
            busySince = now
        }
        isIdle = idle
    }

    mutating func noteBitrate(video: Double? = nil, audio: Double? = nil) {
        // mpv measures each second; a variable-bitrate file swings widely.
        func smoothed(_ old: Double, _ new: Double) -> Double { old > 0 ? old * 0.8 + new * 0.2 : new }
        if let video { videoBitrate = smoothed(videoBitrate, video) }
        if let audio { audioBitrate = smoothed(audioBitrate, audio) }
    }

    mutating func noteFileBitrate(_ bitsPerSecond: Double) { fileBitrate = bitsPerSecond }

    mutating func noteCacheEnd(_ end: Double, now: ContinuousClock.Instant = .now) {
        if arrival?.end != end { arrival = (end, now) }
    }

    /// A jump: the wait for data starts over.
    mutating func noteJump(now: ContinuousClock.Instant = .now) { arrival?.at = now }

    // MARK: What follows

    /// What the stream plays; nil until the video's own share is known. mpv
    /// measures that between keyframes, so a video that stalls at its start
    /// has reported its sound alone. Until then a file's average stands in.
    var bitrate: Double? {
        if videoBitrate > 0 { return videoBitrate + audioBitrate }
        return fileBitrate > 0 ? fileBitrate : nil
    }

    /// For how long nothing has arrived although the reader asks for it.
    func silence(now: ContinuousClock.Instant = .now) -> Duration {
        guard isIdle != true, let arrival else { return .zero }
        return now - max(arrival.at, busySince ?? arrival.at)
    }
}
