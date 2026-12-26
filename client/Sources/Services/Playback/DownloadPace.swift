import Foundation

/// How fast the playing file downloads and how fast it has to: what the
/// player reports about one load, and what follows from it for the buffer.
/// Reset with each load.
struct DownloadPace {
    /// How long the reader must have been fetching before its rate counts,
    /// and over how long a rate must hold before it is kept.
    struct Sampling {
        var busyFor: Duration = .seconds(1)
        var span: Duration = .seconds(5)
    }

    static let window: Duration = .seconds(10)

    var sampling = Sampling()

    /// mpv `cache-speed` samples (bytes/s) of the last `window`, and the
    /// newest one before it (it held until the next). `saturated`: read while
    /// the reader fetched as fast as it could.
    private var rates: [(at: ContinuousClock.Instant, bytesPerSecond: Double, saturated: Bool)] = []
    /// mpv `demuxer-cache-idle`; nil until mpv reports it.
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

    mutating func reset() { self = DownloadPace(sampling: sampling) }

    init(sampling: Sampling = Sampling()) { self.sampling = sampling }

    // MARK: Reports

    mutating func noteSpeed(_ bytesPerSecond: Double, now: ContinuousClock.Instant = .now) {
        // Drops samples older than the window, keeping the newest of them: mpv
        // reports a rate only when it changes, so it held into the window.
        let start = now - Self.window
        if let newestOld = rates.lastIndex(where: { $0.at <= start }), newestOld > 0 { rates.removeFirst(newestOld) }
        if rates.count >= 64 { rates.removeFirst() }
        rates.append((at: now, bytesPerSecond: bytesPerSecond, saturated: isSaturated(now: now)))
    }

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

    mutating func noteCacheEnd(_ end: Double, now: ContinuousClock.Instant = .now) {
        if arrival?.end != end { arrival = (end, now) }
    }

    /// A jump: the wait for data starts over.
    mutating func noteJump(now: ContinuousClock.Instant = .now) { arrival?.at = now }

    mutating func noteFileBitrate(_ bitsPerSecond: Double) { fileBitrate = bitsPerSecond }

    // MARK: What follows

    /// What the stream plays; nil until the video's own share is known. mpv
    /// measures that between keyframes, so a video that stalls at its start
    /// has reported its sound alone, and any source keeps up with that. Until
    /// then a file's average stands in.
    var bitrate: Double? {
        if videoBitrate > 0 { return videoBitrate + audioBitrate }
        return fileBitrate > 0 ? fileBitrate : nil
    }

    /// Whether a rate read now says what the line can carry: the reader has
    /// been fetching for a second or more. A full buffer reads only as fast
    /// as playback drains it. Without the property (older mpv), every rate
    /// counts, as before.
    private func isSaturated(now: ContinuousClock.Instant) -> Bool {
        guard let isIdle else { return true }
        guard !isIdle, let busySince else { return false }
        return now - busySince >= sampling.busyFor
    }

    /// Nothing more has arrived for this long, though the reader asks for it.
    static let silence: Duration = .seconds(3)

    /// While its reader waits for a host that sends nothing, mpv goes on
    /// saying the last speed it saw.
    private func isSilent(now: ContinuousClock.Instant) -> Bool {
        guard isIdle != true, let arrival else { return false }
        return now - max(arrival.at, busySince ?? arrival.at) >= Self.silence
    }

    /// The source's sustained rate (bytes/s): the mean of the samples read
    /// flat out, over at least 5 s. A resting reader measures playback, not the line.
    func sustainedRate(now: ContinuousClock.Instant = .now) -> Double? {
        let start = now - Self.window
        let moving = rates.filter { $0.at > start && $0.saturated && $0.bytesPerSecond > 0 }
        guard moving.count >= 3, let first = moving.first, now - first.at >= sampling.span else { return nil }
        return moving.reduce(0) { $0 + $1.bytesPerSecond } / Double(moving.count)
    }

    /// This source's rate over the last `window`, each sample weighted by
    /// how long it held: a rate mpv stopped reporting because it stayed the
    /// same (a stalled download stays at zero) still counts until now.
    func averageRate(now: ContinuousClock.Instant = .now) -> Double? {
        guard let last = rates.last else { return nil }
        if isSilent(now: now) { return 0 }
        let start = now - Self.window
        var weighted = 0.0
        var span = Duration.zero
        for (index, sample) in rates.enumerated() {
            let from = max(sample.at, start)
            let to = index + 1 < rates.count ? rates[index + 1].at : now
            guard to > from else { continue }
            weighted += sample.bytesPerSecond * ((to - from) / .seconds(1))
            span += to - from
        }
        return span > .zero ? weighted / (span / .seconds(1)) : last.bytesPerSecond
    }
}
