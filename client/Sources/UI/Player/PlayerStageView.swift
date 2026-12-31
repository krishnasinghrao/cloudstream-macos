import AppKit

/// The player window's picture: hands the model's loads to the video view, and
/// the view's reports to the model.
@MainActor
final class PlayerStageView: NSView {
    private(set) var main: MetalVideoView
    /// Nil once the window's content is gone.
    private weak var player: PlayerViewModel?
    /// The load the player has.
    private var loadedID: Int
    private var videoWidth: Int64 = 0
    private var videoHeight: Int64 = 0

    init(player: PlayerViewModel, request: StreamLoadRequest) {
        self.player = player
        loadedID = request.id
        main = MetalVideoView(frame: .zero)
        super.init(frame: .zero)
        main.frame = bounds
        main.autoresizingMask = [.width, .height]
        addSubview(main)
        player.videoView = main
        connect(main)
        start(with: request)
        settleIn()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Loading

    /// The model's current load, if the player doesn't have it yet.
    func update(to request: StreamLoadRequest) {
        if player?.videoView !== main { player?.videoView = main }
        guard loadedID != request.id else { return }
        loadedID = request.id
        (videoWidth, videoHeight) = (0, 0)
        // The engine did not start for an earlier request: try again with this one.
        guard main.isInitialized else {
            start(with: request)
            settleIn()
            return
        }
        main.loadStream(
            resource: request.resource, headers: request.headers, subtitles: request.subtitles, audioTracks: request.audioTracks,
            startAt: request.startAt, usesQueuedNext: request.usesQueuedNext, decryption: request.decryption,
            hlsBitrate: request.hlsBitrate, languages: request.languages, loading: request.loading)
    }

    /// Creates the engine with `request` as its first file.
    private func start(with request: StreamLoadRequest) {
        if let player { main.configureInitialAudio(volume: player.volume, muted: player.isMuted) }
        main.setup(
            resource: request.resource, headers: request.headers, subtitles: request.subtitles, audioTracks: request.audioTracks,
            startAt: request.startAt, decryption: request.decryption, hlsBitrate: request.hlsBitrate,
            languages: request.languages, loading: request.loading)
    }

    /// What the user set applies to a new engine too.
    private func settleIn() {
        guard let player else { return }
        player.setRenderer(main.rendererName)
        player.applySubtitleStyle()
        player.applyVideoFill()
        player.applySessionPreferences()
    }

    /// The whole view goes: its window closed.
    func end() {
        if player?.videoView === main { player?.videoView = nil }
        main.removeFromSuperview()
        // A still asked for just before is answered once mpv's core is gone:
        // filed when its frame was written, else reported lost.
        let id = ObjectIdentifier(main)
        main.shutdown(whenDestroyed: { [weak player] in
            Task { @MainActor in player?.settleUnansweredStills(fromView: id) }
        })
        player = nil
    }

    // MARK: Reports

    private func connect(_ view: MetalVideoView) {
        view.onPropertyChange = { [weak self] name, value in self?.heard(name, value) }
        view.onStartFile = { [weak self] in self?.player?.handleStreamStarted() }
        view.onFileLoaded = { [weak self] in self?.player?.handleStreamOpened() }
        view.onPlaybackRestart = { [weak self] in self?.player?.handlePlaybackRestart() }
        view.onEndOfFile = { [weak self] in self?.player?.handleEndOfFile() }
        view.onPlaybackFailed = { [weak self] in
            guard let self else { return }
            player?.handlePlaybackError(reason: main.lastFailureReason)
        }
        view.onEngineFailed = { [weak self] stage in self?.player?.handleEngineFailure(stage) }
        view.onCommandReply = { [weak self] reply in self?.player?.handleCommandReply(reply) }
        view.onTracksChanged = { [weak self] tracks in self?.player?.updateTracks(tracks) }
        view.onChaptersChanged = { [weak self] chapters in self?.player?.updateChapters(chapters) }
        view.onQualities = { [weak self] ladder, playing, rate in self?.player?.handleQualities(ladder, playing: playing, rate: rate) }
        view.onScrollSeek = { [weak self] seconds in
            self?.player?.seek(by: seconds)
            self?.player?.showHUD()
        }
        view.onScrollVolume = { [weak self] delta in
            guard let player = self?.player else { return }
            player.setVolume(player.volume + delta)
            player.showHUD()
        }
    }

    private func heard(_ name: String, _ value: MpvValue) {
        let view = main
        if name == "time-pos" { view.currentElapsed = value.doubleValue ?? 0 }
        if name == "duration" { view.currentDuration = value.doubleValue ?? 0 }
        guard let player else { return }
        switch name {
        case "demuxer-cache-state":
            if case .ranges(let ranges) = value { player.handleSeekableRanges(ranges) }
        case "demuxer-cache-end":
            if let end = value.doubleValue { player.handleCacheEnd(end) }
        case "time-pos":
            // Coarse clock updates only (4 Hz), discontinuities immediately.
            if view.shouldForwardTimePos(now: view.currentElapsed) {
                player.handleProgress(elapsed: view.currentElapsed, duration: view.currentDuration)
            }
        case "duration":
            player.handleProgress(elapsed: view.currentElapsed, duration: view.currentDuration)
        case "pause":
            if let paused = value.boolValue { player.handleEnginePause(paused) }
        case "seekable":
            if let seekable = value.boolValue { player.handleSeekable(seekable) }
        case "paused-for-cache":
            player.handleBuffering(value.boolValue ?? false)
        case "cache-buffering-state":
            player.handleBufferingProgress(value.int64Value ?? 0)
        case "cache-speed":
            if let rate = value.doubleValue { player.handleCacheSpeed(rate) }
        case "demuxer-cache-idle":
            if let idle = value.boolValue { player.handleCacheIdle(idle) }
        case "video-bitrate", "audio-bitrate", "file-bitrate":
            if let rate = value.doubleValue { player.handleBitrate(name, rate) }
        case "volume":
            if let volume = value.doubleValue, volume != player.volume { player.volume = volume }
        case "mute":
            if let muted = value.boolValue, muted != player.isMuted { player.isMuted = muted }
        case "aid":
            if let id = value.int64Value { player.activeAudioTrackId = id }
        case "sid":
            if let id = value.int64Value { player.activeSubtitleTrackId = id }
        case "dwidth", "dheight":
            if name == "dwidth" { videoWidth = value.int64Value ?? 0 } else { videoHeight = value.int64Value ?? 0 }
            if videoWidth > 0, videoHeight > 0 { player.handleVideoSize(width: videoWidth, height: videoHeight) }
            player.updateStreamInfo(name, value)
        default:
            player.updateStreamInfo(name, value)
        }
    }
}
