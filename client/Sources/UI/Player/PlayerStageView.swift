import AppKit

/// Where the player's pictures are shown. The model asks for a second player
/// through it, and brings that one forward.
@MainActor
protocol PlayerStage: AnyObject {
    /// Loads `request` in a second player behind the first, paused. Nil when
    /// there can't be one.
    func prepareStandby(_ request: StreamLoadRequest) -> (any PlayerTransport)?
    func dropStandby()
    /// The second player takes the first one's place, and the first one ends.
    /// `reports` is what the second one said so far.
    func bringStandbyForward(for request: StreamLoadRequest, telling reports: [PlayerReport])
}

/// The player window's picture: the video that plays, and for a moment a
/// second one behind it that gets ready to take over (StandbySource). Both
/// are whole players of their own; only the first one's reports reach the
/// model as the playing file's.
@MainActor
final class PlayerStageView: NSView, PlayerStage {
    private(set) var main: MetalVideoView
    private(set) var standby: MetalVideoView?
    /// Nil once the window's content is gone.
    private weak var player: PlayerViewModel?
    /// The load the main player has.
    private var loadedID: Int
    private var videoWidth: Int64 = 0
    private var videoHeight: Int64 = 0

    init(player: PlayerViewModel, request: StreamLoadRequest) {
        self.player = player
        loadedID = request.id
        main = MetalVideoView(frame: .zero)
        super.init(frame: .zero)
        show(main, below: nil)
        player.stage = self
        player.videoView = main
        connect(main)
        start(main, with: request)
        settleIn(main)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func show(_ view: MetalVideoView, below other: NSView?) {
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view, positioned: .below, relativeTo: other)
    }

    // MARK: Loading

    /// The model's current load, if the main player doesn't have it yet.
    func update(to request: StreamLoadRequest) {
        if player?.videoView !== main { player?.videoView = main }
        if player?.stage !== self { player?.stage = self }
        guard loadedID != request.id else { return }
        loadedID = request.id
        (videoWidth, videoHeight) = (0, 0)
        // The engine did not start for an earlier request: try again with this one.
        guard main.isInitialized else {
            start(main, with: request)
            settleIn(main)
            return
        }
        main.loadStream(
            resource: request.resource, headers: request.headers, subtitles: request.subtitles, audioTracks: request.audioTracks,
            startAt: request.startAt, usesQueuedNext: request.usesQueuedNext, decryption: request.decryption,
            hlsBitrate: request.hlsBitrate, languages: request.languages, loading: request.loading)
    }

    /// Creates the view's engine with `request` as its first file.
    private func start(_ view: MetalVideoView, with request: StreamLoadRequest) {
        if let player { view.configureInitialAudio(volume: player.volume, muted: player.isMuted) }
        view.setup(
            resource: request.resource, headers: request.headers, subtitles: request.subtitles, audioTracks: request.audioTracks,
            startAt: request.startAt, decryption: request.decryption, hlsBitrate: request.hlsBitrate,
            languages: request.languages, loading: request.loading)
    }

    /// What the user set applies to a new main player too.
    private func settleIn(_ view: MetalVideoView) {
        guard let player else { return }
        player.setRenderer(view.rendererName)
        player.applySubtitleStyle()
        player.applyVideoFill()
        player.applySessionPreferences()
    }

    // MARK: PlayerStage

    func prepareStandby(_ request: StreamLoadRequest) -> (any PlayerTransport)? {
        dropStandby()
        guard main.isInitialized, player != nil else { return nil }
        let view = MetalVideoView(frame: bounds)
        standby = view
        // Behind the first one, which covers all of it: drawn, but not seen.
        show(view, below: main)
        connect(view)
        start(view, with: request)
        guard view.isInitialized, standby === view else {
            if standby === view { dropStandby() }
            return nil
        }
        return view
    }

    func dropStandby() {
        guard let old = standby else { return }
        standby = nil
        end(old)
    }

