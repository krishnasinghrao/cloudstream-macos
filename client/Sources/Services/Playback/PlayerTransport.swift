import Foundation

/// Transport seam: lets PlayerViewModel be unit-tested without a
/// live mpv view. `MetalVideoView` conforms. Every call is fire-and-forget —
/// the engine reports resulting state back through property observation.
@MainActor
protocol PlayerTransport: AnyObject {
    func setPlaying(_ play: Bool)
    func togglePlayPause()
    func seek(by seconds: Double)
    func seek(to seconds: Double)
    func setSubtitleDelay(_ seconds: Double)
    func setSpeed(_ speed: Double)
    func toggleMute()
    func setVolume(_ volume: Double)
    func setMuted(_ muted: Bool)
    func selectAudioTrack(_ id: Int64)
    func selectSubtitleTrack(_ id: Int64)
    func setSubtitleStyle(fontSize: Double?, outlineWidth: Double?, textColor: String?, backgroundColor: String?)
    func setAspectRatio(_ ratio: String)
    func setFillsScreen(_ fills: Bool)
    func addSubtitles(_ subtitles: [PlaybackSubtitle])
    func setSubtitleLayout(font: String?, bold: Bool?, shadowOffset: Double?, position: Int?)
    func takeScreenshot(to url: URL)
    /// A clean frame, without subtitles, for the gallery.
    func takeStill(to url: URL)
    func frameStep(forward: Bool)
    func queueNext(url: String, isFile: Bool)
    func cancelQueuedNext()
    /// The model has committed to another file; the outgoing file's events
    /// must no longer reach it.
    func suspendFileEvents()
    /// The playing file's forward buffer, sized for its bitrate.
    func setBufferPlan(_ plan: StreamFit.BufferPlan)
    /// The disk space the playing file may use; nil while it is kept in memory.
    var diskBudget: Int64? { get }
    /// Whether the loading file's host answered; nil when nobody can tell.
    var hasAnswered: Bool? { get }
    /// What the loading file brought so far, as far as anybody counts.
    var receivedBytes: Int64 { get }
    /// How long a busy host asked to be left alone.
    var askedToWait: Duration? { get }
    /// Where the picture is, closer than the clock's four times a second.
    var playhead: Double? { get }
    func shutdown()
}

extension PlayerTransport {
    func suspendFileEvents() {}
    func setBufferPlan(_ plan: StreamFit.BufferPlan) {}
    var diskBudget: Int64? { nil }
    var hasAnswered: Bool? { nil }
    var receivedBytes: Int64 { 0 }
    var askedToWait: Duration? { nil }
    var playhead: Double? { nil }
}

/// One stream load handed to the engine. The representable loads exactly
/// once per `id` — the single load path that makes mirror failover and
/// episode changes race-free.
struct StreamLoadRequest: Equatable {
    let id: Int
    let resource: PlaybackResource
    var url: String { resource.url }
    let headers: [String: String]
    var subtitles: [PlaybackSubtitle]
    let audioTracks: [PlaybackAudio]
    let startAt: Double?
    /// Switch to the entry queued by `queueNext` instead of loading anew.
    var usesQueuedNext = false
    /// ClearKey content key for this stream only.
    var decryption: ClearKeyDto? = nil
    /// The highest HLS variant (bits/s) this connection is known to carry;
    /// nil for the top one.
    var hlsBitrate: Int? = nil
    var languages = TrackSelectionPolicy.Languages()
    var loading = MediaLoading()
}

extension MetalVideoView: PlayerTransport {}