    func bringStandbyForward(for request: StreamLoadRequest, telling reports: [PlayerReport]) {
        guard let next = standby, let player else { return }
        let old = main
        main = next
        standby = nil
        next.standsBy = false
        loadedID = request.id
        (videoWidth, videoHeight) = (0, 0)
        player.videoView = next
        player.setRenderer(next.rendererName)
        for report in reports { tell(report, of: next) }
        end(old)
    }

    /// The whole view goes: its window closed.
    func end() {
        dropStandby()
        if player?.stage === self { player?.stage = nil }
        if player?.videoView === main { player?.videoView = nil }
        end(main)
        player = nil
    }

    private func end(_ view: MetalVideoView) {
        view.removeFromSuperview()
        // A still asked for just before is answered once mpv's core is gone:
        // filed when its frame was written, else reported lost.
        let id = ObjectIdentifier(view)
        view.shutdown(whenDestroyed: { [weak player] in
            Task { @MainActor in player?.settleUnansweredStills(fromView: id) }
        })
    }

    // MARK: Reports

    private func connect(_ view: MetalVideoView) {
        view.onPropertyChange = { [weak self, weak view] name, value in view.map { self?.heard(.property(name, value), from: $0) } }
        view.onEndOfFile = { [weak self, weak view] in view.map { self?.heard(.endOfFile, from: $0) } }
        view.onPlaybackFailed = { [weak self, weak view] in view.map { self?.heard(.failed($0.lastFailureReason), from: $0) } }
        view.onEngineFailed = { [weak self, weak view] stage in view.map { self?.heard(.engineFailed(stage), from: $0) } }
        view.onCommandReply = { [weak self, weak view] reply in view.map { self?.heard(.reply(reply), from: $0) } }
        view.onTracksChanged = { [weak self, weak view] tracks in view.map { self?.heard(.tracks(tracks), from: $0) } }
        view.onChaptersChanged = { [weak self, weak view] chapters in view.map { self?.heard(.chapters(chapters), from: $0) } }
        view.onPlaybackRestart = { [weak self, weak view] in view.map { self?.heard(.restarted, from: $0) } }
        view.onFileLoaded = { [weak self, weak view] in view.map { self?.heard(.opened, from: $0) } }
        view.onStartFile = { [weak self, weak view] in view.map { self?.heard(.started, from: $0) } }
        view.onQualities = { [weak self, weak view] ladder, playing, rate in
            view.map { self?.heard(.qualities(ladder, playing: playing, rate: rate), from: $0) }
        }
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

    private func heard(_ report: PlayerReport, from view: MetalVideoView) {
        if case .property(let name, let value) = report {
            if name == "time-pos" { view.currentElapsed = value.doubleValue ?? 0 }
            if name == "duration" { view.currentDuration = value.doubleValue ?? 0 }
        }
        if view === main {
            tell(report, of: view)
        } else if view === standby {
            player?.handleStandby(report)
        }
    }

    /// Passes the main player's report on to the model.
    private func tell(_ report: PlayerReport, of view: MetalVideoView) {
        guard let player else { return }
        switch report {
        case .started: player.handleStreamStarted()
        case .opened: player.handleStreamOpened()
        case .restarted: player.handlePlaybackRestart()
        case .tracks(let tracks): player.updateTracks(tracks)
        case .chapters(let chapters): player.updateChapters(chapters)
        case .qualities(let ladder, let playing, let rate): player.handleQualities(ladder, playing: playing, rate: rate)
        case .endOfFile: player.handleEndOfFile()
        case .failed(let reason): player.handlePlaybackError(reason: reason)
        case .engineFailed(let stage): player.handleEngineFailure(stage)
        case .reply(let reply): player.handleCommandReply(reply)
        case .property(let name, let value): tell(name, value, of: view, to: player)
        }
    }

    private func tell(_ name: String, _ value: MpvValue, of view: MetalVideoView, to player: PlayerViewModel) {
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
