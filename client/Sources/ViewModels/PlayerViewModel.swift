import AppKit
import SwiftUI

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
    func queueNext(url: String, headers: [String: String], isFile: Bool)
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
    /// What the player said was wrong with the loading file, without addresses.
    var complaints: String? { get }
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
    var complaints: String? { nil }
    var hasAnswered: Bool? { nil }
    var receivedBytes: Int64 { 0 }
    var askedToWait: Duration? { nil }
    var playhead: Double? { nil }
}

/// High-frequency playback clock, isolated from `PlayerViewModel` so only the
/// views that actually display time (the scrubber) are invalidated on each
/// tick — not the whole HUD with its menus.
@MainActor
@Observable
final class PlaybackClock {
    fileprivate(set) var elapsed: Double = 0
    fileprivate(set) var duration: Double = 0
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

/// Playback session state: active episode, resolved mirrors, subtitle tracks,
/// transport state, and progress persistence. Owns the player window (via
/// `PlayerWindowController`).
///
/// State flows one way: intents go to the engine; the engine's observed
/// properties are projected back here. Nothing writes engine state back
/// through a SwiftUI binding.
@MainActor
@Observable
final class PlayerViewModel {
    struct Session {
        let details: DetailsDto
        let episode: EpisodeDto?
        /// Order and edition for neighbours, prefetch and autoplay.
        let sequence: PlaybackSequence
        let episodeLabel: String
        var links: [StreamLinkDto]
        var subtitles: [PlaybackSubtitle]
        var selectedLinkIndex: Int
        /// False for trailers and other extras: they must never touch the
        /// title's resume position or watch history.
        var persistsProgress = true
        var localResource: PlaybackResource? = nil
    }

    enum Phase: Equatable {
        case idle
        /// Waiting for the daemon to produce the first playable links.
        case resolving
        /// A stream is loading in the engine (open, probe, initial buffer).
        case loading
        case ready
        /// A live stream stopped and is being reconnected (ADR-0022).
        case recovering
        /// Every mirror failed or resolution produced nothing.
        case failed
    }

    private(set) var session: Session?
    private(set) var phase: Phase = .idle
    /// mpv `paused-for-cache`: network starvation mid-playback.
    private(set) var isBuffering = false
    /// Title shown while the next session resolves (no session yet, or the
    /// previous one is still on screen).
    private(set) var pendingTitle: String?
    private(set) var loadRequest: StreamLoadRequest?

    private(set) var isPlaying = false {
        didSet {
            guard isPlaying != oldValue else { return }
            updateDisplaySleepAssertion()
        }
    }
    /// The error card stopped a video that was meant to play. The user's own
    /// pause is not one: a source that takes over keeps that.
    @ObservationIgnored private var pausedByFailure = false
    /// The user paused, or the sleep timer ran out, while the next session was
    /// being found: it opens paused.
    @ObservationIgnored private var startsPaused = false
    /// `startsPaused` was chosen over the pending window: the `play()` that
    /// takes the window over keeps it.
    @ObservationIgnored private var keepsPendingChoice = false

    // MARK: Live playback (ADR-0022)

    /// What the catalogue says this title is. A live channel has no resume
    /// point, no end to count down to and no watched percentage, whatever
    /// duration its rolling window happens to report.
    private(set) var playbackKind: PlaybackKind = .unknown
    var isLive: Bool { playbackKind == .live }
    /// The part of a live stream that can be seeked: what the player has
    /// cached. Empty for on-demand video, which seeks anywhere.
    private(set) var seekableRanges: [PlaybackRange] = []
    /// Playing at the live position (as opposed to a rewound, earlier one).
    private(set) var isFollowingLive = false
    /// mpv `seekable` for the current file; nil until it reports.
    private(set) var canSeek: Bool?
    var allowsSeeking: Bool { isLive ? !seekableRanges.isEmpty : canSeek != false }

    /// One interruption of a live stream: a deadline and a bounded number of
    /// reconnects, shared by every attempt until playback has been healthy again.
    @ObservationIgnored var recoveryBudget = PlaybackRecoveryBudget()
    /// Every limit after which a link or source is given up, and the order
    /// in which a failed link is handled (GiveUpPolicy). The named limits
    /// below read and write it.
    @ObservationIgnored var giveUp = GiveUpPolicy()
    var recoveryDelay: Duration {
        get { giveUp.liveRecoveryDelay }
        set { giveUp.liveRecoveryDelay = newValue }
    }
    /// Fresh links as one list. Tests that set it get no stream of them.
    @ObservationIgnored var freshLinks: @MainActor (_ provider: String, _ data: String, _ budgetMs: Int) async throws -> LinksResponseDto = {
        try await DaemonClient.shared.links(provider: $0, data: $1, refresh: true, budgetMs: $2)
    } {
        didSet { freshLinksStream = nil }
    }
    /// The same, each as it is found.
    @ObservationIgnored var freshLinksStream: (@MainActor (_ provider: String, _ data: String, _ budgetMs: Int) -> AsyncThrowingStream<LinksStreamEventDto, Error>)? = {
        DaemonClient.shared.linksStream(provider: $0, data: $1, refresh: true, budgetMs: $2)
    }
    /// Opens the player's window; tests that bring their own player leave it out.
    @ObservationIgnored var showWindow: @MainActor (_ player: PlayerViewModel, _ activates: Bool) -> Void = {
        PlayerWindowController.shared.present(player: $0, activates: $1)
    }
    @ObservationIgnored var extractTrailer: @MainActor (_ url: String, _ referer: String?) async throws -> LinksResponseDto = {
        try await DaemonClient.shared.extract(url: $0, referer: $1)
    }
    @ObservationIgnored var inspectManifest: @MainActor (MediaRelayResourceDto) async throws -> MediaManifestDto = {
        try await DaemonClient.shared.inspectManifest($0)
    }
    @ObservationIgnored var isOnline: @MainActor () -> Bool = { ConnectivityMonitor.shared.isOnline }
    /// What this connection has delivered per host. Tests use their own.
    @ObservationIgnored var connectionSpeed = ConnectionSpeed.shared
    /// False just after the Mac woke from sleep.
    @ObservationIgnored var networkSettled: @MainActor () -> Bool = { ConnectivityMonitor.shared.isSettled }
    var wakeRetryDelay: Duration {
        get { giveUp.wakeRetryDelay }
        set { giveUp.wakeRetryDelay = newValue }
    }
    var rateLimitRetryDelay: Duration {
        get { giveUp.rateLimitRetryDelay }
        set { giveUp.rateLimitRetryDelay = newValue }
    }
    @ObservationIgnored private var wakeRetried = false
    @ObservationIgnored private var usualSourceNoted = false
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var liveHealth = PlaybackHealthWindow()
    @ObservationIgnored private var liveVisitRecorded = false
    /// Whether this channel showed a picture since it was opened.
    @ObservationIgnored private var livePlayed = false
    /// How this channel's last load failed, for the message when reconnecting ends.
    @ObservationIgnored private var liveFailure: GiveUpPolicy.FailureKind?
    /// The profile that started the session: a visit is never written into another one.
    @ObservationIgnored private var liveHistoryOwner: LibraryStore.ProfileOperationContext?
    /// The profile active when playback started; aborts progress persistence if active profile changed.
    @ObservationIgnored private var sessionProfileID: UUID?
    /// The user paused: a stopped live stream is reconnected when they play again, not behind their back.
    @ObservationIgnored private var recoveryDeferredByPause = false

    let clock = PlaybackClock()
    var elapsed: Double { clock.elapsed }
    var duration: Double { clock.duration }

    var volume: Double = 100.0
    var isMuted: Bool = false
    private(set) var speed: Double = 1.0
    private(set) var subtitleDelay: Double = 0.0
    private(set) var aspectRatio: String = "-1"
    var activeAudioTrackId: Int64?
    var activeSubtitleTrackId: Int64?
    private(set) var hudVisible = true
    /// Mirrors the player window's fullscreen state (set by the controller's
    /// delegate callbacks) so the HUD can adapt its chrome.
    var isFullScreen = false
    /// The player window is minimized, hidden, on another Space or covered
    /// (set by the controller's delegate callbacks).
    var isOutOfSight = false {
        didSet { if isOutOfSight != oldValue { updateDisplaySleepAssertion(anew: true) } }
    }
    private(set) var isFloatingOnTop = false

    /// Cached at session start — the HUD reads these on every render, and
    /// recomputing them meant linear `EpisodeDto` scans.
    private(set) var hasPreviousEpisode = false
    private(set) var hasNextEpisode = false

    /// User-visible playback failure: one plain line (see `failureMessage`).
    private(set) var error: String?
    /// What actually went wrong, in the words of the extension or the
    /// engine. Logged (player.failed), never shown.
    private(set) var errorDetail: String?
    /// The failure was not the current source's fault (offline, or the
    /// engine did not start): Try Again loads the same source.
    @ObservationIgnored private var failureSparesSource = false
    /// Links of this session that failed or starved, so Try Again goes to
    /// one that has not had its turn yet.
    @ObservationIgnored private var failedLinkURLs: Set<String> = []
    /// Links of this session already tried again after a "too many requests".
    @ObservationIgnored private var rateLimitedLinkURLs: Set<String> = []
    /// The current start is a live channel, before its session exists.
    @ObservationIgnored private var requestedLive = false
    /// What the current start asked for, so Try Again can ask again when
    /// the search itself failed and there is no session yet.
    @ObservationIgnored private var lastPlayRequest: (details: DetailsDto, episode: EpisodeDto?, resumeAt: Double?, localMediaURL: URL?)?
    /// The same for a trailer whose stream could not be found.
    @ObservationIgnored private var lastTrailer: (trailer: TrailerDto, details: DetailsDto)?
    /// The current start has no session of its own yet. One still open belongs
    /// to what played before, which Try Again must not bring back.
    @ObservationIgnored private var awaitsSession = false
    /// False for a start the user did not ask for just now (the next
    /// episode): it leaves the keyboard where it is.
    @ObservationIgnored private var activatesWindow = true
    /// The episode that starts at its saved position without having asked
    /// (`savedPosition`): the player says so once it has started.
    @ObservationIgnored private var announcesResumeOf: String?

    /// Embedded tracks discovered by mpv's `track-list` observation — the only
    /// source of track IDs.
    private(set) var audioTracks: [MpvTrack] = []
    private(set) var subtitleTracks: [MpvTrack] = []

    /// Live view handle for transport commands from HUD / keyboard / media keys.
    /// Not observed: the video view attaches itself from inside SwiftUI's
    /// update pass, and an observed write there re-invalidated the layout
    /// that was running (AppKit reported a constraint-pass fault). Nothing
    /// renders from this handle.
    @ObservationIgnored weak var videoView: (any PlayerTransport)?
    /// Shows the player, and has room for a second one behind it. Without it
    /// every change of source is a plain load.
    @ObservationIgnored weak var stage: (any PlayerStage)?

    /// The player window, when open.
    weak var windowController: PlayerWindowController?

    let preferences = UserPreferences.shared
    /// Timeline thumbnails for the current file (none for live streams).
    let scrubPreviews = ScrubPreviewStore()

    // MARK: Private bookkeeping

    /// Bumped by every `play()` and `close()`; an in-flight resolution whose
    /// generation is stale discards its results.
    @ObservationIgnored private var playGeneration = 0
    /// The current load.
    @ObservationIgnored private var loadRequestCounter = 0
    /// The last number given to a load, the ones that stand by included.
    @ObservationIgnored private var lastLoadNumber = 0
    @ObservationIgnored private var resolutionTask: Task<Void, Never>?
    @ObservationIgnored var linksStream: @MainActor (String, String) -> AsyncThrowingStream<LinksStreamEventDto, Error> = {
        DaemonClient.shared.linksStream(provider: $0, data: $1)
    }
    /// The next episode's links, fetched ahead of time as they arrive (tests replace it).
    @ObservationIgnored var prefetchStream: @MainActor (String, String) -> AsyncThrowingStream<LinksStreamEventDto, Error> = {
        DaemonClient.shared.linksStream(provider: $0, data: $1)
    }
    /// A prefetch a play took over: it keeps feeding that start.
    @ObservationIgnored private var adoptedFeed: PrefetchFeed?
    @ObservationIgnored private var graceTask: Task<Void, Never>?
    var loadDeadline: Duration {
        get { giveUp.loadDeadline }
        set { giveUp.loadDeadline = newValue }
    }
    @ObservationIgnored private var loadDeadlineTask: Task<Void, Never>?
    var silentSourceDeadline: Duration {
        get { giveUp.silentSource }
        set { giveUp.silentSource = newValue }
    }
    @ObservationIgnored private var silentSourceTask: Task<Void, Never>?
    /// The source that gets ready behind this one.
    @ObservationIgnored private(set) var standby: StandbySource?
    @ObservationIgnored private var companionTask: Task<Void, Never>?
    /// How many sources this start tried beside the first.
    @ObservationIgnored private var companionsUsed: (generation: Int, links: Set<String>) = (0, [])
    /// The next load leaves the source that stands by where it is.
    @ObservationIgnored private var keepsStandby = false
    /// The playing source loads nothing more while another one gets ready.
    @ObservationIgnored private var restsForStandby = false
    /// The qualities of the playing stream, best first; empty when it has one.
    private(set) var streamQualities: [HLSLadder.Quality] = []
    /// The one that plays, by its bandwidth.
    private(set) var playingQuality: Int?
    /// The one the user picked for this stream; nil leaves it to the player.
    private(set) var pickedQuality: Int?
    @ObservationIgnored private var ladder: HLSLadder?
    /// The link the ladder belongs to.
    @ObservationIgnored private var qualitiesOf: String?
    @ObservationIgnored private var qualityWatch: QualityWatch?
    /// Hosts that failed in the last minutes.
    @ObservationIgnored private var setAside = SetAsideHosts()
    /// The load request whose stream opened (mpv's file-loaded).
    @ObservationIgnored private var openedLoad: Int?
    /// Extractor keep-alive owned by the active link.
    @ObservationIgnored var startVerifier: @MainActor (_ source: String, _ extractorData: String) async throws -> String?
        = { try await DaemonClient.shared.startExtractorVerifier(source: $0, extractorData: $1) }
    @ObservationIgnored var stopVerifier: @MainActor (_ jobID: String) async -> Void
        = { await DaemonClient.shared.stopExtractorVerifier(jobId: $0) }
    @ObservationIgnored var verifierRetryDelays: [Duration] = [.seconds(2), .seconds(8)]
    /// Keeps the title's extension worker running while the player is open,
    /// so the next episode, a refresh or a retry doesn't wait for it to start
    /// again.
    @ObservationIgnored var pinWorker: @MainActor (_ provider: String) async throws -> String?
        = { try await DaemonClient.shared.pinWorker(provider: $0) }
    @ObservationIgnored var unpinWorker: @MainActor (_ pinID: String) async -> Void
        = { await DaemonClient.shared.unpinWorker(pinId: $0) }
    @ObservationIgnored private var workerPin: (provider: String, token: UInt64, id: String?)?
    @ObservationIgnored private var workerPinToken: UInt64 = 0
    @ObservationIgnored private var verifierToken: UInt64 = 0
    @ObservationIgnored private var verifierJobID: String?
    @ObservationIgnored private var verifierTask: Task<Void, Never>?
    /// Per-resource transport for a split stream whose audio needs different
    /// headers than its video, owned by the active load.
    @ObservationIgnored var registerRelay: @MainActor ([MediaRelayResourceDto]) async throws -> DaemonClient.MediaRelaySession
        = { try await DaemonClient.shared.registerMediaRelay($0) }
    @ObservationIgnored var revokeRelay: @MainActor (_ sessionID: String) async -> Void
        = { await DaemonClient.shared.revokeMediaRelay(sessionID: $0) }
    @ObservationIgnored private var relayToken: UInt64 = 0
    @ObservationIgnored private var relaySessionID: String?
    @ObservationIgnored private var relayTask: Task<Void, Never>?
    @ObservationIgnored private var resolution: Resolution?
    /// Why the last search for sources found none.
    @ObservationIgnored private var emptyLookup: EmptyLookup?
    private static let noStreams = "No resolvable streams for this episode"
    @ObservationIgnored private var hudHideTask: Task<Void, Never>?
    @ObservationIgnored private var hudHideDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var seekTarget: Double?
    @ObservationIgnored private var lastPersistedAt: Double = 0
    /// This session has shown a picture or moved. Until then it has no
    /// position of its own to save over a stored one.
    @ObservationIgnored private var showedPlayback = false
    /// Where the user moved on from the credits: every later save of this
    /// session from there on is that of a finished episode too.
    @ObservationIgnored private var creditsFinishedAt: Double?
    /// The saved position this session could not go back to: it plays from
    /// the start instead (see `restartKeepsPosition`).
    @ObservationIgnored private var unreachedResume: Double?
    @ObservationIgnored private var prefetchIssued = false
    /// Prepared links that expired before the preload window were fetched again (once per file).
    @ObservationIgnored private var prefetchRenewed = false
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    /// "All mirrors failed" while links are still arriving: the next one is tried.
    @ObservationIgnored private var awaitingLateCandidate = false
    @ObservationIgnored nonisolated(unsafe) private var displaySleepActivity: (any NSObjectProtocol)?
    /// Resume position of the current load until the engine confirms the
    /// source can seek there.
    @ObservationIgnored private var pendingResumeCheck: Double?
    /// When the current play request (first play or episode change) began.
    @ObservationIgnored private var playRequestedAt: ContinuousClock.Instant?
    /// Where the time of the start in progress goes.
    @ObservationIgnored private var startTimeline: StartTimeline?
    /// The solver's challenge count when that start began.
    @ObservationIgnored private var startChallengeBase = 0
    /// The last start that reached its first frame (tests, diagnostics).
    @ObservationIgnored private(set) var lastStartTimeline: StartTimeline?
    /// The last start that ended without a first frame, and how (tests).
    @ObservationIgnored private(set) var lastEndedStart: (outcome: String, fields: [String: String])?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    /// Short, non-blocking status message (e.g. a source that cannot resume).
    private(set) var notice: String?

    /// A gallery still being written (ADR-0024): its ID, what it shows and
    /// whose gallery it belongs to.
    private struct PendingStill {
        let id: String
        let capture: GalleryCapture
        let owner: LibraryStore.ProfileOperationContext
        let storeName: String
        /// The video view asked to write it; its replies end with it.
        let viewID: ObjectIdentifier
        /// Told once the still is filed or lost (an MCP client waiting for it).
        var completion: (@MainActor @Sendable (Result<GalleryStillSummary, any Error>) -> Void)? = nil
    }

    @ObservationIgnored private var pendingStills: [URL: PendingStill] = [:]
    @ObservationIgnored private var savedStillTask: Task<Void, Never>?
    /// The still just saved, while its Add to Board button shows over the video.
    private(set) var savedStillID: String?

    // MARK: Skip, up next, per-title memory, sleep timer

    /// Named chapters of the current file (mpv `chapter-list`).
    private(set) var chapters: [MpvChapter] = []
    /// Skippable intro/recap/credits windows for the current file.
    private(set) var skipSegments: [SkipSegment] = []
    /// The segment the playhead is inside — drives the "Skip Intro" pill.
    private(set) var activeSkip: SkipSegment?

    struct UpNext: Equatable {
        let episode: EpisodeDto
        let label: String
        let title: String?
        let posterUrl: String?
        let total: Double
    }

    /// "Up Next" card while the next-episode countdown runs.
    private(set) var upNext: UpNext?
    /// Seconds left on the countdown (only the card reads it).
    private(set) var upNextRemaining: Double = 0
    @ObservationIgnored private var upNextDismissed = false
    @ObservationIgnored private var upNextTask: Task<Void, Never>?

    enum SleepTimer: Equatable {
        case endOfEpisode
        case at(Date)
    }

    private(set) var sleepTimer: SleepTimer?
    @ObservationIgnored private var sleepTask: Task<Void, Never>?

    /// The title's playback memory, loaded at session start, with what the
    /// user chose since.
    @ObservationIgnored private(set) var titlePrefs: TitlePlaybackSnapshot?
    /// Load request whose tracks already received the remembered languages.
    @ObservationIgnored private var trackPrefsAppliedForLoad: Int?

    var startSwitchWindow: Duration {
        get { giveUp.startSwitchWindow }
        set { giveUp.startSwitchWindow = newValue }
    }
    /// A session that had to start over leaves the saved position alone until
    /// it has played this long: a short look must not cost the place.
    static let restartKeepsPosition: Double = 300
    /// Progress persistence cadence.
    static let progressPersistInterval: Double = 15
    /// Fraction of runtime after which the next episode's links are warmed.
    static let prefetchThreshold: Double = 0.8
    /// ...but no earlier than this many seconds before the end. From then on
    /// it is also opened ahead (`queueNextEpisodeIfDue`).
    static let prefetchLeadTime: Double = 300

    var activeLink: StreamLinkDto? {
        guard let session else { return nil }
        let index = session.selectedLinkIndex
        return session.links.indices.contains(index) ? session.links[index] : session.links.first
    }

    /// Title for the window / HUD, preferring the session being resolved.
    var displayTitle: String {
        if let pendingTitle { return pendingTitle }
        guard let session else { return "Player" }
        return session.details.isSeries || !session.persistsProgress
            ? "\(session.details.name) — \(session.episodeLabel)"
            : session.details.name
    }

    /// Whether anything (a session or a resolution) is active.
    var isActive: Bool { session != nil || phase != .idle }

    // MARK: - Pending presentation

    /// Opens the window on its spinner before the title's details are known
    /// (resume from Home, Dock, menu bar): the click is answered at once
    /// instead of after a provider round trip. Returns a token for
    /// `isPending` / `endPending`, or nil when a session is already on screen
    /// — then the existing window just comes forward.
    func beginPending(title: String) -> Int? {
        guard session == nil else {
            showWindow(self, true)
            return nil
        }
        playGeneration += 1
        cancelResolution()
        error = nil
        pendingTitle = title
        phase = .resolving
        // A pause pressed over this first spinner is for the title it opens.
        awaitsSession = true
        startsPaused = false
        keepsPendingChoice = true
        showWindow(self, true)
        return playGeneration
    }

    /// False once the user closed the pending window or started something else.
    func isPending(_ token: Int) -> Bool { playGeneration == token }

    /// Closes a pending window that never reached `play()` (details failed,
    /// the request was cancelled or went stale).
    func endPending(_ token: Int) {
        guard playGeneration == token else { return }
        close()
    }

    deinit {
        if let activity = displaySleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    // MARK: - Play

    func play(
        details: DetailsDto,
        episode: EpisodeDto?,
        resumeAt: Double? = nil,
        preferences: UserPreferences,
        localMediaURL: URL? = nil,
        activates: Bool = true,
    ) async {
        noteLoadEnded(shown: false)
        // The prefetch already resolved this episode (and mpv may hold its
        // first seconds): use that instead of resolving it again.
        let prepared = nextEpisodeLinks.flatMap { prepared in
            prepared.provider == details.providerKey && prepared.detailsURL == details.url
                && prepared.data == episode?.data && ContinuousClock.now < prepared.expiresAt ? prepared : nil
        }
        // The prefetch of exactly this episode is still running: wait for it
        // rather than cancel it and resolve the same links again.
        let prefetched: PrefetchFeed? = prepared == nil && localMediaURL == nil ? prefetch.flatMap { prefetch in
            prefetch.generation == playGeneration && prefetch.provider == details.providerKey
                && prefetch.detailsURL == details.url && prefetch.data == episode?.data ? prefetch.feed : nil
        } : nil
        // The show's page already began finding this episode's links.
        let early: PrefetchFeed? = prepared == nil && localMediaURL == nil && prefetched == nil
            ? takeEarlyLinks(details.providerKey, details.url, episode?.data ?? details.movieData) : nil
        let pending = prefetched ?? early
        playGeneration += 1
        let generation = playGeneration
        awaitsSession = true
        if !keepsPendingChoice { startsPaused = false }
        keepsPendingChoice = false
        activatesWindow = activates
        lastTrailer = nil
        // Another title or episode: an earlier switch that failed is given up.
        if transitionTargetEpisode?.data != episode?.data { transitionTargetEpisode = nil }
        playRequestedAt = .now
        beginStartTimeline(localMediaURL != nil ? .local : prepared != nil ? .prepared
            : prefetched != nil ? .prefetched : early != nil ? .early : .resolved)
        cancelResolution()
        cancelLiveRecovery()
        // The previous link is being replaced: its keep-alive ends now, not
        // when the new session's first load is issued.
        releaseVerifier()
        releaseRelay()
        loadDeadlineTask?.cancel()
        silentSourceTask?.cancel()
        companionTask?.cancel()
        dropStandby()
        if prefetched == nil {
            cancelPrefetch()
        } else {
            prefetchTask?.cancel()
            prefetchTask = nil
            prefetch = nil
        }
        cancelUpNext(dismissed: false)
        resetStallTracking()
        wakeRetried = false
        usualSourceNoted = false
        // The prefetch of this episode keeps running: this start reads it.
        adoptedFeed = pending

        if session != nil {
            videoView?.setPlaying(false)
            persistProgress(notify: true)
        }

        let label: String
        let dataString: String?
        if let episode {
            label = Self.episodeLabel(for: episode, fallbackIndex: details.episodes.firstIndex(of: episode))
            dataString = episode.data
        } else {
            label = "Movie"
            dataString = details.movieData
        }

        error = nil
        errorDetail = nil
        pendingTitle = details.isSeries ? "\(details.name) — \(label)" : details.name
        requestedLive = PlaybackKind.catalogue(details.type) == .live
        lastPlayRequest = (details, episode, resumeAt, localMediaURL)

        // Local playback (Downloaded Titles): the file path is the stream —
        // no daemon /links resolution.
        if let localMediaURL {
            let resource: PlaybackResource
            do { resource = try .authorizedLocal(localMediaURL) }
            catch { fail(error.localizedDescription); return }
            let link = StreamLinkDto(url: resource.url, name: "Local File", source: "local", quality: 0, type: "video",
                                     drm: DownloadService.shared.savedKey(for: localMediaURL))
            startSession(
                generation: generation,
                details: details,
                episode: episode,
                label: label,
                links: [link],
                // Subtitle sidecars saved next to the download.
                subtitles: DownloadService.sidecarSubtitles(for: localMediaURL),
                resumeAt: resumeAt,
                localResource: resource,
            )
            return
        }

        guard let dataString, !dataString.isEmpty else {
            fail("This title has no playable stream data")
            return
        }
        // Offline: said at once, instead of a search that can only fail
        // and count against the sources.
        if !isOnline() {
            fail("Offline: nothing was searched for.")
            return
        }
        holdWorker(provider: details.providerKey)

        if let prepared, localMediaURL == nil {
            noteLinksInHand(prepared.links, details: details)
            startSession(generation: generation, details: details, episode: episode, label: label,
                         links: prepared.links, subtitles: prepared.subtitles, resumeAt: resumeAt)
            return
        }

        // Open the window immediately with a "Finding streams…" state: the
        // user sees progress and every failure.
        phase = .resolving
        showWindow(self, activatesWindow)

        let task = Task { [weak self] () -> Void in
            guard let self else { return }
            // Starts from the links the prefetch already has and takes the
            // rest as they arrive; a prefetch that ends with nothing usable
            // falls back to resolving the episode now.
            if let pending {
                let inHand = pending.links.count
                DaemonLog.client("player.prefetch", fields: [
                    "reason": early != nil ? "early" : "adopted", "links": String(inHand),
                ])
                if await self.resolveLinks(
                    generation: generation, details: details, episode: episode, label: label, data: dataString,
                    resumeAt: resumeAt, events: pending.replay(), failsWhenEmpty: false, inHand: inHand,
                ) {
                    return
                }
                guard generation == self.playGeneration, !Task.isCancelled else { return }
            }
            let asked = ContinuousClock.now
            if await self.resolveLinks(
                generation: generation, details: details, episode: episode, label: label, data: dataString,
                resumeAt: resumeAt, failsWhenEmpty: false,
            ) {
                return
            }
            guard generation == self.playGeneration, !Task.isCancelled else { return }
            let empty = self.emptyLookup ?? EmptyLookup(detail: Self.noStreams)
            guard self.isOnline(), empty.isWorthAnotherLook(after: ContinuousClock.now - asked, within: self.giveUp.quickEmptyLookup) else {
                self.fail(empty.detail, lookup: empty)
                return
            }
            DaemonLog.client("player.lookup_again", fields: ["code": empty.code ?? "-"])
            do { try await Task.sleep(for: self.giveUp.emptyLookupWait) } catch { return }
            guard generation == self.playGeneration, !Task.isCancelled else { return }
            await self.resolveLinks(
                generation: generation,
                details: details,
                episode: episode,
                label: label,
                data: dataString,
                resumeAt: resumeAt,
            )
        }
        resolutionTask = task
        await withTaskCancellationHandler { await task.value } onCancel: {
            task.cancel()
            Task { @MainActor [weak self] in
                guard let self, self.playGeneration == generation else { return }
                self.close()
            }
        }
    }

    /// Starts a session from links that are already resolved (deep links,
    /// tests) — the same session path as daemon resolution.
    func playResolved(
        details: DetailsDto,
        episode: EpisodeDto?,
        links: [StreamLinkDto],
        subtitles: [SubtitleDto] = [],
        resumeAt: Double? = nil,
        persistsProgress: Bool = true,
        label: String? = nil,
    ) {
        guard !links.isEmpty else { return }
        playGeneration += 1
        awaitsSession = false
        // Not the title a pending window was opened for.
        if keepsPendingChoice { startsPaused = false }
        keepsPendingChoice = false
        activatesWindow = true
        lastTrailer = nil
        // Links handed in directly (deep links, trailers): not a timed start.
        endStartTimeline("replaced")
        startTimeline = nil
        cancelResolution()
        cancelLiveRecovery()
        cancelPrefetch()
        cancelUpNext(dismissed: false)
        error = nil
        errorDetail = nil
        requestedLive = false
        lastPlayRequest = nil
        if session != nil {
            videoView?.setPlaying(false)
            persistProgress(notify: true)
        }
        let label = label ?? episode.map { Self.episodeLabel(for: $0, fallbackIndex: details.episodes.firstIndex(of: $0)) } ?? "Movie"
        startSession(
            generation: playGeneration,
            details: details,
            episode: episode,
            label: label,
            links: links,
            subtitles: subtitles,
            resumeAt: resumeAt,
            persistsProgress: persistsProgress,
        )
    }

    /// Plays a title's trailer: raw trailers load directly; others go
    /// through the daemon's extractors (YouTube & co.). Trailers never
    /// record progress.
    func playTrailer(_ trailer: TrailerDto, for details: DetailsDto) async {
        let links: [StreamLinkDto]
        let subtitles: [SubtitleDto]
        if trailer.raw {
            links = [StreamLinkDto(url: trailer.url, name: "Trailer", source: "trailer", quality: 0, type: "video", headers: trailer.requestHeaders)]
            subtitles = []
        } else {
            playGeneration += 1
            let generation = playGeneration
            cancelResolution()
            // What was playing stops here, as for any other start: the
            // extraction can take a while, and it can fail.
            cancelLiveRecovery()
            releaseVerifier()
            releaseRelay()
            loadDeadlineTask?.cancel()
            silentSourceTask?.cancel()
            companionTask?.cancel()
            dropStandby()
            cancelPrefetch()
            cancelUpNext(dismissed: false)
            resetStallTracking()
            if session != nil {
                videoView?.setPlaying(false)
                persistProgress(notify: true)
            }
            error = nil
            errorDetail = nil
            requestedLive = false
            lastPlayRequest = nil
            lastTrailer = (trailer, details)
            awaitsSession = true
            startsPaused = false
            keepsPendingChoice = false
            pendingTitle = "\(details.name) — Trailer"
            phase = .resolving
            showWindow(self, true)
            do {
                let response = try await extractTrailer(trailer.url, trailer.referer)
                // The user closed the window or started something else meanwhile.
                guard generation == playGeneration else { return }
                // One entry the policy refuses must not cost the others.
                links = response.links.filter { (try? MediaResourcePolicy.validate($0)) != nil }
                subtitles = response.subtitles.filter { (try? PlaybackSubtitle.remote($0)) != nil }
            } catch {
                guard generation == playGeneration else { return }
                fail("Couldn't load the trailer: \(error.localizedDescription)")
                return
            }
            guard !links.isEmpty else {
                fail("No playable stream found for this trailer")
                return
            }
        }
        playResolved(details: details, episode: nil, links: links, subtitles: subtitles, persistsProgress: false, label: "Trailer")
    }

    /// In-flight progressive resolution for one `play()` generation.
    private struct Resolution {
        let generation: Int
        let details: DetailsDto
        let episode: EpisodeDto?
        let label: String
        let resumeAt: Double?
        var links: [StreamLinkDto] = []
        var subtitles: [SubtitleDto] = []
        var started = false
        /// The source this start would rather have: the title's remembered
        /// one, else the first in the user's order.
        var usualSource: String?
        /// When playback started, while a better link may still replace the
        /// one loading; nil once the first frame shows or the user picks a
        /// mirror.
        var switchWindowStart: ContinuousClock.Instant?
        /// A start switches to a better link at most once.
        var switched = false
    }

    /// Consumes the progressive `/links/stream`. Playback starts on the
    /// first link that may start at once, else after the grace window or at
    /// `done`, with the best link collected so far; later links and
    /// subtitles join the live session's mirror list and subtitle menu, and
    /// one that ranks higher can still replace the start.
    /// - Parameters:
    ///   - events: the link events to read; the extension is asked when nil.
    ///   - failsWhenEmpty: when false, events that end without a usable link
    ///     return false instead of showing the error, so the caller can
    ///     resolve again (an adopted prefetch, a quick empty answer);
    ///     `emptyLookup` says why.
    ///   - inHand: how many link events `events` replays at once because
    ///     they are already in hand (an early search or a prefetch): they are
    ///     ranked together before the first load, instead of the first one
    ///     starting and each better one replacing it.
    /// - Returns: false only in that case.
    @discardableResult
    private func resolveLinks(
        generation: Int,
        details: DetailsDto,
        episode: EpisodeDto?,
        label: String,
        data: String,
        resumeAt: Double?,
        events: AsyncThrowingStream<LinksStreamEventDto, Error>? = nil,
        failsWhenEmpty: Bool = true,
        inHand: Int = 0,
    ) async -> Bool {
        resolution = Resolution(generation: generation, details: details, episode: episode, label: label, resumeAt: resumeAt)
        resolutionStreaming = true
        startTimeline?.mark(.linksRequested)
        defer { if generation == playGeneration { resolutionStreaming = false } }
        // A usable first link starts at once instead of after the grace
        // period that collects alternatives.
        let remembered = preferences.rememberPlaybackPerTitle
            ? LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.playbackPrefs(details: details) })?.rememberedSource
            : nil
        let sourcePreferences = preferences.sourcePreferences
        loadLearnedSources(details)
        resolution?.usualSource = remembered?.key ?? sourcePreferences.priority.first
        var firstRejection: String?
        var linkEvents = 0
        emptyLookup = nil
        func foundNothing(_ why: EmptyLookup) -> Bool {
            emptyLookup = why
            guard failsWhenEmpty else { return false }
            fail(why.detail, lookup: why)
            return true
        }

        do {
            for try await event in events ?? linksStream(details.providerKey, data) {
                guard generation == playGeneration, !Task.isCancelled else { return true }
                let started = resolution?.started == true
                switch event.type {
                case "link":
                    guard let link = event.link else { continue }
                    linkEvents += 1
                    // One unusable link never ends playback: the others may play.
                    do { try MediaResourcePolicy.validate(link) }
                    catch {
                        firstRejection = firstRejection ?? error.localizedDescription
                        // The last link in hand was unusable: start from the ones before it.
                        if !started, inHand > 0, linkEvents == inHand {
                            startFromLinksInHand(generation: generation, remembered: remembered, preferences: sourcePreferences)
                        }
                        continue
                    }
                    startTimeline?.mark(.firstLink)
                    if SourceChoice.isPreferredSource(link, remembered: remembered, preferences: sourcePreferences) {
                        startTimeline?.mark(.preferredLink)
                    }
                    if started {
                        appendCandidate(link)
                        switchToBetterStartIfNeeded(link, generation: generation)
                    } else {
                        resolution?.links.append(link)
                        // The links in hand arrive together: rank them as one
                        // batch before the first load.
                        guard linkEvents >= inHand else { continue }
                        if linkEvents == inHand {
                            startFromLinksInHand(generation: generation, remembered: remembered, preferences: sourcePreferences)
                            continue
                        }
                        let learned = learnedScores(for: [link])[SourceLearning.key(link)]
                        if SourceChoice.startsImmediately(link, remembered: remembered, preferences: sourcePreferences, learnedScore: learned) {
                            startResolvedSessionIfNeeded(generation: generation)
                        } else if graceTask == nil {
                            let wait = giveUp.betterFirstLinkWait
                            graceTask = Task { [weak self] in
                                try? await Task.sleep(for: wait)
                                guard !Task.isCancelled else { return }
                                self?.startResolvedSessionIfNeeded(generation: generation)
                            }
                        }
                    }
                case "subtitle":
                    guard let subtitle = event.subtitle else { continue }
                    // A malformed subtitle is dropped; it is never a reason not to play.
                    guard (try? PlaybackSubtitle.remote(subtitle)) != nil else { continue }
                    if started {
                        appendLateSubtitle(subtitle)
                    } else {
                        resolution?.subtitles.append(subtitle)
                    }
                case "error":
                    if !started, resolution?.links.isEmpty ?? true {
                        return foundNothing(event.failures?.first.map(EmptyLookup.init)
                            ?? EmptyLookup(detail: event.error ?? "The extension failed to resolve streams"))
                    }
                case "done":
                    if !started, resolution?.links.isEmpty ?? true, let failure = event.failures?.first {
                        return foundNothing(EmptyLookup(failure))
                    }
                default:
                    break
                }
                if event.type == "done" { break }
            }
        } catch {
            guard generation == playGeneration, !Task.isCancelled else { return true }
            if resolution?.started != true, resolution?.links.isEmpty ?? true {
                return foundNothing(EmptyLookup(detail: error.localizedDescription))
            }
        }

        guard generation == playGeneration, !Task.isCancelled else { return true }
        graceTask?.cancel()
        graceTask = nil
        if resolution?.started != true {
            if resolution?.links.isEmpty ?? true {
                guard foundNothing(EmptyLookup(detail: firstRejection ?? Self.noStreams)) else { return false }
            } else {
                startResolvedSessionIfNeeded(generation: generation)
            }
        }
        noteUsualSourceIfMissing(searchDone: true)
        return true
    }

    /// The links that were in hand are all in: start at once when one of them
    /// may start at once (the ranking then picks the best of them), else
    /// after the grace window, as for links that arrive one by one.
    private func startFromLinksInHand(generation: Int, remembered: RememberedSource?, preferences: SourcePreferences) {
        let links = resolution?.links ?? []
        guard !links.isEmpty else { return }
        let learned = learnedScores(for: links)
        if links.contains(where: {
            SourceChoice.startsImmediately($0, remembered: remembered, preferences: preferences, learnedScore: learned[SourceLearning.key($0)])
        }) {
            startResolvedSessionIfNeeded(generation: generation)
        } else if graceTask == nil {
            let wait = giveUp.betterFirstLinkWait
            graceTask = Task { [weak self] in
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled else { return }
                self?.startResolvedSessionIfNeeded(generation: generation)
            }
        }
    }

    // MARK: - Start timeline

    private func beginStartTimeline(_ path: StartTimeline.Path) {
        endStartTimeline("replaced")
        startTimeline = StartTimeline(path: path)
        startChallengeBase = WebViewSolverService.shared.startedCount
    }

    /// A start that ends before its first frame (it failed, was closed, or
    /// another play replaced it) is logged once as `player.start_ended`, so
    /// the start figures count the starts that never played as well as
    /// those that did. A start that fails and then plays (Try Again, or a
    /// link that arrived late) is logged at its first frame with `retried`.
    private func endStartTimeline(_ outcome: String) {
        guard var timeline = startTimeline, !timeline.ended else { return }
        timeline.ended = true
        timeline.mirror = session.map { $0.selectedLinkIndex + 1 } ?? 0
        timeline.challenges = WebViewSolverService.shared.startedCount - startChallengeBase
        startTimeline = timeline
        var fields = timeline.fields
        fields.removeValue(forKey: "retried")
        fields["outcome"] = outcome
        fields["ms"] = String(Int((ContinuousClock.now - timeline.requestedAt) / .milliseconds(1)))
        DaemonLog.client("player.start_ended", fields: fields)
        lastEndedStart = (outcome, fields)
    }

    /// Links that arrived all at once (a finished or awaited prefetch).
    private func noteLinksInHand(_ links: [StreamLinkDto], details: DetailsDto) {
        guard !links.isEmpty else { return }
        startTimeline?.mark(.firstLink)
        let remembered = preferences.rememberPlaybackPerTitle
            ? LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.playbackPrefs(details: details) })?.rememberedSource
            : nil
        if links.contains(where: { SourceChoice.isPreferredSource($0, remembered: remembered, preferences: preferences.sourcePreferences) }) {
            startTimeline?.mark(.preferredLink)
        }
    }

    /// mpv began the file the player was handed (its start-file): the time
    /// before it is the app's, the time after it until `handleStreamOpened`
    /// is the network and mpv's probing of the stream.
    func handleStreamStarted() {
        guard phase == .loading else { return }
        startTimeline?.mark(.streamStarted)
    }

    /// mpv opened the stream the player was handed (its file-loaded).
    func handleStreamOpened() {
        guard phase == .loading else { return }
        openedLoad = loadRequestCounter
        startTimeline?.mark(.streamOpened)
        // The user jumped while it loaded, when the player could not.
        if !isLive, canSeek != false, abs(intendedStart - (loadRequest?.startAt ?? 0)) > 1 { videoView?.seek(to: intendedStart) }
    }

    /// Before the first frame, within `startSwitchWindow` of the start, a
    /// link that ranks above the one loading replaces it without a notice:
    /// nothing has played yet. The replaced link stays as an untried mirror,
    /// and the title's remembered source is not changed. Once per
    /// start: every switch is another request to the sites, and a burst of
    /// them is answered with "too many requests".
    private func switchToBetterStartIfNeeded(_ link: StreamLinkDto, generation: Int) {
        guard let pending = resolution, pending.generation == generation, let windowStart = pending.switchWindowStart,
              ContinuousClock.now - windowStart < startSwitchWindow, phase == .loading,
              let session, session.localResource == nil,
              !pending.switched,
              let index = session.links.firstIndex(of: link), index > session.selectedLinkIndex else { return }
        let current = session.selectedLinkIndex
        let remembered = titlePrefs?.rememberedSource
        guard rankLinks([session.links[current], link], remembered: remembered).first == link else { return }
        var links = session.links
        links.remove(at: index)
        links.insert(link, at: current)
        let untried = rankLinks(Array(links[(current + 1)...]), remembered: remembered)
        self.session?.links = Array(links[...current]) + untried
        resolution?.switched = true
        DaemonLog.client("player.start_switched", fields: ["ms": String(Int((ContinuousClock.now - windowStart) / .milliseconds(1)))])
        failover(to: current, startAt: pending.resumeAt ?? 0)
    }

    private func startResolvedSessionIfNeeded(generation: Int) {
        guard var pending = resolution, pending.generation == generation, generation == playGeneration,
              !pending.started, !pending.links.isEmpty
        else { return }
        pending.started = true
        pending.switchWindowStart = ContinuousClock.now
        resolution = pending
        graceTask?.cancel()
        graceTask = nil
        startSession(
            generation: generation,
            details: pending.details,
            episode: pending.episode,
            label: pending.label,
            links: pending.links,
            subtitles: pending.subtitles,
            resumeAt: pending.resumeAt,
        )
    }

    private func startSession(
        generation: Int,
        details: DetailsDto,
        episode: EpisodeDto?,
        label: String,
        links: [StreamLinkDto],
        subtitles: [SubtitleDto],
        resumeAt: Double?,
        persistsProgress: Bool = true,
        localResource: PlaybackResource? = nil,
    ) {
        pendingFailures = []
        learningLoad = nil
        failedLinkURLs = []
        rateLimitedLinkURLs = []
        pickedSource = nil
        guard generation == playGeneration else { return }
        let validatedSubtitles: [PlaybackSubtitle]
        do {
            if let localResource {
                guard localResource.origin == .authorizedLocal, links.count == 1,
                      links[0].url == localResource.url, links[0].headers.isEmpty,
                      links[0].audioTracks.isEmpty, links[0].playlist.isEmpty else {
                    throw MediaResourcePolicy.Rejection.unauthorizedLocalFile
                }
                validatedSubtitles = try subtitles.map {
                    try .authorizedLocal($0, file: URL(fileURLWithPath: $0.url))
                }
            } else {
                for link in links { try MediaResourcePolicy.validate(link) }
                validatedSubtitles = try subtitles.map(PlaybackSubtitle.remote)
            }
        } catch { fail(error.localizedDescription); return }
        cancelLiveRecovery()
        // Trailers, extras and downloaded files are finite whatever the title is.
        playbackKind = localResource == nil && persistsProgress ? PlaybackKind.catalogue(details.type) : .vod
        liveVisitRecorded = false
        livePlayed = false
        liveFailure = nil
        liveHistoryOwner = isLive ? try? LibraryStore.shared.captureProfileOperation() : nil
        sessionProfileID = ProfileStore.shared.activeID
        seekableRanges = []
        awaitingLateCandidate = false
        titlePrefs = persistsProgress && preferences.rememberPlaybackPerTitle
            ? LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.playbackPrefs(details: details) })
            : nil
        // User source priority + quality cap; stable for ties.
        // The mirror picked for this title before goes first, then what the
        // show learned.
        loadLearnedSources(details, persistsProgress: persistsProgress)
        let ordered = rankLinks(links, remembered: titlePrefs?.rememberedSource)
        // Trailers, extras and local files would fill the editor with names
        // nobody ranks.
        if persistsProgress, localResource == nil {
            preferences.noteSources(links, providerID: details.providerKey)
        }

        session = Session(
            details: details,
            episode: episode,
            sequence: PlaybackSequence(details: details, containing: episode),
            episodeLabel: label,
            links: ordered,
            subtitles: SubtitleSelection.attachable(
                remote: validatedSubtitles.filter { $0.resource.origin != .authorizedLocal },
                local: validatedSubtitles.filter { $0.resource.origin == .authorizedLocal },
                wanted: wantedSubtitleLanguages),
            selectedLinkIndex: 0,
            persistsProgress: persistsProgress,
            localResource: localResource,
        )
        if let started = session { session?.subtitles += SubtitleFinder.shared.savedSubtitles(for: started) }
        pendingTitle = nil
        awaitsSession = false
        transitionTargetEpisode = nil
        claimedEpisodeData = nil
        error = nil
        progressFailureShown = false
        showedPlayback = false
        creditsFinishedAt = nil
        unreachedResume = nil
        refreshEpisodeNeighbours()

        // A live channel is joined at its live position, never at a stored one.
        let start = isLive ? 0 : max(0, resumeAt ?? 0)
        clock.elapsed = start
        // The timeline reflects the media itself: unknown until the engine
        // reports it. Provider runtime metadata is a display label, not a
        // playback duration.
        clock.duration = 0
        seekTarget = nil
        lastPersistedAt = start
        prefetchIssued = false
        prefetchRenewed = false
        nextEpisodeLinks = nil
        audioTracks = []
        subtitleTracks = []
        activeAudioTrackId = nil
        activeSubtitleTrackId = nil
        resetPerFileState()
        if volume <= 0 || videoView == nil { volume = preferences.lastVolume > 0 ? preferences.lastVolume : 100 }
        applySessionPreferences()

        let opensPaused = startsPaused
        startsPaused = false
        let announcesResume = start > 1 && announcesResumeOf != nil && announcesResumeOf == episode?.data
        announcesResumeOf = nil
        guard issueLoad(link: ordered[0], startAt: start > 1 ? start : nil) else { return }
        setPlaying(!opensPaused)
        updateDisplaySleepAssertion()
        showHUD()
        if announcesResume { showNotice("Resumed at \(WatchProgressPolicy.timestamp(start))") }

        showWindow(self, activatesWindow)

        NowPlayingService.shared.installCommands(
            onPlay: { [weak self] in self?.setPlaying(true) },
            onPause: { [weak self] in self?.setPlaying(false) },
            onToggle: { [weak self] in self?.togglePlayPause() },
            onSeek: { [weak self] seconds in self?.seek(to: seconds) },
            onSkip: { [weak self] seconds in self?.seek(by: seconds) },
            onNextEpisode: { [weak self] in self?.playNextEpisode() },
            onPreviousEpisode: { [weak self] in self?.playPreviousEpisode() },
        )
        updateNowPlaying()
    }

    /// Clears everything tied to one file (chapters, skip, up next).
    private func resetPerFileState() {
        resetStallTracking()
        chapters = []
        skipSegments = []
        activeSkip = nil
        cancelUpNext(dismissed: false)
        trackPrefsAppliedForLoad = nil
    }

    /// Speed, subtitle offset and volume for a session: the title's memory
    /// when there is one, otherwise neutral values, and what else a fresh
    /// engine does not know. Called at session start and when a fresh video
    /// view appears.
    func applySessionPreferences() {
        let targetSpeed = titlePrefs?.speed ?? 1
        let targetDelay = titlePrefs?.subtitleDelay ?? 0
        speed = targetSpeed
        subtitleDelay = targetDelay
        videoView?.setSpeed(targetSpeed)
        videoView?.setSubtitleDelay(targetDelay)
        videoView?.setVolume(volume)
        // A fresh engine starts unmuted: without this a muted session came
        // back at full volume whenever its video view was rebuilt.
        videoView?.setMuted(isMuted)
        if aspectRatio != "-1" { videoView?.setAspectRatio(aspectRatio) }
        // A fresh engine also starts playing.
        if !isPlaying { videoView?.setPlaying(false) }
    }

    /// Hands one load to the engine through `loadRequest`.
    @discardableResult
    private func issueLoad(link: StreamLinkDto, startAt: Double?) -> Bool {
        let startAt = isLive ? nil : startAt
        intendedStart = startAt ?? 0
        liveHealth.interrupt()
        seekableRanges = []
        isFollowingLive = isLive
        canSeek = nil
        // From here the playing file is the outgoing one, also while a relay
        // registers or SwiftUI has yet to hand the new load to the engine.
        videoView?.suspendFileEvents()
        if keepsStandby { keepsStandby = false } else { dropStandby() }
        loadRequestCounter = newLoadNumber()
        learnLoadIssued(link)
        // A relay belongs to one load; this one replaces it.
        releaseRelay()
        do {
            if let local = session?.localResource {
                commitLoad(resource: local, audioTracks: [], link: link, startAt: startAt)
            } else {
                let remote = try Self.loadPlan(for: link)
                commitLoad(resource: remote.resource, audioTracks: try remote.audioTracks.map(PlaybackAudio.remote), link: link, startAt: startAt)
            }
            return true
        } catch MediaResourcePolicy.Rejection.unsupportedSplitHeaders {
            beginRelayedLoad(link: link, startAt: startAt)
            return true
        } catch MediaResourcePolicy.Rejection.credentialedStream {
            beginRelayedLoad(link: link, startAt: startAt)
            return true
        } catch {
            return skipUnloadable(link: link, startAt: startAt, error: error)
        }
    }

    private func commitLoad(resource: PlaybackResource, audioTracks: [PlaybackAudio], link: StreamLinkDto, startAt: Double?,
                            headers: [String: String]? = nil) {
        // The preloaded entry is used only for exactly the link it was made
        // for, from the start; any other load replaces it.
        let usesQueued = queuedNext.map {
            $0.data == session?.episode?.data && $0.link == link && $0.url == resource.url && (startAt ?? 0) <= 1 && audioTracks.isEmpty
        } ?? false
        queuedNext = nil
        if usesQueued { DaemonLog.client("player.preload_used") }
        var request = streamRequest(number: loadRequestCounter, resource: resource, audioTracks: audioTracks, link: link, startAt: startAt, headers: headers)
        request.usesQueuedNext = usesQueued
        begin(request, link: link)
        // The keep-alive belongs to this link only: a mirror switch or a new
        // episode replaces it. Trailers and local files have none.
        ownVerifier(for: session?.localResource == nil && session?.persistsProgress == true ? link : nil)
    }

    private func newLoadNumber() -> Int {
        lastLoadNumber += 1
        return lastLoadNumber
    }

    private func streamRequest(number: Int, resource: PlaybackResource, audioTracks: [PlaybackAudio], link: StreamLinkDto, startAt: Double?,
                               headers: [String: String]? = nil) -> StreamLoadRequest {
        let isFile = !isLive && StreamFit.isSingleFile(link)
        let cap = hlsBitrateCap(for: link)
        return StreamLoadRequest(
            id: number,
            resource: resource,
            headers: headers ?? link.headers,
            subtitles: session?.subtitles ?? [],
            audioTracks: audioTracks,
            startAt: startAt,
            decryption: link.drm,
            hlsBitrate: cap,
            languages: TrackSelectionPolicy.languages(
                remembered: titlePrefs, preferredSubtitleLanguages: preferences.preferredSubtitleLanguages,
                autoSelectSubtitles: preferences.autoSelectSubtitles),
            loading: MediaLoading(isFile: isFile, moreConnections: preferences.usesMoreConnections, aheadOnDisk: isFile,
                                  // A live channel can't change its quality later, so it starts as the player chooses.
                                  hls: !isLive && link.drm == nil && StreamFit.isAdaptive(link) ? HLSPlan(
                                      isCertain: true, rate: SourceLearning.host(of: link).flatMap { connectionSpeed.rate(of: $0) },
                                      ceiling: currentHLSStep(for: link.url)?.cap,
                                      wanted: qualitiesOf == link.url ? pickedQuality : nil) : nil),
        )
    }

    /// `request` is the playing file from here on; what belonged to the last
    /// one is gone.
    private func begin(_ request: StreamLoadRequest, link: StreamLinkDto, isNewQuality: Bool = false, after age: Duration = .zero) {
        if startTimeline?.offset(.loadIssued) == nil {
            startTimeline?.linksAtLoad = session?.links.count ?? 0
            startTimeline?.mark(.loadIssued)
        }
        chapters = []
        skipSegments = []
        activeSkip = nil
        trackPrefsAppliedForLoad = nil
        carriedSound = nil
        carriedSubtitle = nil
        pendingLocalSubtitleSelection = SubtitleFinder.shared.chosenFile(for: session, pending: pendingLocalSubtitleSelection)
        loadRequest = request
        forgetQualities(unless: link)
        appliedBufferPlan = .standard
        loggedBufferBytes = appliedBufferPlan.maxBytes
        // Exactly what the player loads: a relayed stream's resource is the
        // relay and its headers are empty, so credentials never reach the
        // preview decoder's direct connection. A live stream has no fixed
        // timeline to preview.
        // Another quality of the same stream has the same previews.
        if !isNewQuality {
            scrubPreviews.configure(source: isLive ? nil : ScrubPreviewSource(
                id: request.id, resource: request.resource, headers: request.headers, decryption: request.decryption))
        }
        bufferedUntil = nil
        pendingResumeCheck = request.startAt
        phase = .loading
        isBuffering = false
        bufferingPercent = nil
        resetStallTracking()
        noteDisruption()
        updatePreviewPace()
        armLoadDeadline(for: loadRequestCounter, after: age)
    }

    /// A mirror the player cannot load is skipped like a failed one; the
    /// reason is shown only when no other mirror is left.
    private func skipUnloadable(link: StreamLinkDto, startAt: Double?, error: any Error) -> Bool {
        loadRequest = nil
        if let session, session.links.indices.contains(session.selectedLinkIndex + 1),
           session.links[session.selectedLinkIndex] == link {
            DaemonLog.client("player.mirror_unsupported", fields: ["mirror": String(session.selectedLinkIndex + 1)])
            failedLinkURLs.insert(link.url)
            // What failover reports, not whether a load request exists: a relayed
            // mirror registers its relay first and has none yet.
            return failover(to: session.selectedLinkIndex + 1, startAt: startAt)
        }
        fail(error.localizedDescription)
        return false
    }

    // MARK: - Split-stream relay

    /// Loads a split stream through the engine's relay, so the video and
    /// each audio track are requested with their own headers. The load is
    /// issued when the relay addresses arrive; a registration that returns
    /// after the load was replaced is revoked instead of used.
    private func beginRelayedLoad(link: StreamLinkDto, startAt: Double?) {
        // The current request stays: clearing it unmounted the video view and
        // rebuilt the whole engine for every relayed mirror or episode.
        phase = .loading
        isBuffering = false
        // A registration that never answers must not spin forever either.
        armLoadDeadline(for: loadRequestCounter)
        let token = relayToken
        let ordered = Self.preferredAudioOrder(link.audioTracks)
        let segments = link.isPlaylist ? link.playlist : []
        // A segment list has no single video address: each segment and each
        // audio track is its own relayed resource, with the link's headers on
        // the link's origin only.
        let resources = segments.isEmpty
            ? MediaResourcePolicy.relayResources(video: link.url, headers: link.headers, orderedAudio: ordered)
            : Array(MediaResourcePolicy.relayResources(video: link.url, headers: link.headers,
                                                       orderedAudio: segments.map { AudioTrackDto(url: $0) } + ordered).dropFirst())
        let (register, revoke) = (registerRelay, revokeRelay)
        relayTask = Task { [weak self] in
            do {
                // Shielded: even a cancelled relayTask (close) receives the
                // session, so the stale check below revokes it instead of the
                // engine keeping an orphaned session.
                let registration = Task { try await register(resources) }
                let relay = try await registration.value
                guard let self, self.relayToken == token else {
                    await revoke(relay.sessionID)
                    return
                }
                self.relaySessionID = relay.sessionID
                // The engine adds each resource's own headers; the player sends none.
                if segments.isEmpty {
                    let resource = try PlaybackResource.split(video: link.url, orderedAudio: ordered, relayed: relay.urls)
                    self.commitLoad(resource: resource, audioTracks: [], link: link, startAt: startAt, headers: [:])
                } else {
                    guard relay.urls.count == segments.count + ordered.count else { throw MediaResourcePolicy.Rejection.invalidPlaylist }
                    let resource = try PlaybackResource.playlist(Array(relay.urls.prefix(segments.count)))
                    let audio = try zip(ordered, relay.urls.dropFirst(segments.count)).map { track, url in
                        try PlaybackAudio.remote(AudioTrackDto(url: url, label: track.label, language: track.language))
                    }
                    self.commitLoad(resource: resource, audioTracks: audio, link: link, startAt: startAt, headers: [:])
                }
            } catch {
                guard let self, self.relayToken == token else { return }
                DaemonLog.client("player.relay_unavailable")
                // Fail closed: a credentialed stream is never loaded natively instead.
                let reason: MediaResourcePolicy.Rejection = MediaResourcePolicy.carriesCredentials(link) && link.audioTracks.isEmpty
                    ? .credentialedStream : .unsupportedSplitHeaders
                _ = self.skipUnloadable(link: link, startAt: startAt, error: reason)
            }
        }
    }

    /// A new engine generation is verified. Relay sessions live in the engine,
    /// so a stream read through the relay is registered again with the new
    /// engine and resumed where it was, instead of failing on dead URLs.
    ///
    /// A stream that is not relayed but keeps its link alive through an
    /// extractor verifier gets a new keep-alive job: the old one ended with
    /// the old engine. The relayed branch gets one through
    /// failover → commitLoad. Downloads keep their behaviour: a link that dies
    /// fails over and is resolved again.
    func engineReconnected() {
        // The old engine's pin went with it: pin again on the new one.
        if let provider = workerPin?.provider {
            workerPin = nil
            holdWorker(provider: provider)
        }
        guard let session, session.links.indices.contains(session.selectedLinkIndex) else { return }
        if relaySessionID != nil {
            relaySessionID = nil // gone with the old engine: nothing to revoke
            if isLive, !isPlaying {
                // Nothing reconnects behind a pause (ADR-0022): the next Play does.
                recoveryDeferredByPause = true
                return
            }
            DaemonLog.client("player.relay_reestablished")
            failover(to: session.selectedLinkIndex, startAt: elapsed)
            return
        }
        let link = session.links[session.selectedLinkIndex]
        guard let data = link.extractorData, !data.isEmpty, session.localResource == nil, session.persistsProgress else { return }
        verifierJobID = nil // the old engine's job is gone: never send it a stop
        DaemonLog.client("player.verifier_reestablished")
        ownVerifier(for: link)
    }

    /// [cancelPending] only on close: otherwise an in-flight registration is
    /// left to finish, and the token check revokes it.
    private func releaseRelay(cancelPending: Bool = false) {
        relayToken &+= 1
        if cancelPending { relayTask?.cancel() }
        relayTask = nil
        if let sessionID = relaySessionID {
            relaySessionID = nil
            let revoke = revokeRelay
            Task { await revoke(sessionID) }
        }
    }

    /// A load that never produces a first frame must not spin forever: once
    /// the deadline passes it fails over like any other failed mirror. While
    /// the engine reports buffering the deadline is extended once.
    /// - Parameter age: how long the load ran before it became the current one.
    private func armLoadDeadline(for requestID: Int, after age: Duration = .zero) {
        loadDeadlineTask?.cancel()
        armSilentSourceDeadline(for: requestID, after: age)
        armCompanion(for: requestID, after: age)
        let deadline = max(.zero, loadDeadline - age)
        loadDeadlineTask = Task { [weak self] in
            for attempt in 0..<2 {
                do { try await Task.sleep(for: deadline) } catch { return }
                guard let self, self.phase == .loading, self.loadRequestCounter == requestID else { return }
                if attempt == 0, self.isBuffering { continue }
                DaemonLog.client("player.load_deadline", fields: ["mirror": String((self.session?.selectedLinkIndex ?? 0) + 1)])
                self.handlePlaybackError(reason: "load_deadline")
                return
            }
        }
    }

    /// A source that sends nothing gives way to the next mirror
    /// after `silentSourceDeadline`. The maintainer's log had runs of two and
    /// three mirrors each spending the full 45 s before the next was tried.
    /// The last mirror keeps loading, but fresh links are fetched behind it.
    private func armSilentSourceDeadline(for requestID: Int, after age: Duration) {
        silentSourceTask?.cancel()
        let deadline = max(.zero, silentSourceDeadline - age)
        let more = max(.zero, giveUp.silentStream - max(silentSourceDeadline, age))
        silentSourceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: deadline)
                if self?.isStreamOnItsWay == true { try await Task.sleep(for: more) }
            } catch { return }
            guard let self, self.phase == .loading, self.loadRequestCounter == requestID, self.openedLoad != requestID,
                  let session = self.session else { return }
            guard session.links.indices.contains(session.selectedLinkIndex + 1) else {
                self.fetchLinksBehindSilentLastMirror()
                return
            }
            DaemonLog.client("player.silent_source", fields: ["mirror": String(session.selectedLinkIndex + 1)])
            self.handlePlaybackError(reason: "silent_source")
        }
    }

    /// The loading link is a stream in pieces that may well be opening: see
    /// ``GiveUpPolicy/silentStream``.
    private var isStreamOnItsWay: Bool {
        guard let activeLink, !StreamFit.isSingleFile(activeLink) else { return false }
        return StreamFit.isDASH(activeLink) || videoView?.hasAnswered == true
    }

    // MARK: - A second source beside a silent one

    /// A source whose stream isn't open after `companionAfter` gets another
    /// one beside it, and whichever shows a picture first plays. In the log of
    /// 16 to 25 December 2026, 45 of 129 starts waited longer than that.
    private func armCompanion(for requestID: Int, after age: Duration) {
        companionTask?.cancel()
        let policy = giveUp
        // A host that failed moments ago is not waited for alone.
        let alone = activeLink.map { setAside.contains($0) } == true ? .zero : policy.companionAfter
        companionTask = Task { [weak self] in
            @MainActor func reached(_ time: Duration) async -> Bool {
                if time > age { do { try await Task.sleep(for: time - age) } catch { return false } }
                guard let self else { return false }
                return self.phase == .loading && self.loadRequestCounter == requestID && self.openedLoad != requestID
            }
            guard await reached(alone) else { return }
            // Its data is on the way: a second load would only slow it down.
            if let self, self.videoView?.receivedBytes ?? 0 > 512 << 10 || self.isStreamOnItsWay {
                try? await Task.sleep(for: policy.companionAfterData - alone)
                guard await reached(.zero) else { return }
            }
            self?.startCompanion()
            // Another quality waits for the first source to be given up, which
            // for a host that never answered is sooner.
            if policy.unansweredSource > max(alone, age) { try? await Task.sleep(for: policy.unansweredSource - max(alone, age)) }
            guard await reached(.zero), let self, self.standby?.purpose == .reserve, self.videoView?.hasAnswered == false,
                  !self.isRememberedSource(self.activeLink) else { return }
            self.standby?.purpose = .race
            self.considerTakeover()
        }
    }

    /// The source the user picked for this title before.
    private func isRememberedSource(_ link: StreamLinkDto?) -> Bool {
        guard let link, let remembered = titlePrefs?.rememberedSource else { return false }
        return LinkRanker.sourceKey(link) == remembered.key
    }

    /// Never beside a source the user just picked by hand.
    private func startCompanion() {
        guard standby == nil, phase == .loading, loadingPick == nil, learningLoad?.manual != true, pickedQuality == nil,
              let session, let silent = activeLink else { return }
        if companionsUsed.generation != playGeneration { companionsUsed = (playGeneration, []) }
        guard companionsUsed.links.count < giveUp.companions,
              let index = SourceChoice.companion(of: session.selectedLinkIndex, in: session.links,
                                                 failed: failedLinkURLs.union(companionsUsed.links), setAside: setAside,
                                                 canStandBy: { (try? Self.loadPlan(for: $0)) != nil }) else { return }
        companionsUsed.links.insert(session.links[index].url)
        let races = session.links[index].quality == silent.quality && !isRememberedSource(silent)
        standBy(with: index, for: races ? .race : .reserve, at: intendedStart)
    }

    /// Where the video is to begin: the user may jump while it loads.
    @ObservationIgnored private var intendedStart = 0.0

    /// The last mirror has sent nothing either: fresh links are fetched now,
    /// while it keeps loading, instead of only after the whole load deadline.
    /// In the 12 Dec 2026 log one start with a single dead mirror waited the
    /// 45 s deadline and then 30 s for fresh links: 94 s to the first frame.
    /// Links that come while that load still has not opened take over the
    /// start; a load that opened meanwhile keeps playing and they wait as
    /// mirrors. Links still arriving from the first search come on their own.
    ///
    /// This is the failure's one automatic refresh: if the load fails or
    /// reaches its deadline first, the start waits for these links instead
    /// of asking again, and when they come back empty it ends there.
    private func fetchLinksBehindSilentLastMirror() {
        // A pick that sends nothing goes back to the source that played at
        // the deadline; fresh links for the whole title would only delay a
        // real refresh later.
        guard !resolutionStreaming, canRefreshLinks, linksRefreshTask == nil, loadingPick == nil,
              let session, let data = refreshableData else { return }
        let generation = playGeneration
        let position = elapsed
        let refresh = freshLinks
        let silent = session.links.indices.contains(session.selectedLinkIndex) ? session.links[session.selectedLinkIndex].url : nil
        lastLinksRefresh = (generation: generation, position: position)
        let refreshKey = SilentRefresh(generation: generation, url: silent)
        silentRefresh = refreshKey
        DaemonLog.client("player.links_refresh_started", fields: ["reason": "silent_source"])
        let budget = giveUp.linksRefreshBudgetMs
        linksRefreshNumber += 1
        linksRefreshTask = Task { [weak self] in
            let response = try? await refresh(session.details.providerKey, data, budget)
            // Not cancelled means still the current refresh: it is cleared on
            // every way out, so a stale task never blocks the next refresh.
            guard !Task.isCancelled, let self else { return }
            let awaitedLoad = self.silentRefresh?.matches(refreshKey) == true ? self.silentRefresh?.awaitedLoad : nil
            self.linksRefreshTask = nil
            self.silentRefresh = nil
            guard self.playGeneration == generation, let current = self.session else { return }
            // The silent link itself is not tried again.
            let fresh = (response?.links ?? []).filter { $0.url != silent && (try? MediaResourcePolicy.validate($0)) != nil }
            DaemonLog.client("player.links_refreshed", fields: ["reason": "silent_source", "outcome": fresh.isEmpty ? "none" : "ok",
                                                                "links": String(fresh.count)])
            if !fresh.isEmpty {
                self.session?.links = self.withFreshLinks(fresh, in: current.links, after: current.selectedLinkIndex)
            }
            if let awaitedLoad {
                // The load failed while these were on their way: they decide the start.
                guard self.phase == .resolving, self.loadRequestCounter == awaitedLoad else { return }
                guard !fresh.isEmpty else {
                    self.fail("All \(current.links.count) mirrors failed — try another episode or provider")
                    return
                }
                self.failover(to: current.selectedLinkIndex + 1, startAt: position)
                return
            }
            // The silent link may have been loaded again meanwhile (a retry
            // after waking): still unopened, it is still silent.
            guard !fresh.isEmpty, self.phase == .loading, self.activeLink?.url == silent,
                  self.openedLoad != self.loadRequestCounter else { return }
            DaemonLog.client("player.silent_source", fields: ["mirror": String(current.selectedLinkIndex + 1)])
            self.handlePlaybackError(reason: "silent_source")
        }
    }

    /// The last mirror failed while fresh links were already being fetched
    /// behind it: the start waits for them rather than asking again.
    private func awaitSilentRefresh() {
        silentRefresh?.awaitedLoad = loadRequestCounter
        DaemonLog.client("player.links_refresh_awaited")
        enterLinksRefresh()
    }

    // MARK: - Extractor keep-alive

    /// Starts the daemon's verifier for `link` (nil stops it). A start that
    /// returns after the link was replaced is stopped at once instead of
    /// being attached to the new session.
    private func ownVerifier(for link: StreamLinkDto?) {
        releaseVerifier()
        guard let link, let data = link.extractorData, !data.isEmpty else { return }
        let token = verifierToken
        let source = link.source
        let (start, stop, delays) = (startVerifier, stopVerifier, verifierRetryDelays)
        verifierTask = Task { [weak self] in
            for attempt in 0...delays.count {
                if attempt > 0 {
                    do { try await Task.sleep(for: delays[attempt - 1]) } catch { return }
                }
                guard self?.verifierToken == token else { return }
                do {
                    let job = try await start(source, data)
                    guard let self, self.verifierToken == token else {
                        if let job { await stop(job) }
                        return
                    }
                    self.verifierJobID = job
                    return
                } catch {
                    guard !Task.isCancelled, let self, self.verifierToken == token else { return }
                    DaemonLog.client("player.verifier_failed", fields: ["attempt": String(attempt + 1)])
                }
            }
            guard let self, self.verifierToken == token else { return }
            // Playback continues; the link may simply expire sooner. If it
            // does, the player fetches fresh links on its own.
            DaemonLog.client("player.verifier_gave_up")
        }
    }

    /// Pins `provider`'s worker for as long as this player plays its titles.
    /// A pin that returns after it was released is released at once.
    private func holdWorker(provider: String) {
        guard workerPin?.provider != provider else { return }
        releaseWorker()
        workerPinToken &+= 1
        let token = workerPinToken
        workerPin = (provider, token, nil)
        let (pin, unpin) = (pinWorker, unpinWorker)
        Task { [weak self] in
            guard let id = try? await pin(provider) else { return }
            guard let self, self.workerPin?.token == token else {
                await unpin(id)
                return
            }
            self.workerPin?.id = id
        }
    }

    private func releaseWorker() {
        guard let pin = workerPin else { return }
        workerPin = nil
        if let id = pin.id {
            let unpin = unpinWorker
            Task { await unpin(id) }
        }
    }

    private func releaseVerifier() {
        verifierToken &+= 1
        verifierTask?.cancel()
        verifierTask = nil
        if let job = verifierJobID {
            verifierJobID = nil
            let stop = stopVerifier
            Task { await stop(job) }
        }
    }

    // MARK: - Engine and command outcomes

    /// The engine could not start at all. Another mirror would fail the same
    /// way, so this ends the attempt with an actionable message.
    func handleEngineFailure(_ stage: String) {
        DaemonLog.client("player.engine_failed", fields: ["stage": stage])
        loadDeadlineTask?.cancel()
        silentSourceTask?.cancel()
        releaseVerifier()
        releaseRelay()
        fail("The video player couldn’t start (\(stage)).", sparesSource: true)
    }

    func handleCommandReply(_ reply: MpvCommandReply) {
        switch reply.kind {
        case .seek:
            guard reply.error != nil else { return }
            // The position will not arrive: stop waiting for it, so the
            // scrubber follows the real clock again.
            seekTarget = nil
            showNotice("This stream couldn’t seek to that position.")
        case .screenshot:
            let saved = reply.error == nil && reply.url.map { FileManager.default.fileExists(atPath: $0.path) } == true
            showNotice(saved ? "Screenshot saved to \(reply.url?.deletingLastPathComponent().lastPathComponent ?? "folder")"
                             : "Couldn’t save the screenshot.")
        case .still:
            guard let url = reply.url, let pending = pendingStills.removeValue(forKey: url) else { return }
            guard reply.error == nil else {
                LibraryStore.shared.galleryFiles.removeFiles(stillID: pending.id, storeName: pending.storeName)
                showNotice("Couldn’t save the still.")
                pending.completion?(.failure(LibraryStore.GalleryError.imageUnreadable))
                return
            }
            Task { [weak self] in
                do {
                    let still = try await LibraryStore.shared.addGalleryStill(id: pending.id, capture: pending.capture,
                                                                              owner: pending.owner, storeName: pending.storeName)
                    pending.completion?(.success(still))
                    self?.stillSaved(pending.id)
                } catch is CancellationError {
                    // The profile changed while the frame was written.
                    pending.completion?(.failure(CancellationError()))
                } catch {
                    pending.completion?(.failure(error))
                    self?.showNotice("Couldn’t save the still.")
                }
            }
        case .load, .other:
            break // a refused load arrives as a playback failure; the rest is logged
        }
    }

    /// What the engine loads for a link.
    /// * Split (DASH-style) links — video-only URL + separate audio files, as
    ///   the YouTube extractor produces — are merged into one EDL manifest so
    ///   video and audio open, buffer, and seek together on one timeline.
    ///   Adding audio with `audio-add` after load left the first frames
    ///   silent, ran each track on its own connection, and let a starved
    ///   video track fall behind free-running audio (measured ~1 s drift and
    ///   a snap-back on resume).
    /// * Playlist links concatenate through EDL.
    /// * Everything else loads as-is.
    struct LoadPlan {
        let resource: PlaybackResource
        let audioTracks: [AudioTrackDto]
        var url: String { resource.url }
    }

    static func loadPlan(for link: StreamLinkDto) throws -> LoadPlan {
        try MediaResourcePolicy.validate(link)
        // Credentials go only to the engine, which adds them per resource on
        // the provider's own origin.
        // Checked before every branch: a segment list with a cookie used to
        // reach the player, which refuses credential headers outright.
        if MediaResourcePolicy.carriesCredentials(link) { throw MediaResourcePolicy.Rejection.credentialedStream }
        if link.isPlaylist, !link.playlist.isEmpty {
            // EDL segment lists stay native: each segment is its own validated
            // remote URL and no manifest can name further hosts.
            return LoadPlan(resource: try .playlist(link.playlist), audioTracks: link.audioTracks)
        }
        if !link.audioTracks.isEmpty {
            try MediaResourcePolicy.validateSplitHeaders(video: link.url, headers: link.headers, audio: link.audioTracks)
            return LoadPlan(resource: try .split(video: link.url, orderedAudio: preferredAudioOrder(link.audioTracks)), audioTracks: [])
        }
        return LoadPlan(resource: try .remote(link.url), audioTracks: [])
    }

    /// Audio preference: the user's language first, then AAC/M4A (decoded by
    /// the system, the most widely compatible), then the highest bitrate.
    static func preferredAudioOrder(_ tracks: [AudioTrackDto], preferredLanguages: [String] = Locale.preferredLanguages) -> [AudioTrackDto] {
        let languageCodes = preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier.lowercased() }
        func languageRank(_ track: AudioTrackDto) -> Int {
            guard let language = track.language?.lowercased(), !language.isEmpty else { return languageCodes.count }
            return languageCodes.firstIndex(where: { language.hasPrefix($0) || language.contains($0) }) ?? languageCodes.count + 1
        }
        func isAAC(_ track: AudioTrackDto) -> Bool {
            let text = ((track.label ?? "") + " " + track.url).lowercased()
            return text.contains("m4a") || text.contains("aac") || text.contains("mp4a")
        }
        func bitrate(_ track: AudioTrackDto) -> Int {
            guard let label = track.label,
                  let match = label.range(of: #"(\d+)\s*kbps"#, options: .regularExpression)
            else { return 0 }
            return Int(label[match].filter(\.isNumber)) ?? 0
        }
        return tracks.enumerated().sorted { lhs, rhs in
            let (a, b) = (lhs.element, rhs.element)
            if languageRank(a) != languageRank(b) { return languageRank(a) < languageRank(b) }
            if isAAC(a) != isAAC(b) { return isAAC(a) }
            if bitrate(a) != bitrate(b) { return bitrate(a) > bitrate(b) }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    // MARK: - Local subtitle files

    static let subtitleFileExtensions: Set<String> = ["srt", "vtt", "ass", "ssa", "sub", "ttml", "smi"]

    /// Builds the DTO for a user-chosen subtitle file; nil for non-subtitle
    /// files. "Show.S01E02.en.srt" → language "en".
    static func localSubtitle(for url: URL) -> SubtitleDto? {
        guard url.isFileURL, subtitleFileExtensions.contains(url.pathExtension.lowercased()) else { return nil }
        let stem = url.deletingPathExtension()
        let tag = stem.pathExtension.lowercased()
        let language = (2...3).contains(tag.count) && tag.allSatisfy(\.isLetter) ? tag : "und"
        return SubtitleDto(url: url.path, language: language, label: url.lastPathComponent, mimeType: nil)
    }

    /// "Add Subtitle File…" / drag-and-drop onto the player. The new track
    /// is selected as soon as mpv lists it.
    @discardableResult
    func addLocalSubtitleFile(_ url: URL) -> Bool {
        guard session != nil, let subtitle = Self.localSubtitle(for: url) else {
            showNotice("That file isn't a supported subtitle (\(Self.subtitleFileExtensions.sorted().joined(separator: ", ")))")
            return false
        }
        pendingLocalSubtitleSelection = url.lastPathComponent
        do { appendLateSubtitle(try .authorizedLocal(subtitle, file: url)) }
        catch { showNotice(error.localizedDescription); return false }
        showNotice("Added subtitles: \(url.lastPathComponent)")
        return true
    }

    @ObservationIgnored private var pendingLocalSubtitleSelection: String?

    private func selectPendingLocalSubtitleIfListed() {
        guard let wanted = pendingLocalSubtitleSelection,
              let track = subtitleTracks.last(where: { $0.title == wanted }) else { return }
        pendingLocalSubtitleSelection = nil
        selectSubtitleTrack(track.id)
    }

    private func appendLateSubtitle(_ subtitle: SubtitleDto) {
        do {
            let late = try PlaybackSubtitle.remote(subtitle)
            guard let session, SubtitleSelection.acceptsLate(late, attached: session.subtitles, wanted: wantedSubtitleLanguages) else { return }
            appendLateSubtitle(late)
        } catch { showNotice(error.localizedDescription) }
    }

    /// Subtitle languages in the order the user wants them: the one
    /// remembered for the title, then those in the settings.
    private var wantedSubtitleLanguages: [String] {
        [titlePrefs?.subtitleLanguage].compactMap { $0 } + preferences.preferredSubtitleLanguages
    }

    private func appendLateSubtitle(_ subtitle: PlaybackSubtitle) {
        guard session != nil else { return }
        session?.subtitles.append(subtitle)
        loadRequest?.subtitles.append(subtitle)
        videoView?.addSubtitles([subtitle])
        // One that gets ready meanwhile was asked for without it.
        standby?.request.subtitles.append(subtitle)
        standby?.transport?.addSubtitles([subtitle])
    }

    /// The one line the error card shows, unless a search that found nothing
    /// has a plain reason (`EmptyLookup.message`). What went wrong in detail
    /// goes to the log: the user can only try again or close.
    static func failureMessage(offline: Bool, live: Bool) -> String {
        if offline { return "You're offline." }
        return live ? "This channel isn't available right now." : "This video can't play right now."
    }

    /// What the details behind the card and the log say when a live stream is
    /// given up on. One that never showed a picture didn't "keep stopping".
    static func liveGiveUpDetail(played: Bool, failure: GiveUpPolicy.FailureKind?) -> String {
        if played { return "This live stream keeps stopping. Retry, or choose another source." }
        if failure == .gone { return "This channel’s stream is no longer at its address (not found). Choose another source or channel." }
        return "This live stream didn’t start. Retry, or choose another source."
    }

    /// - Parameter lookup: the search that found nothing, when that is why.
    private func fail(_ detail: String, awaitingCandidate: Bool = false, sparesSource: Bool = false, lookup: EmptyLookup? = nil) {
        // Every source failed, or the start was given up: none is to blame.
        pendingFailures = []
        awaitingLateCandidate = awaitingCandidate
        let offline = !isOnline()
        DaemonLog.client("player.failed", fields: ["detail": detail, "offline": String(offline)])
        endStartTimeline("failed")
        errorDetail = detail
        failureSparesSource = sparesSource || offline
        error = (offline ? nil : lookup?.message)
            ?? Self.failureMessage(offline: offline, live: isLive || (session == nil && requestedLive))
        phase = .failed
        isBuffering = false
        seekTarget = nil
        loadDeadlineTask?.cancel()
        silentSourceTask?.cancel()
        companionTask?.cancel()
        dropStandby()
        recoveryTask?.cancel()
        recoveryTask = nil
        // Nothing may advance or switch behind the error card.
        cancelUpNext(dismissed: false)
        resetStallTracking()
        releaseVerifier()
        releaseRelay()
        guard session != nil else {
            isPlaying = false
            showWindow(self, true)
            return
        }
        // Nothing plays behind the card, not even a file that opens late,
        // and nothing keeps the Mac awake for it.
        if isPlaying { pausedByFailure = true }
        isPlaying = false
        isFollowingLive = false
        videoView?.suspendFileEvents()
        videoView?.setPlaying(false)
        updateNowPlaying()
    }

    private func cancelResolution() {
        adoptedFeed?.cancel()
        adoptedFeed = nil
        resolution = nil
        resolutionStreaming = false
        resolutionTask?.cancel()
        resolutionTask = nil
        graceTask?.cancel()
        graceTask = nil
        linksRefreshTask?.cancel()
        linksRefreshTask = nil
        silentRefresh = nil
        freshLinksArriving = false
        pauseRefreshTask?.cancel()
        pauseRefreshTask = nil
    }

    /// Applies the persisted subtitle style once the mpv view is live.
    func applySubtitleStyle() {
        if let videoView { applySubtitleStyle(to: videoView) }
    }

    private func applySubtitleStyle(to view: any PlayerTransport) {
        view.setSubtitleStyle(
            fontSize: preferences.subtitleFontSize,
            outlineWidth: preferences.subtitleOutlineWidth,
            textColor: preferences.subtitleTextColor,
            backgroundColor: preferences.subtitleBackgroundColor,
        )
        view.setSubtitleLayout(
            font: preferences.subtitleFont ?? "sans-serif",
            bold: preferences.subtitleBold,
            shadowOffset: preferences.subtitleShadowOffset,
            position: preferences.subtitlePosition,
        )
    }

    // MARK: - Mirrors & failure

    /// - Parameter startAt: explicit resume point; defaults to the current
    ///   position (mirror switch mid-playback).
    /// - Parameter resumes: true when the user asked for this load. An
    ///   automatic switch (nil) plays on or stays paused, as it was.
    /// Returns whether the load was issued. The error is cleared and
    /// playback goes on only then: a mirror that fails at once (the last one
    /// rejected by policy, say) keeps the failure it reported.
    @discardableResult
    func failover(to index: Int, startAt: Double? = nil, resumes: Bool? = nil) -> Bool {
        guard let session, session.links.indices.contains(index) else { return false }
        // Another source picked over the error card of a different title or
        // episode: this session plays on, and what failed is given up.
        if phase == .failed, awaitsSession || transitionTargetEpisode != nil {
            awaitsSession = false
            transitionTargetEpisode = nil
            claimedEpisodeData = nil
            pendingTitle = nil
        }
        // A switch, manual or automatic, replaces a reconnect in progress.
        recoveryTask?.cancel()
        recoveryTask = nil
        recoveryDeferredByPause = false
        self.session?.selectedLinkIndex = index
        let position = isLive ? 0 : (startAt ?? elapsed)
        let issued = issueLoad(link: session.links[index], startAt: position > 1 ? position : nil)
        guard issued, phase != .failed else { return false }
        error = nil
        if resumes ?? (isPlaying || pausedByFailure) {
            setPlaying(true)
        } else {
            videoView?.setPlaying(false)
            updateNowPlaying()
        }
        return true
    }

    /// Which source loads and which site (each as a code for this launch, never
    /// its name), whether through the relay, and what the player said about it:
    /// enough to tell a site's refusals from the app's faults.
    private func loadFields(_ more: [String: String]) -> [String: String] {
        var fields = more
        fields["mirror"] = session.map { String($0.selectedLinkIndex + 1) }
        // Until the player has this load, its words are about the one before.
        if loadRequest?.id == loadRequestCounter { fields["said"] = videoView?.complaints }
        if let link = activeLink {
            fields["source"] = LogRedactor.siteCode(Self.mirrorName(link))
            fields["site"] = LogRedactor.siteCode(SourceLearning.host(of: link))
            fields["path"] = (try? Self.loadPlan(for: link)) == nil ? "relay" : "direct"
            fields["kind"] = StreamFit.isSingleFile(link) ? "file" : StreamFit.isDASH(link) ? "dash" : "hls"
        }
        return fields
    }

    /// Every source that loaded has a line of its own, also one picked by hand:
    /// how long it took to its picture, or how long the user waited for one.
    private func noteLoadEnded(shown: Bool) {
        guard phase == .loading, let current = learningLoad, current.load == loadRequestCounter else { return }
        var fields = loadFields(["ms": String(Int((ContinuousClock.now - current.issuedAt) / .milliseconds(1))),
                                 "opened": openedLoad == loadRequestCounter ? "1" : "0"])
        if shown, duration > 0 { fields["seconds"] = String(Int(duration)) }
        lastLoadNote = (shown ? "player.shown" : "player.left_waiting", fields)
        DaemonLog.client(shown ? "player.shown" : "player.left_waiting", fields: fields)
    }
    @ObservationIgnored private(set) var lastLoadNote: (event: String, fields: [String: String])?

    /// The user's pick made while another source played: the pick's load,
    /// and the source and position to go back to if the pick cannot open,
    /// rather than walking on to sources nobody chose.
    @ObservationIgnored private var pickFallback: (load: Int, link: StreamLinkDto, position: Double)?

    /// The pick that is loading now, if any.
    private var loadingPick: (load: Int, link: StreamLinkDto, position: Double)? {
        guard let pick = pickFallback, pick.load == loadRequestCounter, phase == .loading || phase == .resolving else { return nil }
        return pick
    }

    /// The user's own pick in the mirror menu: switches now, and is remembered
    /// for the title once it shows a picture. Automatic failover never
    /// changes that memory.
    func selectMirror(_ index: Int) {
        guard let session, session.links.indices.contains(index), index != session.selectedLinkIndex else { return }
        let link = session.links[index]
        let playing: (link: StreamLinkDto, position: Double)? = phase == .ready && !isLive && session.links.indices.contains(session.selectedLinkIndex)
            ? (link: session.links[session.selectedLinkIndex], position: elapsed) : nil
        // The user's pick is not replaced by a link that arrives later.
        resolution?.switchWindowStart = nil
        manualPickPending = true
        defer { manualPickPending = false }
        noteLoadEnded(shown: false)
        pickedSource = LinkRanker.sourceKey(link)
        guard failover(to: index, resumes: true) else { return }
        if let playing { pickFallback = (load: loadRequestCounter, link: playing.link, position: playing.position) }
    }

    /// The source the user picked, until a picture shows.
    @ObservationIgnored private var pickedSource: String?

    /// The first picture: a pick that plays is remembered, one that gave way
    /// to another source is not.
    private func rememberPickedSource() {
        guard let picked = pickedSource else { return }
        pickedSource = nil
        guard let link = activeLink, LinkRanker.sourceKey(link) == picked else { return }
        rememberForTitle {
            $0.source = picked
            $0.sourceQuality = link.quality
        }
    }

    var hasNextMirror: Bool {
        guard let session else { return false }
        return session.links.indices.contains(session.selectedLinkIndex + 1)
    }

    /// Rules.md §4.3: automatic mirror failover without user interruption.
    /// Called when mpv reports an END_FILE with reason=error for the current file.
    /// [reason] is a short code for the log (OBS-01), never a URL.
    func handlePlaybackError(reason: String = "unknown") {
        // Only a file that is loading or playing can fail: a late report for
        // one already given up on must not advance a second mirror.
        guard phase == .ready || phase == .loading, let session else { return }
        DaemonLog.client("player.mirror_failed", fields: loadFields(["reason": reason]))
        let pick = loadingPick
        let manualLoad = learningLoad.map { $0.load == loadRequestCounter && $0.manual } ?? false
        let kind = GiveUpPolicy.FailureKind(reason: reason)
        let startPath = startTimeline?.path
        let fetchedAhead = startPath == .prepared || startPath == .prefetched || startPath == .early
        let facts = GiveUpPolicy.FailureFacts(
            kind: kind,
            isLive: isLive,
            isOnline: isLive || isOnline(),
            networkSettled: isLive || networkSettled(),
            wakeRetryUsed: wakeRetried,
            rateLimitRetryUsed: activeLink.map { rateLimitedLinkURLs.contains($0.url) } ?? true,
            reloadAfterBreakOff: prematureReload?.load == loadRequestCounter,
            canRefreshLinks: canRefreshLinks,
            starting: phase == .loading,
            playingLinkKnown: activeLink != nil,
            handPicked: pick != nil || manualLoad,
            fetchedAhead: fetchedAhead)
        let countsAgainstSource: Bool
        switch GiveUpPolicy.afterFailure(facts) {
        case .reconnectLive:
            liveFailure = kind
            recoverLive(reason: "stream_error")
            return
        case .waitForNetwork:
            fail("Offline: the load failed while disconnected.")
            return
        case .retryAfterWake:
            // Just after waking the network is often not ready yet.
            wakeRetried = true
            DaemonLog.client("player.wake_retry")
            let (generation, load, index, position) = (playGeneration, loadRequestCounter, session.selectedLinkIndex, elapsed)
            let delay = wakeRetryDelay
            Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard let self, self.playGeneration == generation, self.loadRequestCounter == load else { return }
                self.failover(to: index, startAt: position > 0 ? position : nil)
            }
            return
        case .retryAfterBusySite:
            // A busy site is not broken: the same link once more after a pause.
            if let url = activeLink?.url { rateLimitedLinkURLs.insert(url) }
            DaemonLog.client("player.rate_limited", fields: ["mirror": String(session.selectedLinkIndex + 1)])
            let (generation, load, index, position) = (playGeneration, loadRequestCounter, session.selectedLinkIndex, pick?.position ?? elapsed)
            // As long as the site asks for, and meanwhile another one may start.
            let delay = giveUp.busyWait(asked: videoView?.askedToWait)
            silentSourceTask?.cancel()
            companionTask?.cancel()
            startCompanion()
            Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard let self, self.playGeneration == generation, self.loadRequestCounter == load else { return }
                self.keepsStandby = self.standby?.purpose.isForStart == true
                guard self.failover(to: index, startAt: position > 0 ? position : nil) else { return }
                if let pick { self.pickFallback = (load: self.loadRequestCounter, link: pick.link, position: pick.position) }
            }
            return
        case let .refreshLinks(why, sameSource):
            if why == "premature_eof" { prematureReload = nil }
            refreshLinks(reason: why, retrying: sameSource ? activeLink : nil)
            return
        case let .moveOn(counts):
            countsAgainstSource = counts
        }
        let rateLimited = kind == .rateLimited
        // Held until another source plays: when every source fails, the
        // fault is not theirs.
        if countsAgainstSource, let current = learningLoad, current.load == loadRequestCounter {
            if current.firstFrameAt == nil { pendingFailures.append(current.link) } else { learn(.failed, current.link) }
        }
        if session.links.indices.contains(session.selectedLinkIndex) {
            failedLinkURLs.insert(session.links[session.selectedLinkIndex].url)
            if SetAsideHosts.isTheHosts(reason) { setAside.add(session.links[session.selectedLinkIndex]) }
        }
        // The user's pick: another link of the same source first, then back
        // to what was playing, at once.
        if let pick, let failing = activeLink {
            if let sibling = SourceChoice.untriedSameSourceIndex(as: failing, in: session.links, current: session.selectedLinkIndex,
                                                         failed: failedLinkURLs) {
                DaemonLog.client("player.pick_retry", fields: ["mirror": String(sibling + 1)])
                if failover(to: sibling, startAt: pick.position > 0 ? pick.position : nil) {
                    pickFallback = (load: loadRequestCounter, link: pick.link, position: pick.position)
                }
                return
            }
            if returnFromFailedPick(pick) { return }
        }
        // Another source is on its way already, or even has a picture.
        if let standby, standby.purpose.isForStart || standby.purpose == .rescue {
            DaemonLog.client("player.mirror_next", fields: ["mirror": "standby", "of": String(session.links.count)])
            takeOver(because: "failed")
            return
        }
        // After a return to an earlier source the walk passes links already
        // tried: each would cost a load deadline to fail again. After a busy
        // site, another site comes first.
        let busyHost = rateLimited ? activeLink.flatMap(SourceLearning.host(of:)) : nil
        if let next = SourceChoice.nextLink(after: session.selectedLinkIndex, in: session.links, failed: failedLinkURLs,
                                            busyHost: busyHost, setAside: setAside) {
            DaemonLog.client("player.mirror_next", fields: ["mirror": String(next + 1), "of": String(session.links.count)])
            failover(to: next)
        } else if let pending = silentRefresh, pending.matches(SilentRefresh(generation: playGeneration, url: activeLink?.url)) {
            awaitSilentRefresh()
        } else if !resolutionStreaming, canRefreshLinks {
            refreshLinks(reason: "all_failed")
        } else {
            // Links may still be arriving from the provider.
            fail("All \(session.links.count) mirrors failed — try another episode or provider", awaitingCandidate: resolution?.started == true || freshLinksArriving)
        }
    }

    /// The user's pick could not open: back to the source that was playing,
    /// where it was. Returns false when that source is gone.
    private func returnFromFailedPick(_ pick: (load: Int, link: StreamLinkDto, position: Double)) -> Bool {
        pickFallback = nil
        guard let session, let back = session.links.firstIndex(of: pick.link), back != session.selectedLinkIndex else { return false }
        let picked = activeLink.map(Self.mirrorName) ?? "That source"
        DaemonLog.client("player.pick_failed", fields: ["mirror": String(session.selectedLinkIndex + 1), "back": String(back + 1)])
        guard failover(to: back, startAt: pick.position) else { return true }
        showNotice("\(picked) couldn't be opened, so it's back on \(Self.mirrorName(pick.link)).")
        return true
    }

    /// The best-ranked link of this session, other than the current one,
    /// that has not failed or starved yet.
    var untriedLinkIndex: Int? {
        guard let session else { return nil }
        return session.links.indices.first {
            $0 != session.selectedLinkIndex && !failedLinkURLs.contains(session.links[$0].url)
        }
    }

    /// Whether Try Again has anything to try.
    var canRetry: Bool { session != nil || transitionTargetEpisode != nil || lastPlayRequest != nil || lastTrailer != nil }

    /// Runs the start again that failed before it had a session.
    private func repeatStart() {
        if let last = lastTrailer {
            DaemonLog.client("player.retry", fields: ["how": "trailer"])
            Task { [weak self] in await self?.playTrailer(last.trailer, for: last.details) }
        } else if let request = lastPlayRequest {
            DaemonLog.client("player.retry", fields: ["how": "search"])
            Task { [weak self] in
                guard let self else { return }
                await self.play(details: request.details, episode: request.episode, resumeAt: request.resumeAt,
                                preferences: self.preferences, localMediaURL: request.localMediaURL)
            }
        }
    }

    /// The error card's Try Again: what failed is tried again, and it always
    /// means play, also after a pause. A source not tried yet comes first,
    /// unless the failure was not the source's fault (offline, or the
    /// engine did not start); then fresh links from the provider where it
    /// can give them (the user's Try Again always asks once more), else the
    /// same source again, from where it stopped. A failed search is run again,
    /// whatever session is still open behind it.
    func retryPlayback() {
        if awaitsSession {
            repeatStart()
            return
        }
        if let target = transitionTargetEpisode {
            playEpisode(target)
            return
        }
        guard let session else { return }
        let sparesSource = failureSparesSource
        failureSparesSource = false
        pausedByFailure = false
        isPlaying = true
        updateNowPlaying()
        if isLive {
            recoveryBudget.reset()
            recoveryDeferredByPause = false
            recoverLive(reason: "user_retry")
            scheduleHUDHide()
        } else if !sparesSource, let untried = untriedLinkIndex {
            DaemonLog.client("player.retry", fields: ["how": "untried_source", "mirror": String(untried + 1)])
            failover(to: untried, resumes: true)
        } else if refreshableData != nil, !resolutionStreaming {
            refreshLinks(reason: "retry")
        } else {
            failover(to: session.selectedLinkIndex, resumes: true)
        }
    }

    // MARK: - Fresh links

    /// The progressive resolution is still delivering links.
    @ObservationIgnored private var resolutionStreaming = false
    @ObservationIgnored private var linksRefreshTask: Task<Void, Never>?
    /// Counts them, so that one that ends late doesn't end the next one.
    @ObservationIgnored private var linksRefreshNumber = 0
    /// Where the last fresh resolution resumed. One automatic refresh per
    /// failure, and another only after 60 s of playback past that point.
    @ObservationIgnored private var lastLinksRefresh: (generation: Int, position: Double)?
    /// The refresh started behind a silent last mirror: the play and link it
    /// serves (not one load: a retry after waking loads the same link again),
    /// and the load that failed and now waits for it.
    struct SilentRefresh {
        let generation: Int
        let url: String?
        var awaitedLoad: Int?

        init(generation: Int, url: String?) {
            self.generation = generation
            self.url = url
        }

        func matches(_ other: SilentRefresh) -> Bool { generation == other.generation && url == other.url }
    }

    @ObservationIgnored private var silentRefresh: SilentRefresh?

    /// What the provider resolves this title from; nil for live streams,
    /// local files and extras (trailers resolve through extractors).
    private var refreshableData: String? {
        guard !isLive, let session, session.localResource == nil, session.persistsProgress,
              let data = session.episode?.data ?? session.details.movieData, !data.isEmpty else { return nil }
        return data
    }

    private var canRefreshLinks: Bool {
        guard refreshableData != nil else { return false }
        guard let last = lastLinksRefresh, last.generation == playGeneration else { return true }
        return elapsed >= last.position + 60
    }

    /// Fresh links first, then the untried mirrors they did not replace; the
    /// links already tried keep their places.
    private func withFreshLinks(_ fresh: [StreamLinkDto], in links: [StreamLinkDto], after current: Int) -> [StreamLinkDto] {
        SourceChoice.withFreshLinks(rankLinks(fresh, remembered: titlePrefs?.rememberedSource), in: links, after: current)
    }

    /// Signed addresses expire: after a pause or a slow start every mirror of
    /// the session can be dead although the title plays when reopened. Asks
    /// the provider for fresh links, puts them first among the untried
    /// mirrors and resumes where playback stopped. With `retrying`, the fresh
    /// link of that same source plays when there is one.
    private func refreshLinks(reason: String, retrying: StreamLinkDto? = nil) {
        guard let session, let data = refreshableData else { return }
        let generation = playGeneration
        let load = loadRequestCounter
        let pick = loadingPick
        let position = pick?.position ?? elapsed
        let mirrors = session.links.count
        lastLinksRefresh = (generation: generation, position: position)
        enterLinksRefresh()
        DaemonLog.client("player.links_refresh_started", fields: ["reason": reason])
        linksRefreshTask?.cancel()
        linksRefreshNumber += 1
        let number = linksRefreshNumber
        silentRefresh = nil
        freshLinksArriving = false
        let isCurrent = { [weak self] in self?.playGeneration == generation && self?.loadRequestCounter == load }
        // An address that expired: that source again, as soon as it is found.
        let wanted = retrying ?? (reason == "expired" ? activeLink : nil)
        let (provider, budget, grace) = (session.details.providerKey, giveUp.linksRefreshBudgetMs, giveUp.betterFirstLinkWait)
        guard let stream = freshLinksStream else {
            let refresh = freshLinks
            linksRefreshTask = Task { [weak self] in
                let response = try? await refresh(provider, data, budget)
                guard !Task.isCancelled, let self else { return }
                self.linksRefreshTask = nil
                guard isCurrent() else { return }
                self.playFresh(response?.links ?? [], reason: reason, retrying: retrying, wanted: wanted, mirrors: mirrors, position: position, pick: pick)
            }
            return
        }
        linksRefreshTask = Task { [weak self] in
            var found: [StreamLinkDto] = []
            var plays = false
            var waiting: Task<Void, Never>?
            defer {
                waiting?.cancel()
                self?.endRefresh(number)
            }
            let play = { [weak self] (links: [StreamLinkDto]) in
                guard let self, isCurrent() else { return }
                // The others join the mirrors as they come.
                self.freshLinksArriving = true
                self.playFresh(links, reason: reason, retrying: retrying, wanted: wanted, mirrors: mirrors, position: position, pick: pick)
            }
            let hand = FreshLinksInHand()
            do {
                for try await event in stream(provider, data, budget) {
                    guard !Task.isCancelled, let self else { return }
                    if event.type == "done" { break }
                    guard event.type == "link", let link = event.link, (try? MediaResourcePolicy.validate(link)) != nil else { continue }
                    if hand.isTaken {
                        guard self.playGeneration == generation else { return }
                        self.appendCandidate(link)
                        continue
                    }
                    guard isCurrent() else { return }
                    hand.links.append(link)
                    if let wanted, SourceLearning.key(link) == SourceLearning.key(wanted) {
                        hand.isTaken = true
                        play(hand.links)
                    } else if waiting == nil {
                        waiting = Task {
                            // Give the source that was refused a moment to come back first.
                            try? await Task.sleep(for: wanted == nil ? grace : grace * 3)
                            guard !Task.isCancelled, !hand.isTaken else { return }
                            hand.isTaken = true
                            play(hand.links)
                        }
                    }
                }
            } catch {}
            (found, plays) = (hand.links, hand.isTaken)
            guard !Task.isCancelled, let self else { return }
            self.endRefresh(number)
            guard !plays, isCurrent() else { return }
            self.playFresh(found, reason: reason, retrying: retrying, wanted: wanted, mirrors: mirrors, position: position, pick: pick)
        }
    }

    private func endRefresh(_ number: Int) {
        guard linksRefreshNumber == number else { return }
        linksRefreshTask = nil
        freshLinksArriving = false
    }

    /// Fresh links as they arrive, until some of them play.
    private final class FreshLinksInHand {
        var links: [StreamLinkDto] = []
        var isTaken = false
    }

    /// A refresh plays already and still brings links.
    @ObservationIgnored private var freshLinksArriving = false

    /// The fresh links go first among the untried mirrors, and one of them
    /// plays from `position`: the `wanted` source's, when there is one.
    private func playFresh(_ links: [StreamLinkDto], reason: String, retrying: StreamLinkDto?, wanted: StreamLinkDto?, mirrors: Int, position: Double,
                           pick: (load: Int, link: StreamLinkDto, position: Double)?) {
        guard let current = session else { return }
        let fresh = links.filter { (try? MediaResourcePolicy.validate($0)) != nil }
        DaemonLog.client("player.links_refreshed", fields: ["reason": reason, "outcome": fresh.isEmpty ? "none" : "ok",
                                                            "links": String(fresh.count)])
        guard !fresh.isEmpty else {
            // The refused link was not replaced: it failed, and Try Again
            // or a later walk does not pick it again.
            if retrying != nil, current.links.indices.contains(current.selectedLinkIndex) {
                failedLinkURLs.insert(current.links[current.selectedLinkIndex].url)
            }
            if let pick, returnFromFailedPick(pick) { return }
            if retrying != nil, let next = current.links.indices.first(where: {
                $0 > current.selectedLinkIndex && !failedLinkURLs.contains(current.links[$0].url)
            }) {
                failover(to: next, startAt: position)
                return
            }
            fail("All \(mirrors) mirrors failed — try another episode or provider")
            return
        }
        let all = withFreshLinks(fresh, in: current.links, after: current.selectedLinkIndex)
        session?.links = all
        let target = wanted.flatMap { SourceChoice.sameSourceIndex(as: $0, in: all, after: current.selectedLinkIndex) }
            ?? current.selectedLinkIndex + 1
        guard failover(to: target, startAt: position) else { return }
        // A retried pick that fails again still goes back.
        if let pick { pickFallback = (load: loadRequestCounter, link: pick.link, position: pick.position) }
    }

    /// Stops the failed load and waits for fresh links (`.resolving`).
    private func enterLinksRefresh() {
        dropStandby()
        phase = .resolving
        error = nil
        isBuffering = false
        loadDeadlineTask?.cancel()
        silentSourceTask?.cancel()
        companionTask?.cancel()
        resetStallTracking()
        releaseVerifier()
        releaseRelay()
        // The dead file's late events must not fail the fresh link.
        videoView?.suspendFileEvents()
    }

    var pauseRefreshDelay: Duration {
        get { giveUp.pauseRefreshDelay }
        set { giveUp.pauseRefreshDelay = newValue }
    }
    @ObservationIgnored private var pauseRefreshTask: Task<Void, Never>?

    /// After `pauseRefreshDelay` paused, fetches fresh links in the
    /// background and puts them first among the untried mirrors, so a link
    /// that expired during the pause fails over straight to a fresh one.
    /// Nothing reloads behind the pause. A link kept alive by an extractor
    /// verifier needs none.
    private func schedulePauseRefresh() {
        pauseRefreshTask?.cancel()
        pauseRefreshTask = nil
        guard let session, let data = refreshableData, activeLink?.extractorData?.isEmpty ?? true else { return }
        let generation = playGeneration
        let load = loadRequestCounter
        let (delay, refresh, budget) = (pauseRefreshDelay, freshLinks, giveUp.linksRefreshBudgetMs)
        pauseRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let model = self, model.playGeneration == generation, model.loadRequestCounter == load,
                  !model.isPlaying else { return }
            let position = model.elapsed
            let response = try? await refresh(session.details.providerKey, data, budget)
            guard !Task.isCancelled, model.playGeneration == generation, model.loadRequestCounter == load,
                  let current = model.session else { return }
            model.pauseRefreshTask = nil
            let fresh = (response?.links ?? []).filter { (try? MediaResourcePolicy.validate($0)) != nil }
            DaemonLog.client("player.links_refreshed", fields: ["reason": "pause", "outcome": fresh.isEmpty ? "none" : "ok",
                                                                "links": String(fresh.count)])
            guard !fresh.isEmpty else { return }
            model.session?.links = model.withFreshLinks(fresh, in: current.links, after: current.selectedLinkIndex)
            // These are the fresh links a failure soon after resuming walks to.
            model.lastLinksRefresh = (generation: generation, position: position)
        }
    }

    /// End of file: auto-advance to the next episode when the user has
    /// continuous playback enabled (Settings ▸ Playback) and a next episode
    /// exists; otherwise close.
    func handleEndOfFile() {
        guard let session, phase == .ready else { return }
        if isLive { handleLiveEndOfFile(); return }
        if leaveShorterFile() { return }
        if Self.isPrematureEnd(elapsed: elapsed, duration: duration), reloadAfterPrematureEnd() { return }
        learnNearEnd()
        if sleepTimer == .endOfEpisode {
            sleepTimer = nil
            close()
            return
        }
        // A notice of some seconds may stand in every episode's place: it
        // must not tick off one after another.
        let mayBeNotice = shorterFile || session.localResource == nil && knownLength == nil && duration > 0 && duration < 120
        if preferences.continuousPlayback, session.persistsProgress, session.details.isSeries,
           hasNextEpisode, !upNextDismissed, !mayBeNotice {
            playNextEpisode()
        } else {
            close()
        }
    }

    /// How long the provider says this video is, in seconds.
    private var knownLength: Double? {
        (session?.episode?.runTimeMinutes ?? session?.details.durationMinutes).flatMap { $0 > 0 ? Double($0) * 60 : nil }
    }

    /// The playing file ends before the place it was to start from: it is
    /// something else, or cut off.
    private var endsBeforeItsStart: Bool {
        guard let start = loadRequest?.startAt, session?.localResource == nil, !isLive else { return false }
        return duration > 0 && duration + 1 < start
    }

    /// The playing file is much shorter than the video, such as a notice that
    /// it was removed. Its position says nothing about the video's.
    private var shorterFile: Bool {
        if endsBeforeItsStart { return true }
        guard let knownLength, session?.localResource == nil, session?.persistsProgress == true, !isLive else { return false }
        return duration > 0 && duration < min(300, knownLength / 4)
    }

    /// A file shorter than the video counts as a failed source. The last one
    /// plays on when only the provider's own figure speaks against it: that
    /// may be wrong.
    private func leaveShorterFile() -> Bool {
        guard endsBeforeItsStart || shorterFile && hasNextMirror else { return false }
        clock.elapsed = intendedStart
        handlePlaybackError(reason: "too_short")
        return true
    }

    /// mpv reports a stream it can no longer read (an expired address, a
    /// connection that stays broken after FFmpeg's reconnects) as the end of
    /// the file. Short of the real end, that is an interruption.
    static func isPrematureEnd(elapsed: Double, duration: Double) -> Bool {
        guard duration > 0, duration.isFinite, elapsed.isFinite else { return false }
        return elapsed < duration - max(30, 0.03 * duration)
    }

    /// The reload issued after a premature end, and where it resumed.
    @ObservationIgnored private var prematureReload: (load: Int, position: Double)?

    /// Reloads the same link where it stopped, once per interruption. Returns
    /// false when the end should be treated as the real one: the reload
    /// reached no further, so the file ends here (its duration was wrong).
    /// A reload that cannot load fails like any mirror (`handlePlaybackError`).
    private func reloadAfterPrematureEnd() -> Bool {
        guard let session else { return false }
        let position = elapsed
        var fields = ["position": String(Int(position)), "duration": String(Int(duration))]
        if let reload = prematureReload, reload.load == loadRequestCounter, position < reload.position + 60 {
            prematureReload = nil
            if position <= reload.position + 5 {
                fields["outcome"] = "ends_here"
                DaemonLog.client("player.premature_eof", fields: fields)
                return false
            }
            // Broke off again soon after: its address has likely expired, so
            // fresh links come before the other mirrors.
            fields["outcome"] = "failed_again"
            DaemonLog.client("player.premature_eof", fields: fields)
            if canRefreshLinks {
                refreshLinks(reason: "premature_eof")
            } else {
                handlePlaybackError(reason: "premature_eof")
            }
            return true
        }
        fields["outcome"] = "reload"
        DaemonLog.client("player.premature_eof", fields: fields)
        guard failover(to: session.selectedLinkIndex, startAt: position) else { return true }
        prematureReload = (load: loadRequestCounter, position: position)
        return true
    }

    // MARK: - Engine projection (read-only inputs from mpv)

    /// File loaded, or playback resumed after a seek.
    func handlePlaybackRestart() {
        guard phase == .loading || phase == .ready else { return }
        if phase == .loading {
            if let requested = playRequestedAt {
                // Section 7 measurement: request (episode change, first play) to first frame.
                let elapsed = ContinuousClock.now - requested
                DaemonLog.client("player.first_frame", fields: ["ms": String(Int(elapsed / .milliseconds(1)))])
                playRequestedAt = nil
            }
            if var timeline = startTimeline {
                timeline.mark(.firstFrame)
                timeline.mirror = (session?.selectedLinkIndex ?? 0) + 1
                timeline.challenges = WebViewSolverService.shared.startedCount - startChallengeBase
                DaemonLog.client("player.start", fields: timeline.fields)
                lastStartTimeline = timeline
                startTimeline = nil
            }
            noteLoadEnded(shown: true)
            phase = .ready
            showedPlayback = true
            livePlayed = true
            // mpv says nothing about a chapter list that stays empty, so a
            // file without chapters gets the show's saved intro here.
            rebuildSkipSegments()
            pickFallback = nil
            rememberPickedSource()
            learnFirstFrame()
            // The first frame: a better link no longer replaces this one.
            resolution?.switchWindowStart = nil
            noteUsualSourceIfMissing(searchDone: !resolutionStreaming)
            loadDeadlineTask?.cancel()
            silentSourceTask?.cancel()
            companionTask?.cancel()
            activeLink.map { setAside.remove($0) }
            // It was only for the case that this one never starts.
            if standby?.purpose.isForStart == true { dropStandby() }
            applySubtitleStyle()
            recordLiveVisitIfNeeded()
            updatePreviewPace()
        }
        seekTarget = nil
        pace.noteJump()
        noteDisruption()
    }

    /// Where the video downloaded from the playing position on ends; nil while that isn't known.
    @ObservationIgnored private var bufferedUntil: Double?
    /// Video already downloaded past the playing position, in seconds.
    private var bufferedAhead: Double { bufferedUntil.map { max(0, $0 - (seekTarget ?? clock.elapsed)) } ?? 0 }
    /// Timeline previews, by the video in hand: from `free` seconds on they
    /// load at once, below that where the pointer rests.
    static let previewHeadroom = (free: 10.0, some: 3.0)

    /// The video comes first: while it has no picture to show, a preview's
    /// own download would only hold it up more. Short of data it still gets
    /// the one frame the pointer waits on. A file on this Mac shares no
    /// connection with anything.
    private func updatePreviewPace() {
        let pace: ScrubPreviewStore.Pace
        if session?.localResource != nil {
            pace = .free
        } else if phase != .ready || isBuffering {
            pace = .held
        } else if self.pace.isIdle == true || bufferedAhead >= Self.previewHeadroom.free {
            pace = .free
        } else {
            pace = .resting(bufferedAhead >= Self.previewHeadroom.some ? .milliseconds(400) : .seconds(2))
        }
        scrubPreviews.setPace(pace)
    }

    private func noteBufferedRanges(_ ranges: [PlaybackRange]) {
        let position = seekTarget ?? elapsed
        let current = ranges.first { $0.start.isFinite && $0.end.isFinite && $0.start - 1 <= position && position <= $0.end }
        bufferedUntil = current?.end
        // The source recovered: the one that got ready isn't needed.
        if let standby, standby.purpose == .rescue, !standby.isDue, bufferedAhead >= 10 { dropStandby() }
        // A better quality takes too long, and the video in hand is needed after all.
        if restsForStandby, isPlaying, bufferedUntil != nil, bufferedAhead < 4, case .quality(let better) = standby?.purpose,
           better > playingQuality ?? 0, pickedQuality == nil { giveUpStandby() }
        updatePreviewPace()
    }

    func handleEnginePause(_ paused: Bool) {
        if paused { liveHealth.interrupt() } else { noteDisruption() }
        let playing = !paused
        guard isPlaying != playing else { return }
        isPlaying = playing
        updateNowPlaying()
        if playing { scheduleHUDHide() } else { showHUD() }
    }

    /// mpv `seekable`. A source that cannot seek (server ignores HTTP Range,
    /// live/event playlist) silently discards `start=` and plays from 0:00 —
    /// the "resume starts at the beginning" defect. Prefer another mirror
    /// that can resume; if none is left, keep playing and say why.
    func handleSeekable(_ seekable: Bool) {
        canSeek = seekable
        // A live stream has nothing to resume, and "cannot seek" is normal for one.
        if isLive { pendingResumeCheck = nil; return }
        guard let resumeAt = pendingResumeCheck, phase == .loading || phase == .ready else { return }
        pendingResumeCheck = nil
        guard !seekable else { return }
        // One hop per play request. Mirrors of one title usually share a CDN
        // and report the same thing; failing over from each in turn walked
        // the whole list and abandoned sources that were playing fine.
        if hasNextMirror, unseekableFailoverGeneration != playGeneration {
            unseekableFailoverGeneration = playGeneration
            DaemonLog.client("player.unseekable_failover", fields: ["resumeAt": String(Int(resumeAt))])
            // Resume at the intended point, not wherever the unseekable
            // source's clock got to.
            if let session {
                failover(to: session.selectedLinkIndex + 1, startAt: resumeAt)
            }
        } else {
            DaemonLog.client("player.unseekable_start_over", fields: ["resumeAt": String(Int(resumeAt))])
            // A later source may start over from a lower point: the saved one counts.
            unreachedResume = max(unreachedResume ?? 0, resumeAt)
            showNotice("Starting from the beginning")
        }
    }

    /// The play request that already spent its unseekable-resume failover.
    @ObservationIgnored private var unseekableFailoverGeneration: Int?

    func showNotice(_ message: String) {
        notice = message
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    func handleBuffering(_ buffering: Bool) {
        if buffering { liveHealth.interrupt() }
        if isBuffering != buffering { isBuffering = buffering }
        if !buffering { bufferingPercent = nil }
        updatePreviewPace()
        trackStall(buffering)
        if standby != nil { considerTakeover() }
    }

    /// mpv `cache-buffering-state`: how full the buffer is before playback
    /// resumes. VoiceOver reads it; the screen shows the bare spinner.
    private(set) var bufferingPercent: Int?

    func handleBufferingProgress(_ percent: Int64) {
        bufferingPercent = isBuffering ? Int(max(0, min(100, percent))) : nil
    }

    // MARK: - Stalls (section 7: switch mirrors on repeated stalls, not only failures)

    typealias StallPolicy = GiveUpPolicy.Stall
    var stallPolicy: StallPolicy {
        get { giveUp.stall }
        set { giveUp.stall = newValue }
    }
    @ObservationIgnored private var recentStalls: [ContinuousClock.Instant] = []
    /// When a live stream's stall in progress began; `starvation` has the others.
    @ObservationIgnored private var stallStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var longStallTask: Task<Void, Never>?

    private func trackStall(_ buffering: Bool) {
        guard isLive else { trackStarvation(buffering); return }
        // Buffering while loading or after a seek is expected, not a stall.
        guard phase == .ready, seekTarget == nil else { stallStartedAt = nil; longStallTask?.cancel(); return }
        if buffering {
            guard stallStartedAt == nil else { return }
            stallStartedAt = .now
            longStallTask?.cancel()
            longStallTask = Task { [weak self] in
                try? await Task.sleep(for: self?.stallPolicy.long ?? .seconds(12))
                guard !Task.isCancelled, let self, self.isBuffering, self.stallStartedAt != nil else { return }
                self.reconnectStalledLive()
            }
        } else if let started = stallStartedAt {
            stallStartedAt = nil
            longStallTask?.cancel()
            let now = ContinuousClock.now
            guard now - started >= stallPolicy.minimum else { return }
            recentStalls = recentStalls.filter { now - $0 < stallPolicy.window } + [now]
            if recentStalls.count >= stallPolicy.count { reconnectStalledLive() }
        }
    }

    /// A live stream that stopped delivering is reconnected at its live
    /// position; another mirror is only one of the things that tries.
    private func reconnectStalledLive() {
        resetStallTracking()
        recoverLive(reason: "stall")
    }

    private func resetStallTracking() {
        recentStalls = []
        stallStartedAt = nil
        longStallTask?.cancel()
        longStallTask = nil
        starvation.reset()
        starvationCheckTask?.cancel()
        starvationCheckTask = nil
        pace.reset()
    }

    // MARK: - Starvation (on-demand video changes source only when it starves)

    typealias StarvationPolicy = GiveUpPolicy.Starvation
    var starvationPolicy: StarvationPolicy {
        get { starvation.rules }
        set { starvation.rules = newValue }
    }
    /// How long this file has stood still lately.
    @ObservationIgnored private var starvation = StarvationWatch()
    @ObservationIgnored private var starvationCheckTask: Task<Void, Never>?
    /// Sources this play request left because they starved. After two, the
    /// connection is the bottleneck, not the source.
    @ObservationIgnored private var starvedSources: (generation: Int, count: Int) = (0, 0)
    /// What the player reports about this file's download.
    @ObservationIgnored private var pace = DownloadPace()
    var rateSampling: DownloadPace.Sampling {
        get { pace.sampling }
        set { pace.sampling = newValue }
    }

    func handleCacheSpeed(_ bytesPerSecond: Double) {
        guard bytesPerSecond.isFinite, bytesPerSecond >= 0 else { return }
        let now = ContinuousClock.now
        pace.noteSpeed(bytesPerSecond, now: now)
        recordConnectionSpeed(now: now)
        updateBufferPlan()
        considerQuality()
    }

    /// The newest data the player has, in file time.
    func handleCacheEnd(_ end: Double) { pace.noteCacheEnd(end) }

    func handleCacheIdle(_ idle: Bool) {
        pace.noteIdle(idle)
        updatePreviewPace()
    }

    func handleBitrate(_ name: String, _ bitsPerSecond: Double) {
        guard bitsPerSecond.isFinite, bitsPerSecond > 0 else { return }
        switch name {
        case "video-bitrate": pace.noteBitrate(video: bitsPerSecond)
        case "audio-bitrate": pace.noteBitrate(audio: bitsPerSecond)
        default: pace.noteFileBitrate(bitsPerSecond)
        }
        updateBufferPlan()
    }

    /// The playing link's host: what a measured rate belongs to.
    private var activeHost: String? {
        guard session?.localResource == nil, let link = activeLink else { return nil }
        return URL(string: link.url)?.host(percentEncoded: false)?.lowercased()
    }

    /// A live stream fetches only as fast as it is made.
    private func recordConnectionSpeed(now: ContinuousClock.Instant) {
        guard !isLive, let host = activeHost, let rate = pace.sustainedRate(now: now) else { return }
        connectionSpeed.record(host: host, bytesPerSecond: rate, now: now)
    }

    /// The stream as the starvation rules see it: what it plays, what this
    /// source delivers now, and the best any other host delivered.
    private var currentFit: StreamFit {
        StreamFit(bitrate: pace.bitrate, sourceRate: pace.averageRate(),
                         networkRate: connectionSpeed.bestRate(excluding: activeHost))
    }

    @ObservationIgnored private var appliedBufferPlan = StreamFit.BufferPlan.standard
    /// The largest buffer the log has for this load.
    @ObservationIgnored private var loggedBufferBytes = StreamFit.BufferPlan.standard.maxBytes

    /// Sizes the buffer for the playing stream from its bitrate and this
    /// host's sustained rate. Driven by mpv's own reports; the plan moves in
    /// steps, so the engine hears of it only when a step changes.
    private func updateBufferPlan() {
        guard phase == .ready, !isLive, !restsForStandby, let host = activeHost else { return }
        let plan = StreamFit(bitrate: pace.bitrate, sourceRate: connectionSpeed.rate(of: host))
            .bufferPlan(diskBudget: videoView?.diskBudget)
        guard plan != appliedBufferPlan else { return }
        appliedBufferPlan = plan
        // The plan follows the stream's bitrate every few seconds. Only a
        // buffer larger than any before in this load is worth a line.
        if plan.maxBytes > loggedBufferBytes {
            loggedBufferBytes = plan.maxBytes
            DaemonLog.client("player.buffer_plan", fields: ["mib": String(plan.maxBytes >> 20),
                                                           "disk": videoView?.diskBudget == nil ? "0" : String(plan.aheadSeconds)])
        }
        videoView?.setBufferPlan(plan)
    }

    /// HLS variants above what this link's own host has delivered would
    /// starve; nil (the top variant) until that host is measured. Another
    /// host's rate says nothing about this one: a fast line learns mostly
    /// its slow hosts. A step down for this link in this play caps it lower still.
    private func hlsBitrateCap(for link: StreamLinkDto) -> Int? {
        let host = URL(string: link.url)?.host(percentEncoded: false)?.lowercased()
        return SourceChoice.hlsBitrateCap(hostRate: host.flatMap { connectionSpeed.rate(of: $0) }, stepped: currentHLSStep(for: link.url)?.cap)
    }

    /// The last HLS step down: the play, the link, its cap, and the bitrate
    /// it played at before. A step that left the bitrate where it was found
    /// no lower variant, and is not tried again. A new play starts uncapped.
    @ObservationIgnored private var hlsStep: (generation: Int, url: String, cap: Int, from: Double)?

    private func currentHLSStep(for url: String) -> (generation: Int, url: String, cap: Int, from: Double)? {
        guard let hlsStep, hlsStep.generation == playGeneration, hlsStep.url == url else { return nil }
        return hlsStep
    }

    /// A load, seek or resume: buffering right after one is expected.
    private func noteDisruption() {
        starvation.noteDisruption()
        // A stall in progress now counts from the end of the new settle time.
        if starvation.isStalled, !isLive { scheduleStarvationCheck() }
    }

    private func trackStarvation(_ buffering: Bool) {
        // Buffering while a file loads is for the load deadline to judge.
        guard phase == .ready else {
            starvation.forgetStall()
            starvationCheckTask?.cancel()
            return
        }
        let now = ContinuousClock.now
        if buffering {
            guard !starvation.isStalled else { return }
            starvation.stallBegan(now: now)
            scheduleStarvationCheck()
        } else if let length = starvation.stallEnded(now: now) {
            starvationCheckTask?.cancel()
            logStall(length)
            evaluateStarvation(now: now)
        }
    }

    /// A stop of two seconds or more to buffer: how long it took, what the
    /// source delivered and what the video needs, both in kbit/s so they
    /// compare at a glance (`cacheSpeed` is mpv's bytes/s). Numbers only.
    private func logStall(_ length: Duration) {
        guard length >= .seconds(2) else { return }
        let fit = currentFit
        var fields = ["ms": String(Int(length / .milliseconds(1))), "cacheSpeed": String(Int(fit.sourceRate ?? 0)),
                      "verdict": fit.verdict.rawValue]
        if let rate = fit.sourceRate { fields["sourceKbps"] = String(Int(rate * 8 / 1000)) }
        if let bitrate = fit.bitrate { fields["kbps"] = String(Int(bitrate / 1000)) }
        DaemonLog.client("player.stalled", fields: fields)
    }

    /// Re-checks a stall in progress when it could first reach a limit.
    private func scheduleStarvationCheck() {
        starvationCheckTask?.cancel()
        starvationCheckTask = Task { [weak self] in
            while let wait = self?.nextStarvationCheck() {
                try? await Task.sleep(for: wait)
                if Task.isCancelled { return }
            }
        }
    }

    /// Acts on the stall in progress, and says when to look again; nil when
    /// no stall is in progress or it has reached the last limit.
    private func nextStarvationCheck() -> Duration? {
        guard starvation.isStalled else { return nil }
        let now = ContinuousClock.now
        evaluateStarvation(now: now)
        return starvation.nextCheck(now: now)
    }

    private func evaluateStarvation(now: ContinuousClock.Instant) {
        // A paused player is not starving; resuming starts a new settle time.
        guard phase == .ready, isPlaying, !isLive, let session else { return }
        let level = starvation.level(now: now)
        guard level != .fine else { return }
        let fit = currentFit
        let starved = starvedSources.generation == playGeneration ? starvedSources.count : 0
        let step = SourceChoice.afterStarvation(
            fit.verdict, isOnline: isOnline(), starvedSources: starved,
            next: SourceChoice.afterStarving(in: session.links, current: session.selectedLinkIndex, failed: failedLinkURLs, setAside: setAside), action: preferences.stallAction)
        guard case .leave(let reason) = level else {
            // Not yet, but another source may get ready.
            if case .change(let target) = step, standby == nil, lateRescue != loadRequestCounter, fit.leavesRoomForAnother {
                prepareRescue(with: target, at: elapsed, verdict: fit.verdict)
            }
            return
        }
        var fields = ["reason": reason, "stalledSeconds": String(Int(starvation.starved(now: now).total / .seconds(1))),
                      "cacheSpeed": String(Int(pace.averageRate() ?? 0)), "verdict": fit.verdict.rawValue]
        if let bitrate = fit.bitrate { fields["kbps"] = String(Int(bitrate / 1000)) }
        if let network = fit.networkRate { fields["networkSpeed"] = String(Int(network)) }
        starvation.startOver(now: now)
        if starvation.isStalled { scheduleStarvationCheck() }
        switch step {
        case .hold(let why): holdSource(why, fields)
        case .lowerQuality(let why): stepDownOrHold(fit, fields: fields, holding: why)
        case .change(let target): switchForStarvation(to: target, fields: fields)
        }
    }

    /// The source hardly sends anything any more, and the video in hand runs
    /// out soon: another source gets ready where that will be. It takes over
    /// only if the picture really stops there. Once a load.
    private func prepareForARunDry() {
        guard stage != nil, standby == nil, dryLoad != loadRequestCounter, phase == .ready, isPlaying, !isBuffering, pace.isIdle != true,
              (0.5..<10).contains(bufferedAhead), starvation.isSettled(), let bitrate = pace.bitrate, let rate = pace.averageRate(),
              rate * 8 < bitrate / 2, let session, learningLoad?.manual != true,
              // A stream with a lower quality goes down first.
              ladder == nil || pickedQuality == nil && playingQuality == ladder?.qualities.first?.bandwidth else { return }
        let fit = currentFit
        let step = SourceChoice.afterStarvation(
            fit.verdict, isOnline: isOnline(), starvedSources: starvedSources.generation == playGeneration ? starvedSources.count : 0,
            next: SourceChoice.afterStarving(in: session.links, current: session.selectedLinkIndex, failed: failedLinkURLs, setAside: setAside),
            action: preferences.stallAction)
        guard case .change(let target) = step, fit.verdict != .connectionSlow else { return }
        dryLoad = loadRequestCounter
        prepareRescue(with: target, at: elapsed + bufferedAhead, verdict: fit.verdict)
    }

    /// The load for which another source got ready before it ran dry.
    @ObservationIgnored private var dryLoad = -1
    /// The load beside which another source did not get ready in time. One
    /// more would only take from the same line again.
    @ObservationIgnored private var lateRescue = -1

    private func prepareRescue(with index: Int, at position: Double, verdict: StreamFit.Verdict) {
        guard standBy(with: index, for: .rescue, at: position) else { return }
        standby?.onTakeover = { [weak self] in self?.leaveStarvedSource(["reason": "faster_source", "verdict": verdict.rawValue]) }
    }

    private func holdSource(_ why: String, _ fields: [String: String]) {
        DaemonLog.client("player.stall_held", fields: fields.merging(["why": why]) { $1 })
    }

    /// The connection, not the source, cannot carry this stream: every host
    /// would starve the same way. A lower quality of the stream plays
    /// smoothly; the source stays trusted and is not marked failed.
    private func stepDownOrHold(_ fit: StreamFit, fields: [String: String], holding why: String = "network") {
        guard let session, session.links.indices.contains(session.selectedLinkIndex) else { return }
        let current = session.links[session.selectedLinkIndex]
        let lower = preferences.stallAction == .never ? nil : StreamFit.lowerQualityIndex(
            in: session.links, current: session.selectedLinkIndex, excluding: failedLinkURLs,
            bitrate: fit.bitrate, networkRate: connectionSpeed.bestRate())
        if lower == nil, preferences.stallAction != .never, stepDownVariant(current, fit: fit, fields: fields) { return }
        guard let lower else {
            holdSource(preferences.stallAction == .never ? "setting" : why, fields)
            return
        }
        let target = session.links[lower]
        DaemonLog.client("player.stall_step_down", fields: fields.merging([
            "mirror": String(lower + 1), "from": String(current.quality), "to": String(target.quality),
        ]) { $1 })
        let notice = "The connection can't keep up with \(current.qualityLabel), so it's now playing in \(target.qualityLabel). "
            + "You can switch back in Quality & Sources."
        if changeWhenReady(to: lower, exactly: true, noting: { [weak self] in self?.showNotice(notice) },
                           orElse: { [weak self] in self?.stepDownOrHold(fit, fields: fields, holding: why) }) { return }
        guard failover(to: lower) else { return }
        showNotice(notice)
    }

    /// No lower link, but an HLS stream may hold lower variants: the same
    /// link again, where it is, capped below what plays now. The source is
    /// kept and nothing is marked failed.
    private func stepDownVariant(_ current: StreamLinkDto, fit: StreamFit, fields: [String: String]) -> Bool {
        guard let session, StreamFit.isAdaptive(current), let bitrate = fit.bitrate else { return false }
        if let last = currentHLSStep(for: current.url), bitrate >= last.from * 0.9 { return false }
        // What this source delivers: the rate while starving (the reader is
        // busy, so it is the source's own), or its kept best when that is higher.
        let delivered = [fit.sourceRate, activeHost.flatMap { connectionSpeed.rate(of: $0) }].compactMap { $0 }.max()
        let notice = "The connection can't keep up with this stream's quality, so it's now playing a lower one."
        if let ladder, let playing = playingQuality {
            // The user's own pick stays.
            let lower = ladder.best(for: (delivered ?? 0) * 8, except: qualityWatch?.broken ?? [])
            guard pickedQuality == nil, lower.bandwidth < playing else { return false }
            if changeQuality(to: lower) {
                standby?.onTakeover = { [weak self] in self?.showNotice(notice) }
                return true
            }
        }
        let cap = StreamFit.steppedHLSCap(bitrate: bitrate, sourceRate: delivered)
        hlsStep = (generation: playGeneration, url: current.url, cap: cap, from: bitrate)
        DaemonLog.client("player.stall_step_down", fields: fields.merging([
            "mirror": String(session.selectedLinkIndex + 1), "variantCapKbps": String(cap / 1000),
        ]) { $1 })
        guard failover(to: session.selectedLinkIndex) else { return false }
        showNotice(notice)
        return true
    }

    private func switchForStarvation(to mirror: Int, fields: [String: String]) {
        guard let session, session.links.indices.contains(mirror) else { return }
        let fields = fields.merging(["mirror": String(mirror + 1)]) { $1 }
        if changeWhenReady(to: mirror, noting: { [weak self] in self?.leaveStarvedSource(fields) }, orElse: { [weak self] in
            guard let self, let session = self.session,
                  let next = SourceChoice.afterStarving(in: session.links, current: session.selectedLinkIndex, failed: self.failedLinkURLs,
                                                        setAside: self.setAside) else { return }
            self.switchForStarvation(to: next, fields: fields)
        }) { return }
        leaveStarvedSource(fields)
        failover(to: mirror)
    }

    /// Notes that the playing source is left because it starved.
    private func leaveStarvedSource(_ fields: [String: String]) {
        guard let session else { return }
        if starvedSources.generation != playGeneration { starvedSources = (playGeneration, 0) }
        starvedSources.count += 1
        DaemonLog.client("player.stall_failover", fields: fields)
        // One that failed meanwhile was noted then.
        guard session.links.indices.contains(session.selectedLinkIndex),
              failedLinkURLs.insert(session.links[session.selectedLinkIndex].url).inserted else { return }
        setAside.add(session.links[session.selectedLinkIndex])
        if let current = learningLoad, current.load == loadRequestCounter { learn(.failed, current.link) }
    }

    // MARK: - Learned source ranking: what each source did

    /// Records one play event for a title's source. Tests replace it.
    @ObservationIgnored var recordSourceSignal: @MainActor (SourceLearning.Signal, DetailsDto, StreamLinkDto) -> Void = { signal, details, link in
        do {
            try LibraryStore.shared.recordSourceSignal(signal, details: details, sourceKey: SourceLearning.key(link),
                                                       host: SourceLearning.host(of: link), quality: link.quality)
        } catch {
            DaemonLog.client("player.learn_failed", fields: ["error": error.localizedDescription])
        }
    }
    /// From load to first frame: under `fastStartLimit` is a fast start, at
    /// or over `slowStartLimit` a slow one.
    @ObservationIgnored var fastStartLimit: Duration = .seconds(3)
    @ObservationIgnored var slowStartLimit: Duration = .seconds(10)
    /// Leaving a source by hand this soon after its first frame counts against it.
    @ObservationIgnored var switchAwayWindow: Duration = .seconds(180)
    /// A hand pick counts once it has played this long; one abandoned sooner
    /// counts neither way.
    @ObservationIgnored var manualPickHold: Duration = .seconds(10)

    private struct LearningLoad {
        let load: Int
        let link: StreamLinkDto
        let issuedAt: ContinuousClock.Instant
        /// Picked by the user, also when it had to load again since.
        let manual: Bool
        /// Which pick, to count it once however often it loads.
        let pick: Int?
        /// False for a reload of the same link (after waking, a stream that
        /// broke off): its start time says nothing new.
        let countsStart: Bool
        var firstFrameAt: ContinuousClock.Instant?
    }

    @ObservationIgnored private var learningLoad: LearningLoad?
    @ObservationIgnored private var manualPickPending = false
    /// How many sources were picked by hand, and the last one that counted.
    @ObservationIgnored private var picks = 0
    @ObservationIgnored private var learnedPick = 0
    @ObservationIgnored private var pendingFailures: [StreamLinkDto] = []
    @ObservationIgnored private var nearEndLoad: Int?

    /// Learning is on, and this is a title's own stream, saved to history.
    private var learnsSources: Bool {
        guard preferences.learnSourceRanking, let session, session.persistsProgress, session.localResource == nil,
              !isLive else { return false }
        return sessionProfileID == nil || sessionProfileID == ProfileStore.shared.activeID
    }

    private func learn(_ signal: SourceLearning.Signal, _ link: StreamLinkDto) {
        guard learnsSources, let session else { return }
        // Offline or just after waking, what goes wrong is not the source's fault.
        if signal.weight < 0, !isOnline() || !networkSettled() { return }
        DaemonLog.client("player.source_learned", fields: ["signal": signal.rawValue])
        recordSourceSignal(signal, session.details, link)
    }

    /// - Parameters:
    ///   - issuedAt: when it began to load, if that was before it became the current one.
    ///   - countsStart: false when that says nothing about how fast it starts.
    ///   - isNewQuality: the same source goes on in another quality.
    private func learnLoadIssued(_ link: StreamLinkDto, at issuedAt: ContinuousClock.Instant? = nil, countsStart: Bool = true, isNewQuality: Bool = false) {
        let now = ContinuousClock.now
        let previous = learningLoad
        if manualPickPending, let previous, let firstFrame = previous.firstFrameAt, previous.link.url != link.url,
           now - firstFrame < switchAwayWindow, !(previous.manual && now - firstFrame < manualPickHold) {
            learn(.switchedAway, previous.link)
        }
        let isAgain = previous?.link.url == link.url
        if manualPickPending { picks += 1 }
        learningLoad = LearningLoad(load: loadRequestCounter, link: link, issuedAt: issuedAt ?? now,
                                    manual: manualPickPending || isAgain && previous?.manual == true, pick: manualPickPending ? picks : isAgain ? previous?.pick : nil,
                                    countsStart: countsStart && !isAgain, firstFrameAt: isNewQuality ? previous?.firstFrameAt : nil)
    }

    private func learnFirstFrame() {
        guard var current = learningLoad, current.load == loadRequestCounter, current.firstFrameAt == nil else { return }
        let now = ContinuousClock.now
        current.firstFrameAt = now
        learningLoad = current
        // The sources that failed before this one played failed on their own.
        for failed in pendingFailures { learn(.failed, failed) }
        pendingFailures = []
        if current.countsStart {
            let took = now - current.issuedAt
            if took < fastStartLimit { learn(.fastStart, current.link) } else if took >= slowStartLimit { learn(.slowStart, current.link) }
        }
        guard let pick = current.pick, pick != learnedPick else { return }
        let (hold, link) = (manualPickHold, current.link)
        Task { [weak self] in
            try? await Task.sleep(for: hold)
            // Another quality of it is still the pick.
            guard let self, self.learningLoad?.pick == pick, self.learnedPick != pick, self.phase == .ready else { return }
            self.learnedPick = pick
            self.learn(.pickedByHand, link)
        }
    }

    // MARK: - Learned source ranking: using it

    /// A title's learned records and the same extension's other titles'.
    /// Tests replace it.
    @ObservationIgnored var learnedSourceRecords: @MainActor (DetailsDto) -> (show: [SourceLearning.Record], others: [SourceLearning.Record]) = { details in
        LibraryStore.shared.readForDisplay(or: ([], [])) { try LibraryStore.shared.learnedSourceContext(details: details) }
    }

    @ObservationIgnored private var learnedRecords: (show: [SourceLearning.Record], others: [SourceLearning.Record]) = ([], [])

    /// Read once per start: what is learned during it counts from the next.
    private func loadLearnedSources(_ details: DetailsDto, persistsProgress: Bool = true) {
        learnedRecords = preferences.learnSourceRanking && persistsProgress ? learnedSourceRecords(details) : ([], [])
    }

    /// "Usually works" / "Often fails" beside a source in the picker, once
    /// this title has enough history with it.
    func learnedLabel(for link: StreamLinkDto) -> String? {
        guard preferences.learnSourceRanking else { return nil }
        let key = SourceLearning.key(link)
        return SourceLearning.label(learnedRecords.show.first { $0.sourceKey == key }, now: Date())
    }

    var hasLearnedSources: Bool { preferences.learnSourceRanking && !learnedRecords.show.isEmpty }

    /// Forgets what this title learned. Tests replace it.
    @ObservationIgnored var resetLearnedSourcesAction: @MainActor (DetailsDto) -> Void = { details in
        LibraryStore.shared.perform { _ = try LibraryStore.shared.resetLearnedSources(details: details) }
    }

    /// "Reset Learned Sources": this title starts from the source order in
    /// Settings again; other titles keep theirs.
    func resetLearnedSources() {
        guard let session else { return }
        resetLearnedSourcesAction(session.details)
        learnedRecords.show = []
        DaemonLog.client("player.learned_reset")
        showNotice("Learned sources reset for this title.")
    }

    /// Learned score per learning key (source and quality) for `links`;
    /// empty with learning off.
    func learnedScores(for links: [StreamLinkDto]) -> [String: Double] {
        guard preferences.learnSourceRanking, !learnedRecords.show.isEmpty || !learnedRecords.others.isEmpty else { return [:] }
        return SourceLearning.scores(for: links, show: learnedRecords.show, otherShows: learnedRecords.others, now: Date())
    }

    /// Trust order: the title's hand-picked source, the global order, the
    /// quality setting, the show's learned ranking, the extension's order.
    func rankLinks(_ links: [StreamLinkDto], remembered: RememberedSource?) -> [StreamLinkDto] {
        LinkRanker.rank(links, preferences.sourcePreferences, remembered: remembered, learned: learnedScores(for: links))
    }

    /// Played to near the end (90 %): counted once per load.
    private func learnNearEnd() {
        guard let current = learningLoad, current.firstFrameAt != nil, nearEndLoad != current.load,
              duration > 0, elapsed >= duration * 0.9, !shorterFile else { return }
        nearEndLoad = current.load
        learn(.playedToTheEnd, current.link)
    }

    /// Once playback runs and the search is over: if the source this start
    /// would rather have was not among the links, log it, once.
    /// The player says nothing about it: the user picked a video, not a source.
    private func noteUsualSourceIfMissing(searchDone: Bool) {
        guard searchDone, !usualSourceNoted, phase == .ready, let usual = resolution?.usualSource,
              let session, let playing = activeLink, LinkRanker.sourceKey(playing) != usual,
              !session.links.contains(where: { LinkRanker.sourceKey($0) == usual }) else { return }
        usualSourceNoted = true
        DaemonLog.client("player.usual_source_missing", fields: ["playing": LogRedactor.siteCode(Self.mirrorName(playing))])
    }

    static func mirrorName(_ link: StreamLinkDto) -> String {
        let name = link.source.isEmpty ? link.name : link.source
        return link.quality > 0 ? "\(name) \(link.quality)p" : name
    }

    /// What is playing (resolution, codec, colour, HDR type, decoder, renderer).
    private(set) var streamInfo = StreamInfo()
    /// Shows `streamInfo` above the timeline.
    var showsStreamInfo = false

    func updateStreamInfo(_ name: String, _ value: MpvValue) {
        var info = streamInfo
        if info.apply(name, value) { streamInfo = info }
    }

    func setRenderer(_ name: String) {
        streamInfo.renderer = name
    }

    func handleVideoSize(width: Int64, height: Int64) {
        guard width > 0, height > 0 else { return }
        windowController?.setVideoAspectRatio(NSSize(width: CGFloat(width), height: CGFloat(height)))
    }

    // MARK: - Transport

    func setPlaying(_ play: Bool) {
        // While the next title is being found, the one still open stays
        // paused: the choice is kept for the title that comes.
        if phase == .resolving, awaitsSession {
            startsPaused = !play
            if !play {
                isPlaying = false
                updateNowPlaying()
            }
            return
        }
        // Over the error card nothing can play: what the user wants is kept
        // for a source that still arrives.
        if phase == .failed, session != nil {
            pausedByFailure = play
            return
        }
        pausedByFailure = false
        if play { startsPaused = false }
        var resumesRecovery = false
        if isLive {
            if !play {
                liveHealth.interrupt()
                isFollowingLive = false
                // Paused by the user: stop reconnecting; playing again resumes it.
                if phase == .recovering {
                    recoveryTask?.cancel()
                    recoveryTask = nil
                    recoveryDeferredByPause = true
                    phase = .ready
                }
            } else if recoveryDeferredByPause {
                recoveryDeferredByPause = false
                recoveryBudget.reset()
                resumesRecovery = true
            }
        }
        defer { if resumesRecovery { recoverLive(reason: "user_resume") } }
        isPlaying = play
        if play {
            pauseRefreshTask?.cancel()
            pauseRefreshTask = nil
        } else {
            schedulePauseRefresh()
        }
        videoView?.setPlaying(play)
        updateNowPlaying()
        if play {
            scheduleHUDHide()
        } else {
            showHUD()
        }
    }

    func togglePlayPause() {
        setPlaying(phase == .resolving && awaitsSession ? startsPaused : !isPlaying)
    }

    /// Relative seeks are converted to absolute targets from the optimistic
    /// clock, so rapid repeats accumulate exactly instead of racing mpv's
    /// not-yet-updated position.
    func seek(by delta: Double) {
        guard session != nil, delta.isFinite else { return }
        if isLive {
            // A live stream's duration is its window's length; its clock is
            // elsewhere. The cached ranges bound the target (seek(to:)).
            seek(to: elapsed + delta)
            return
        }
        let upper = duration > 0 ? duration : .greatestFiniteMagnitude
        seek(to: max(0, min(upper, elapsed + delta)))
    }

    func seek(to requested: Double) {
        guard session != nil, requested.isFinite else { return }
        guard isLive || canSeek != false else {
            // The clock would move and the picture wouldn't, and a kept
            // position would be taken for one the user left.
            showNotice("You can’t skip in this source")
            return
        }
        let seconds: Double
        if isLive {
            guard let target = PlaybackRange.clamped(requested, to: seekableRanges) else { return }
            seconds = target
            isFollowingLive = false
            liveHealth.interrupt()
        } else {
            seconds = max(0, requested)
        }
        // The user picks the position now.
        unreachedResume = nil
        if let point = creditsFinishedAt, seconds < point - 1 { creditsFinishedAt = nil }
        seekTarget = seconds
        intendedStart = seconds
        pace.noteJump()
        clock.elapsed = seconds
        noteDisruption()
        // How much is buffered there is not known yet.
        bufferedUntil = nil
        updatePreviewPace()
        // What got ready did so for another place.
        if standby?.purpose.isForStart == false { dropStandby() }
        // Before the stream is open the player refuses to jump: it does then
        // (`handleStreamOpened`).
        if phase != .loading || openedLoad == loadRequestCounter { videoView?.seek(to: seconds) }
        updateNowPlaying()
    }

    /// What the user set applies to a player that takes over too.
    private func applyUserSettings(to transport: any PlayerTransport) {
        transport.setSpeed(speed)
        transport.setSubtitleDelay(subtitleDelay)
        transport.setVolume(volume)
        transport.setMuted(isMuted)
        transport.setAspectRatio(aspectRatio)
        transport.setFillsScreen(fillsScreen)
        applySubtitleStyle(to: transport)
    }

    func setSubtitleDelay(_ seconds: Double) {
        guard seconds.isFinite else { return }
        subtitleDelay = seconds
        videoView?.setSubtitleDelay(seconds)
        rememberForTitle { $0.subtitleDelay = seconds }
    }

    func adjustSubtitleDelay(by delta: Double) {
        setSubtitleDelay(((subtitleDelay + delta) * 10).rounded() / 10)
    }

    func setSpeed(_ speed: Double) {
        guard speed.isFinite, speed > 0 else { return }
        self.speed = speed
        videoView?.setSpeed(speed)
        updateNowPlaying()
        rememberForTitle { $0.speed = speed }
    }

    func setVolume(_ volume: Double) {
        let clamped = max(0, min(100, volume))
        self.volume = clamped
        if isMuted && clamped > 0 {
            isMuted = false
            videoView?.setMuted(false)
        }
        videoView?.setVolume(clamped)
        preferences.lastVolume = clamped
    }

    func setMuted(_ muted: Bool? = nil) {
        if let muted {
            isMuted = muted
        } else {
            isMuted.toggle()
        }
        videoView?.setMuted(isMuted)
    }

    func toggleMute() {
        setMuted()
    }

    /// Close on the error card: the player window goes away.
    func closeAfterError() {
        errorDetail = nil
        close()
    }

    func selectAudioTrack(_ id: Int64) {
        // A manual pick ends automatic selection for this load.
        trackPrefsAppliedForLoad = loadRequest?.id
        activeAudioTrackId = id
        videoView?.selectAudioTrack(id)
        carriedSound = nil
        if let standby, !standby.purpose.isForStart { matchSound(standby.tracks, in: standby, again: true) }
        // mpv reloads the stream at the current position to switch tracks: the
        // buffering that follows is a seek's, not a starving source's.
        noteDisruption()
        if let track = audioTracks.first(where: { $0.id == id }) {
            rememberForTitle { $0.audioLanguage = track.lang; $0.audioTrackKey = track.preferenceKey }
        }
    }

    func selectSubtitleTrack(_ id: Int64) {
        trackPrefsAppliedForLoad = loadRequest?.id
        activeSubtitleTrackId = id
        videoView?.selectSubtitleTrack(id)
        carriedSubtitle = nil
        if let standby, !standby.purpose.isForStart { matchSubtitles(standby.tracks, in: standby, again: true) }
        noteDisruption()
        SubtitleFinder.shared.trackChosen(subtitleTracks.first { $0.id == id }?.title, in: session)
        if id <= 0 {
            rememberForTitle { $0.subtitlesOff = true }
        } else if let track = subtitleTracks.first(where: { $0.id == id }) {
            rememberForTitle {
                $0.subtitlesOff = false
                $0.subtitleLanguage = track.lang ?? track.title
            }
        }
    }

    /// A choice of the user's holds for this session, whatever loads next, and
    /// goes into the title's playback memory when the setting says so.
    private func rememberForTitle(_ mutate: (inout TitlePlaybackSnapshot) -> Void) {
        guard let session else { return }
        var snapshot = titlePrefs ?? TitlePlaybackSnapshot()
        mutate(&snapshot)
        titlePrefs = snapshot
        guard preferences.rememberPlaybackPerTitle, session.persistsProgress else { return }
        LibraryStore.shared.perform { try LibraryStore.shared.updatePlaybackPrefs(details: session.details, mutate) }
    }

    func setAspectRatio(_ ratio: String) {
        aspectRatio = ratio
        videoView?.setAspectRatio(ratio)
    }

    var fillsScreen: Bool { preferences.videoFillsScreen }

    func setFillsScreen(_ fills: Bool) {
        preferences.videoFillsScreen = fills
        videoView?.setFillsScreen(fills)
    }

    /// Re-applies the persisted fill mode to a newly created video view.
    func applyVideoFill() {
        videoView?.setFillsScreen(fillsScreen)
    }

    func toggleFloatOnTop() {
        isFloatingOnTop.toggle()
        windowController?.setFloating(isFloatingOnTop)
    }

    func toggleFullScreen() {
        PlayerWindowController.shared.toggleFullScreen()
    }

    /// Tracks come from mpv's `track-list` only — mpv assigns the IDs, so any
    /// IDs derived from the link's `audioTracks` were wrong.
    func updateTracks(_ tracks: [MpvTrack]) {
        audioTracks = tracks.filter { $0.type == "audio" }
        subtitleTracks = tracks.filter { $0.type == "sub" }
        // The window takes the video's shape while it is still black, not
        // during the first frames. `handleVideoSize` has the last word.
        if phase == .loading, let size = tracks.first(where: { $0.type == "video" && $0.isSelected })?.displaySize {
            windowController?.setVideoAspectRatio(size)
        }
        applyRememberedTracks()
        selectPendingLocalSubtitleIfListed()
        SubtitleFinder.shared.tracksChanged(in: self)
    }

    /// What was heard and shown when another source took over that hasn't got it yet.
    @ObservationIgnored private var carriedSound: MpvTrack?
    @ObservationIgnored private var carriedSubtitle: MpvTrack?

    /// Selects the remembered (or globally preferred) audio/subtitle
    /// language once per load, as soon as matching tracks exist. Late
    /// subtitles keep getting a chance until one matches.
    private func applyRememberedTracks() {
        if let carried = carriedSound, let match = Self.track(like: carried, in: audioTracks) {
            carriedSound = nil
            if match.id != activeAudioTrackId {
                activeAudioTrackId = match.id
                videoView?.selectAudioTrack(match.id)
            }
        }
        if let carried = carriedSubtitle, let match = Self.track(like: carried, in: subtitleTracks) {
            carriedSubtitle = nil
            activeSubtitleTrackId = match.id
            videoView?.selectSubtitleTrack(match.id)
        }
        guard let request = loadRequest, trackPrefsAppliedForLoad != request.id else { return }
        let plan = TrackSelectionPolicy.plan(
            audio: audioTracks,
            subtitles: subtitleTracks,
            remembered: titlePrefs,
            preferredSubtitleLanguages: preferences.preferredSubtitleLanguages,
            autoSelectSubtitles: preferences.autoSelectSubtitles,
        )
        if let audio = plan.audioTrack, audio != activeAudioTrackId {
            activeAudioTrackId = audio
            videoView?.selectAudioTrack(audio)
            noteDisruption()
        }
        if let subtitle = plan.subtitleTrack, subtitle != activeSubtitleTrackId {
            activeSubtitleTrackId = subtitle
            videoView?.selectSubtitleTrack(subtitle)
            noteDisruption()
        }
        if plan.isComplete { trackPrefsAppliedForLoad = request.id }
    }

    // MARK: - Chapters & skip

    func updateChapters(_ chapters: [MpvChapter]) {
        self.chapters = chapters
        rebuildSkipSegments()
    }

    private func rebuildSkipSegments() {
        var segments = ChapterClassifier.segments(from: chapters, duration: clock.duration)
        if !segments.contains(where: { $0.kind == .intro }), let learned = titlePrefs?.introSegment {
            segments.append(learned)
        }
        skipSegments = segments.sorted { $0.start < $1.start }
        refreshActiveSkip(at: clock.elapsed)
    }

    private func refreshActiveSkip(at time: Double) {
        let active = skipSegments.first { $0.contains(time) }
        if active != activeSkip { activeSkip = active }
    }

    /// "Skip Intro" / "Skip Credits": jumps to the end of the active segment.
    /// Skipping credits with a next episode queued goes straight to it.
    func skipActiveSegment() {
        guard let segment = activeSkip else { return }
        if segment.kind == .credits, upNext != nil || (hasNextEpisode && preferences.continuousPlayback && !upNextDismissed) {
            playNextEpisode()
            return
        }
        seek(to: segment.end)
        activeSkip = nil
    }

    /// Manual skip for files without chapter markers (Android "skip op").
    func manualSkip() {
        seek(by: preferences.manualSkipSeconds)
        showHUD()
    }

    /// "Set Intro Start/End Here": teaches skip for this show's files that
    /// carry no chapters.
    func markIntro(start: Bool) {
        let position = elapsed
        guard position.isFinite, position >= 0 else { return }
        rememberForTitle { prefs in
            if start {
                prefs.introStart = position
                if let end = prefs.introEnd, end <= position { prefs.introEnd = nil }
            } else {
                prefs.introEnd = position
                if prefs.introStart == nil || (prefs.introStart ?? 0) >= position {
                    prefs.introStart = max(0, position - self.preferences.manualSkipSeconds)
                }
            }
        }
        rebuildSkipSegments()
        showNotice(start ? "Intro start saved for this show" : "Intro end saved — Skip Intro will appear on the next episodes")
    }

    func clearLearnedIntro() {
        rememberForTitle { $0.introStart = nil; $0.introEnd = nil }
        rebuildSkipSegments()
        showNotice("Saved intro cleared")
    }

    var hasLearnedIntro: Bool { titlePrefs?.introSegment != nil }

    // MARK: - Up Next

    private func evaluateUpNext(elapsed time: Double) {
        guard let session, session.persistsProgress, preferences.continuousPlayback, session.details.isSeries,
              !upNextDismissed, sleepTimer != .endOfEpisode, let next = nextEpisode(),
              let start = UpNextPolicy.countdownStart(
                  duration: clock.duration,
                  countdown: preferences.nextEpisodeCountdown,
                  creditsStart: skipSegments.last(where: { $0.kind == .credits })?.start,
              )
        else {
            if upNext != nil { cancelUpNext(dismissed: false) }
            return
        }
        if time >= start {
            guard upNext == nil else { return }
            let seconds = Double(preferences.nextEpisodeCountdown)
            upNext = UpNext(
                episode: next,
                label: Self.episodeLabel(for: next, fallbackIndex: session.details.episodes.firstIndex(of: next)),
                title: next.name,
                posterUrl: next.posterUrl ?? session.details.backgroundPosterUrl,
                total: seconds,
            )
            upNextRemaining = seconds
            upNextTask?.cancel()
            upNextTask = Task { [weak self] in await self?.runUpNextCountdown() }
        } else if upNext != nil {
            // Seeked back out of the credits: the countdown no longer applies.
            cancelUpNext(dismissed: false)
        }
    }

    /// Ticks only while the video is actually moving: pausing freezes the
    /// countdown, and so do buffering and a seek in progress. It used to keep
    /// counting through a stall and cut to the next episode before this one
    /// had finished.
    private func runUpNextCountdown() async {
        let tick = 0.25
        while !Task.isCancelled, upNext != nil {
            try? await Task.sleep(for: .milliseconds(Int(tick * 1000)))
            guard !Task.isCancelled, upNext != nil else { return }
            if phase == .ready, isPlaying, !isBuffering, seekTarget == nil {
                upNextRemaining = max(0, upNextRemaining - tick)
            }
            if upNextRemaining <= 0 {
                playNextEpisode()
                upNext = nil
                return
            }
        }
    }

    func playUpNextNow() {
        guard upNext != nil else { return }
        playNextEpisode()
        cancelUpNext(dismissed: false)
    }

    /// Moving on from the credits, or from the Up Next card, ends the
    /// episode, also when its position is short of the usual mark (a long
    /// ending, a scene after the credits).
    private func finishAtCredits() {
        guard session?.episode != nil, duration > 0, elapsed > duration * 0.5,
              upNext != nil || activeSkip?.kind == .credits else { return }
        persistProgress(notify: true, finished: true)
        creditsFinishedAt = elapsed
    }

    /// "Cancel": keep watching the credits; the episode then ends normally.
    func dismissUpNext() {
        cancelUpNext(dismissed: true)
    }

    private func cancelUpNext(dismissed: Bool) {
        upNextTask?.cancel()
        upNextTask = nil
        if upNext != nil { upNext = nil }
        upNextDismissed = dismissed
    }

    // MARK: - Sleep timer

    func setSleepTimer(minutes: Int?) {
        sleepTask?.cancel()
        sleepTask = nil
        guard let minutes, minutes > 0 else {
            sleepTimer = nil
            return
        }
        let deadline = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepTimer = .at(deadline)
        sleepTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(minutes * 60))
            guard !Task.isCancelled, let self, self.sleepTimer == .at(deadline) else { return }
            self.sleepTimerRanOut()
        }
        showNotice("Playback pauses in \(minutes) min")
    }

    /// The timed sleep timer reached its end (tests call it directly).
    func sleepTimerRanOut() {
        sleepTimer = nil
        setPlaying(false)
        showNotice("Sleep timer — playback paused")
    }

    func setSleepAtEndOfEpisode() {
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = .endOfEpisode
        cancelUpNext(dismissed: false)
        showNotice("Playback stops after this episode")
    }

    // MARK: - Screenshot & frame step

    func takeScreenshot() {
        guard let session else { return }
        let directory = preferences.screenshotDirectory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            showNotice("Couldn't create the screenshot folder")
            return
        }
        let stamp = WatchProgressPolicy.timestamp(elapsed).replacing(":", with: ".")
        let base = DownloadService.sanitizedFileName("\(session.details.name) \(session.episode == nil ? "" : session.episodeLabel) \(stamp)")
        var url = directory.appendingPathComponent(base).appendingPathExtension("png")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(base) \(counter)").appendingPathExtension("png")
            counter += 1
        }
        // Success is announced by the engine's reply, once the file exists.
        guard let videoView else { showNotice("Couldn’t save the screenshot."); return }
        videoView.takeScreenshot(to: url)
    }

    /// G: saves the frame on screen, without subtitles, to the gallery's
    /// Unsorted (ADR-0024). Playback carries on; the engine's reply files it.
    /// Returns false when no frame was asked for; otherwise `completion`, if
    /// given, is told once whether the still was filed.
    @discardableResult
    func saveStill(completion: (@MainActor @Sendable (Result<GalleryStillSummary, any Error>) -> Void)? = nil) -> Bool {
        guard let session, !AppLock.shared.isLocked else { return false }
        let store = LibraryStore.shared
        let storeName = store.galleryStoreName
        let owner: LibraryStore.ProfileOperationContext
        do {
            owner = try store.captureProfileOperation()
            try store.galleryFiles.prepareFolder(storeName: storeName)
        } catch {
            showNotice("Couldn’t save the still.")
            return false
        }
        guard let videoView else { showNotice("Couldn’t save the still."); return false }
        let id = UUID().uuidString
        let url = store.galleryFiles.imageURL(stillID: id, storeName: storeName)
        // A trailer keeps the title for its caption but has no moment to return to.
        let capture = GalleryCapture(details: session.details, episode: session.episode, positionSeconds: elapsed,
                                     resumable: session.persistsProgress)
        pendingStills[url] = PendingStill(id: id, capture: capture, owner: owner, storeName: storeName,
                                          viewID: ObjectIdentifier(videoView), completion: completion)
        videoView.takeStill(to: url)
        return true
    }

    /// The video view closed before mpv answered these stills, and mpv's core
    /// is gone, so each frame is either written in full or never will be.
    /// A written frame is filed as usual; a missing
    /// one is reported, because the player that would have said so is gone.
    func settleUnansweredStills(fromView viewID: ObjectIdentifier) {
        let unanswered = pendingStills.filter { $0.value.viewID == viewID }
        guard !unanswered.isEmpty else { return }
        for (url, pending) in unanswered {
            pendingStills[url] = nil
            Task {
                do {
                    let still = try await LibraryStore.shared.addGalleryStill(id: pending.id, capture: pending.capture,
                                                                              owner: pending.owner, storeName: pending.storeName)
                    pending.completion?(.success(still))
                    DaemonLog.client("player.still_filed_after_close")
                    AppState.shared.presentNotice("Still saved to the Gallery")
                } catch is CancellationError {
                    // The profile changed while the frame was written.
                    pending.completion?(.failure(CancellationError()))
                } catch {
                    pending.completion?(.failure(error))
                    DaemonLog.client("player.still_lost", fields: ["reason": "player_closed"])
                    AppState.shared.presentNotice("The still wasn’t saved because the player closed before the frame was written.")
                }
            }
        }
    }

    private func stillSaved(_ id: String) {
        savedStillID = id
        showNotice("Still saved to the Gallery")
        savedStillTask?.cancel()
        savedStillTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, self?.savedStillID == id else { return }
            self?.savedStillID = nil
        }
    }

    /// Hides the Add to Board button once the still is filed.
    func dismissSavedStill() {
        savedStillTask?.cancel()
        savedStillID = nil
    }

    /// Hands the current stream (with its headers and position) to an
    /// external player and pauses here.
    /// A stream with headers the external player can't be given safely is
    /// handed over as an engine relay address with none (see
    /// `ExternalPlayer.needsRelay`). The relay session lives while the player
    /// reads it and expires with the relay's idle rules or the engine.
    func openExternally(with external: ExternalPlayer) {
        guard let link = activeLink else { return }
        let title = displayTitle, position = elapsed
        guard session?.localResource == nil, external.needsRelay(link) else {
            launchExternally(external, link: link, title: title, startAt: position, relayedURL: nil)
            return
        }
        let register = registerRelay
        let resources = [MediaRelayResourceDto(url: link.url, headers: link.headers)]
        Task { [weak self] in
            do {
                // Shielded like playback relays: the session is never abandoned mid-registration.
                let relay = try await Task { try await register(resources) }.value
                guard let url = relay.urls.first else { throw MediaResourcePolicy.Rejection.credentialedStream }
                self?.launchExternally(external, link: link, title: title, startAt: position, relayedURL: url)
            } catch {
                DaemonLog.client("player.external_relay_unavailable")
                self?.showNotice(MediaResourcePolicy.Rejection.credentialedStream.localizedDescription)
            }
        }
    }

    private func launchExternally(_ external: ExternalPlayer, link: StreamLinkDto, title: String?, startAt: Double, relayedURL: String?) {
        do {
            try external.open(link, title: title, startAt: startAt, authorizedLocal: session?.localResource, relayedURL: relayedURL)
            setPlaying(false)
            persistProgress(notify: true)
            showNotice("Opened in \(external.rawValue)")
        } catch {
            showNotice(error.localizedDescription)
        }
    }

    func frameStep(forward: Bool) {
        guard session != nil else { return }
        videoView?.frameStep(forward: forward)
        showHUD()
    }

    // MARK: - Episodes

    private func refreshEpisodeNeighbours() {
        hasPreviousEpisode = previousEpisode() != nil
        hasNextEpisode = nextEpisode() != nil
    }

    private func previousEpisode() -> EpisodeDto? {
        session.flatMap { $0.sequence.previous(before: $0.episode) }
    }

    private func nextEpisode() -> EpisodeDto? {
        session.flatMap { $0.sequence.next(after: $0.episode) }
    }

    func playPreviousEpisode() {
        guard let prev = previousEpisode() else { return }
        playEpisode(prev)
    }

    func playNextEpisode() {
        guard let next = nextEpisode() else { return }
        finishAtCredits()
        playEpisode(next)
    }

    func playEpisode(_ episode: EpisodeDto) {
        // One transition at a time: the end of the file, the Up Next
        // countdown and a click can all ask for the next episode within the
        // same moment, before the first request's task has run. Claimed
        // here, synchronously, the others find the player already resolving.
        // A different episode picked meanwhile replaces the claim: the latest
        // request is the one that plays.
        guard let session, !(phase == .resolving && claimedEpisodeData == episode.data) else { return }
        claimedEpisodeData = episode.data
        transitionTargetEpisode = episode
        episodeTransition &+= 1
        let transition = episodeTransition
        phase = .resolving
        error = nil
        pendingTitle = "\(session.details.name) — \(Self.episodeLabel(for: episode, fallbackIndex: session.details.episodes.firstIndex(of: episode)))"
        cancelUpNext(dismissed: false)
        resetStallTracking()
        let position = savedPosition(of: episode, in: session)
        announcesResumeOf = position != nil && preferences.resumeBehavior == .ask ? episode.data : nil
        let local = session.localResource != nil || !isOnline() ? localCopy(session.details, episode) : nil
        Task { [weak self] in
            guard let self, self.episodeTransition == transition else { return }
            await self.play(details: session.details, episode: episode, resumeAt: position, preferences: self.preferences,
                            localMediaURL: local, activates: false)
        }
    }

    /// The downloaded file of an episode, while it is on disk. A session
    /// that plays from disk goes on from disk, and one that lost the network
    /// falls back to it; a stream goes on streaming.
    @ObservationIgnored var localCopy: @MainActor (DetailsDto, EpisodeDto) -> URL? = { details, episode in
        DownloadService.shared.completedRecord(provider: details.provider, episodeData: episode.data)?.destinationURL
    }

    /// The next episode follows this one from disk: there are no links to look for.
    private func followsFromDisk(_ next: EpisodeDto, in session: Session) -> Bool {
        session.localResource != nil && localCopy(session.details, next) != nil
    }

    /// Where an episode opened from the player starts: where it was left,
    /// unless Settings ▸ Playback says to start over. There is no dialog over
    /// the video, so "ask" resumes and says so.
    private func savedPosition(of episode: EpisodeDto, in session: Session) -> Double? {
        guard session.persistsProgress, !isLive, preferences.resumeBehavior != .alwaysStartOver else { return nil }
        let progress = LibraryStore.shared.readForDisplay(or: [:], { try LibraryStore.shared.episodeProgress(details: session.details) })
        return progress[episode.data].flatMap { $0.isResumable ? $0.positionSeconds : nil }
    }

    @ObservationIgnored private var transitionTargetEpisode: EpisodeDto?
    @ObservationIgnored private var claimedEpisodeData: String?
    /// Bumped by every episode request and by close: an earlier request's task finds itself replaced.
    @ObservationIgnored private var episodeTransition: UInt64 = 0

    /// Warms the daemon's link cache for the next episode so auto-advance
    /// starts instantly, and keeps the links for the preload. Failures
    /// are irrelevant: the next episode then resolves as usual.
    private func prefetchNextEpisodeLinks() {
        guard !prefetchIssued, let session, let next = nextEpisode(), !next.data.isEmpty else { return }
        prefetchIssued = true
        guard !followsFromDisk(next, in: session) else { return }
        fetchNextEpisodeLinks(provider: session.details.providerKey, data: next.data, reason: "ahead")
    }

    private func fetchNextEpisodeLinks(provider: String, data: String, reason: String) {
        guard let session else { return }
        let generation = playGeneration
        let feed = PrefetchFeed(prefetchStream(provider, data))
        prefetch = Prefetch(generation: generation, provider: provider, detailsURL: session.details.url, data: data, feed: feed)
        prefetchTask = Task { [weak self] in
            do { for try await _ in feed.replay() {} } catch {}
            guard !Task.isCancelled, let self, self.playGeneration == generation else { return }
            self.prefetch = nil
            let usable = self.prepareNextEpisode(data: data, links: feed.links, subtitles: feed.subtitles)
            DaemonLog.client("player.prefetch", fields: [
                "reason": reason, "outcome": feed.failure != nil && feed.links.isEmpty ? "failed" : usable == 0 ? "none" : "ok",
                "links": String(usable),
            ])
        }
    }

    /// The next-episode fetch in flight, for exactly the episode it resolves.
    private struct Prefetch {
        let generation: Int
        let provider: String
        let detailsURL: String
        let data: String
        let feed: PrefetchFeed
    }
    @ObservationIgnored private var prefetch: Prefetch?

    private func cancelPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetch?.feed.cancel()
        prefetch = nil
    }

    /// When the next episode's links are fetched: with time to find them, open
    /// the stream and load its beginning before this episode ends. Earlier if
    /// Up Next or the credits begin first, since either can start the next
    /// episode.
    static func prefetchStart(duration: Double, upNextStart: Double?, creditsStart: Double?) -> Double {
        var start = max(prefetchThreshold * duration, duration - prefetchLeadTime)
        if let upNextStart, upNextStart < start { start = upNextStart }
        if let creditsStart, creditsStart > duration * 0.5, creditsStart < start { start = creditsStart }
        return start
    }

    private func prefetchNextEpisodeIfDue(elapsed: Double) {
        guard !prefetchIssued, clock.duration > 0 else { return }
        let creditsStart = skipSegments.last(where: { $0.kind == .credits })?.start
        let upNextStart = UpNextPolicy.countdownStart(
            duration: clock.duration, countdown: preferences.nextEpisodeCountdown, creditsStart: creditsStart)
        guard elapsed >= Self.prefetchStart(duration: clock.duration, upNextStart: upNextStart, creditsStart: creditsStart)
        else { return }
        prefetchNextEpisodeLinks()
    }

    /// Prepared links that outlived their lifetime before the preload window
    /// (a long pause, say) are fetched again in the background, once.
    private func renewPreparedEpisodeIfExpired(elapsed: Double) {
        guard !prefetchRenewed, let session, clock.duration > 0, clock.duration - elapsed <= Self.prefetchLeadTime,
              let prepared = nextEpisodeLinks, ContinuousClock.now >= prepared.expiresAt,
              let next = nextEpisode(), next.data == prepared.data else { return }
        prefetchRenewed = true
        guard !followsFromDisk(next, in: session) else { return }
        fetchNextEpisodeLinks(provider: session.details.providerKey, data: prepared.data, reason: "expired")
    }

    /// The next episode's resolved links (from the prefetch; tests call it
    /// directly). Returns how many of them are usable.
    @discardableResult
    func prepareNextEpisode(data: String, links: [StreamLinkDto], subtitles: [SubtitleDto] = []) -> Int {
        guard let session, nextEpisode()?.data == data else { return 0 }
        let usable = links.filter { (try? MediaResourcePolicy.validate($0)) != nil }
        guard !usable.isEmpty else { return 0 }
        nextEpisodeLinks = PreparedEpisode(
            provider: session.details.providerKey, detailsURL: session.details.url, data: data, links: usable,
            subtitles: subtitles.filter { (try? PlaybackSubtitle.remote($0)) != nil },
            expiresAt: ContinuousClock.now.advanced(by: preparedLifetime))
        queueNextEpisodeIfDue(elapsed: clock.elapsed)
        return usable.count
    }

    // MARK: - Next-episode preload (section 7)

    /// Links found ahead of time are kept as long as the Android app keeps
    /// them. One that expired sooner is refused, and fresh ones are fetched.
    static let preparedEpisodeLifetime: Duration = .seconds(20 * 60)
    /// The links the show's page began finding for exactly this episode, if
    /// still fresh. Tests replace it.
    @ObservationIgnored var takeEarlyLinks: @MainActor (_ provider: String, _ detailsURL: String, _ data: String?) -> PrefetchFeed? = {
        TitleWarmup.shared.takeEarlyLinks(provider: $0, detailsURL: $1, data: $2)
    }
    @ObservationIgnored var preparedLifetime: Duration = PlayerViewModel.preparedEpisodeLifetime
    /// The next episode as the prefetch resolved it, for exactly the title it belongs to.
    private struct PreparedEpisode {
        let provider: String
        let detailsURL: String
        let data: String
        let links: [StreamLinkDto]
        let subtitles: [SubtitleDto]
        let expiresAt: ContinuousClock.Instant
    }
    @ObservationIgnored private var nextEpisodeLinks: PreparedEpisode?
    /// What was queued: the link, so a load of exactly it switches instead.
    @ObservationIgnored private(set) var queuedNext: (data: String, link: StreamLinkDto, url: String)?

    /// Queues the next episode's best link near the end of this one, when it
    /// will play automatically and is a plain stream (no separate audio, no
    /// relay). mpv opens it once this file has arrived whole.
    private func queueNextEpisodeIfDue(elapsed: Double) {
        guard queuedNext == nil, let session, session.persistsProgress, session.localResource == nil,
              session.details.isSeries, preferences.continuousPlayback, !upNextDismissed,
              sleepTimer != .endOfEpisode, clock.duration > 0, clock.duration - elapsed <= Self.prefetchLeadTime,
              let next = nextEpisode(), let prepared = nextEpisodeLinks, prepared.data == next.data,
              ContinuousClock.now < prepared.expiresAt else { return }
        let ranked = rankLinks(prepared.links, remembered: titlePrefs?.rememberedSource)
        // An encrypted stream needs its key as a per-file option, which a queued entry cannot carry.
        guard let best = ranked.first, best.drm == nil,
              (try? MediaResourcePolicy.validate(best)) != nil,
              let plan = try? Self.loadPlan(for: best), plan.audioTracks.isEmpty else { return }
        queuedNext = (next.data, best, plan.resource.url)
        videoView?.queueNext(url: plan.resource.url, headers: best.headers, isFile: StreamFit.isSingleFile(best))
        DaemonLog.client("player.preload_queued", fields: ["remaining": String(Int(clock.duration - elapsed))])
    }

    /// Seeking back out of the preload window drops the queued episode.
    private func cancelQueuedNextIfOutOfWindow(elapsed: Double) {
        guard queuedNext != nil, clock.duration > 0, clock.duration - elapsed > Self.prefetchLeadTime + 30 else { return }
        queuedNext = nil
        videoView?.cancelQueuedNext()
    }

    // MARK: - Close

    /// - Parameter fromWindow: true when the window itself is closing
    ///   (`windowWillClose`), so the controller must not be asked to close it
    ///   again.
    func close(fromWindow: Bool = false) {
        guard isActive || error != nil else { return }
        learnNearEnd()
        noteLoadEnded(shown: false)
        playGeneration += 1
        episodeTransition &+= 1
        endStartTimeline("closed")
        startTimeline = nil
        claimedEpisodeData = nil
        transitionTargetEpisode = nil
        announcesResumeOf = nil
        cancelResolution()
        cancelLiveRecovery()
        cancelPrefetch()
        loadDeadlineTask?.cancel()
        silentSourceTask?.cancel()
        companionTask?.cancel()
        dropStandby()
        clearQualities()
        loadDeadlineTask = nil
        releaseVerifier()
        releaseWorker()
        releaseRelay(cancelPending: true)
        persistProgress(notify: true)
        creditsFinishedAt = nil
        unreachedResume = nil
        sessionProfileID = nil
        progressFailureShown = false
        NowPlayingService.shared.clearNowPlaying()
        queuedNext = nil
        nextEpisodeLinks = nil
        session = nil
        playbackKind = .unknown
        requestedLive = false
        lastPlayRequest = nil
        lastTrailer = nil
        awaitsSession = false
        startsPaused = false
        keepsPendingChoice = false
        failureSparesSource = false
        isFollowingLive = false
        seekableRanges = []
        canSeek = nil
        awaitingLateCandidate = false
        loadRequest = nil
        scrubPreviews.configure(source: nil)
        pendingTitle = nil
        phase = .idle
        isBuffering = false
        videoView = nil
        // The window can go without the pointer leaving its controls, or
        // without a word about leaving full screen; the picture's shape
        // belonged to the engine that goes with it.
        isInteractingWithHUD = false
        isFullScreen = false
        isOutOfSight = false
        aspectRatio = "-1"
        hudHideTask?.cancel()
        hudHideTask = nil
        hudHideDeadline = nil
        hudVisible = true
        error = nil
        isPlaying = false
        pausedByFailure = false
        isFloatingOnTop = false
        pendingResumeCheck = nil
        noticeTask?.cancel()
        notice = nil
        resetPerFileState()
        upNextDismissed = false
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = nil
        titlePrefs = nil
        updateDisplaySleepAssertion()
        FindSubtitlesWindow.dismiss()
        if !fromWindow {
            windowController?.closeWindow()
        }
    }

    // MARK: - HUD auto-hide (Design.md: 2.5 s cursor inactivity)

    var isInteractingWithHUD = false {
        didSet {
            guard isInteractingWithHUD != oldValue else { return }
            if isInteractingWithHUD {
                if !hudVisible { hudVisible = true }
                hudHideDeadline = nil
            } else {
                scheduleHUDHide()
            }
        }
    }

    func showHUD() {
        if !hudVisible { hudVisible = true }
        scheduleHUDHide()
    }

    /// Pushes the hide deadline forward. One long-lived task sleeps until the
    /// (possibly moved) deadline — mouse-move bursts no longer allocate a Task
    /// per event.
    func scheduleHUDHide() {
        guard !isInteractingWithHUD, isPlaying, phase == .ready || phase == .loading || phase == .recovering else {
            hudHideDeadline = nil
            return
        }
        hudHideDeadline = .now + .milliseconds(2500)
        guard hudHideTask == nil else { return }
        hudHideTask = Task { [weak self] in
            await self?.runHUDHideLoop()
        }
    }

    private func runHUDHideLoop() async {
        defer { hudHideTask = nil }
        while let deadline = hudHideDeadline {
            try? await Task.sleep(until: deadline, clock: .continuous)
            if Task.isCancelled { return }
            guard let current = hudHideDeadline else { return }
            if current <= .now {
                hudHideDeadline = nil
                if !isInteractingWithHUD, isPlaying, hudVisible {
                    hudVisible = false
                }
                return
            }
        }
    }

    // MARK: - Progress bookkeeping

    func handleProgress(elapsed newElapsed: Double, duration newDuration: Double) {
        // While the next session resolves, or after a failure, these are the
        // outgoing file's ticks: they must not save progress under it or
        // start its countdown again.
        guard session != nil, phase != .resolving, phase != .failed else { return }
        if newDuration > 0, newDuration != clock.duration {
            clock.duration = newDuration
            // Chapter ends at the file end depend on the duration.
            if !chapters.isEmpty { rebuildSkipSegments() }
        }
        if newDuration > 0, leaveShorterFile() { return }
        // Until the engine confirms the seek, pre-seek ticks would snap
        // the scrubber back to the old position.
        if let target = seekTarget {
            guard abs(newElapsed - target) < 2 else { return }
            seekTarget = nil
        }
        if newElapsed != clock.elapsed {
            if isLive {
                if newElapsed < clock.elapsed { liveHealth.interrupt() }
                // Healthy again for long enough: the next interruption gets a full budget.
                if phase == .ready, isPlaying, !isBuffering, liveHealth.recordProgress() { recoveryBudget.reset() }
            }
            clock.elapsed = newElapsed
            showedPlayback = true
        }
        // No position to save, no end to prepare for.
        if isLive { return }

        // Time-based throttle on forward playback; a backward jump resets the
        // mark so the next tick persists promptly.
        if newElapsed < lastPersistedAt {
            lastPersistedAt = newElapsed
        } else if newElapsed - lastPersistedAt >= Self.progressPersistInterval {
            lastPersistedAt = newElapsed
            persistProgress(notify: false)
            updateNowPlaying()
        }

        considerQuality()
        prepareForARunDry()
        prefetchNextEpisodeIfDue(elapsed: newElapsed)
        renewPreparedEpisodeIfExpired(elapsed: newElapsed)
        queueNextEpisodeIfDue(elapsed: newElapsed)
        cancelQueuedNextIfOutOfWindow(elapsed: newElapsed)

        refreshActiveSkip(at: newElapsed)
        evaluateUpNext(elapsed: newElapsed)
    }

    private func updateNowPlaying() {
        guard let session else { return }
        // A poster the user chose wins (ADR-0025).
        let customPoster = LibraryStore.shared.customPoster(for: session.details)
        NowPlayingService.shared.updateNowPlaying(
            title: session.details.name,
            subtitle: session.episode == nil ? nil : session.episodeLabel,
            duration: duration,
            elapsed: elapsed,
            rate: isPlaying ? speed : 0.0,
            isPlaying: isPlaying,
            artworkURL: customPoster ?? session.details.backgroundPosterUrl ?? session.details.posterUrl,
            isLive: isLive,
            canSeek: allowsSeeking,
            artworkHeaders: customPoster == nil ? session.details.posterHeaders : nil,
        )
    }

    /// - Parameter notify: progress-only writes during playback skip the
    ///   library's observation bump, which re-rendered and re-queried the
    ///   whole main window every few seconds. Session boundaries notify.
    ///
    /// A failed periodic write is logged every time but shown at most once
    /// per session: the store keeps the unsaved position (journal) and later
    /// writes retry it. A session boundary (`notify`) always reports.
    /// - Parameter finished: the episode is over whatever its position says.
    private func persistProgress(notify: Bool, finished: Bool = false) {
        // A live channel is a visit, not a position (recordLiveVisitIfNeeded).
        guard let session, session.persistsProgress, !isLive, showedPlayback, !shorterFile else { return }
        if let sessionProfileID, sessionProfileID != ProfileStore.shared.activeID {
            return
        }
        let finished = finished || creditsFinishedAt.map { elapsed >= $0 - 1 } == true
        if let point = unreachedResume {
            if !finished, elapsed < Self.restartKeepsPosition, elapsed < point { return }
            unreachedResume = nil
        }
        let save = {
            try LibraryStore.shared.recordProgress(
                details: session.details,
                episode: session.episode,
                progressSeconds: self.elapsed,
                totalDurationSeconds: self.duration,
                notifyObservers: notify,
                finished: finished,
            )
        }
        if notify {
            LibraryStore.shared.perform(save)
            return
        }
        do { try save() } catch {
            DaemonLog.client("player.progress_save_failed", fields: ["error": error.localizedDescription])
            guard !progressFailureShown else { return }
            progressFailureShown = true
            AppState.shared.presentError("Couldn't save your progress: \(error.localizedDescription)")
        }
    }

    /// The periodic progress failure has been shown for this session.
    @ObservationIgnored private var progressFailureShown = false

    // MARK: - Display sleep

    /// Whether playback keeps the Mac awake now.
    var holdsMacAwake: Bool { displaySleepActivity != nil }
    /// Whether it keeps the display on as well: only while there is a picture to see.
    /// The lock closes the player when the display goes dark, so with it on
    /// the display stays on for the sound as well.
    var holdsDisplayAwake: Bool { holdsMacAwake && (!isOutOfSight || AppLock.shared.isLockEnabled) }

    /// vo=libmpv cannot inhibit display sleep itself; hold an activity while
    /// a session is actually playing. Its sound goes on when the player is
    /// minimized or covered, but the display may turn off then: it used to
    /// stay on for a picture nobody saw.
    private func updateDisplaySleepAssertion(anew: Bool = false) {
        let shouldHold = isPlaying && session != nil
        if anew || !shouldHold, let activity = displaySleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            displaySleepActivity = nil
        }
        if shouldHold, displaySleepActivity == nil {
            displaySleepActivity = ProcessInfo.processInfo.beginActivity(
                options: isOutOfSight && !AppLock.shared.isLockEnabled ? .userInitiated : [.idleDisplaySleepDisabled, .userInitiated],
                reason: "Video playback",
            )
        }
    }

    static func episodeLabel(for episode: EpisodeDto, fallbackIndex: Int?) -> String {
        switch (episode.season, episode.episode) {
        case let (season?, episodeNumber?):
            return "S\(season), E\(episodeNumber)"
        case (nil, let episodeNumber?):
            return "Episode \(episodeNumber)"
        case (_, nil):
            if let fallbackIndex { return "Episode \(fallbackIndex + 1)" }
            return episode.name ?? "Episode"
        }
    }
}

extension MetalVideoView: PlayerTransport {}

// MARK: - A source that gets ready behind the playing one (docs/adr/0033-standby-player.md)

extension PlayerViewModel {
    /// Loads a link in a second player behind this one. False when there is
    /// no room for one, or the link needs the engine's relay.
    @discardableResult
    private func standBy(with index: Int, for purpose: StandbySource.Purpose, at position: Double?, quality: Int? = nil) -> Bool {
        guard let stage, !isLive, let session, session.localResource == nil, session.links.indices.contains(index) else { return false }
        let link = session.links[index]
        guard let plan = try? Self.loadPlan(for: link), let audio = try? plan.audioTracks.map(PlaybackAudio.remote) else { return false }
        dropStandby()
        var request = streamRequest(number: newLoadNumber(), resource: plan.resource, audioTracks: audio, link: link,
                                    startAt: position.flatMap { $0 > 1 ? $0 : nil })
        request.loading.standsBy = true
        request.loading.startsExactly = !purpose.isForStart
        if let quality { request.loading.hls = HLSPlan(isCertain: true, wanted: quality, ladder: ladder) }
        let new = StandbySource(request: request, link: link, purpose: purpose)
        standby = new
        new.transport = stage.prepareStandby(request)
        guard standby === new, let transport = new.transport else {
            if standby === new { standby = nil }
            return false
        }
        applyUserSettings(to: transport)
        DaemonLog.client("player.standby", fields: ["for": purpose.name, "mirror": String(index + 1)])
        if !purpose.isForStart { limitStandby(new) }
        return true
    }

    /// How long a source may take to get ready while another one plays. One
    /// that is due takes over then as it is.
    private static let standbyLimit: (ready: Duration, due: Duration) = (.seconds(30), .seconds(10))

    private func limitStandby(_ source: StandbySource) {
        source.limit?.cancel()
        let time = source.isDue ? Self.standbyLimit.due : Self.standbyLimit.ready
        source.limit = Task { [weak self, weak source] in
            try? await Task.sleep(for: time)
            guard !Task.isCancelled, let self, let source, self.standby === source else { return }
            if source.isDue { self.takeOver(because: "due") } else { self.giveUpStandby() }
        }
    }

    private func dropStandby() {
        guard let old = standby else { return }
        standby = nil
        old.stop()
        stage?.dropStandby()
        guard restsForStandby else { return }
        restsForStandby = false
        videoView?.setBufferPlan(appliedBufferPlan)
    }

    /// - Parameter failed: it can't be had, now or later.
    private func giveUpStandby(failed: Bool = false) {
        if case .quality(let bandwidth) = standby?.purpose {
            if failed { qualityWatch?.failed(bandwidth) } else { qualityWatch?.gaveUp() }
            // Picked by hand, but it can't be had.
            pickedQuality = nil
        }
        if standby?.purpose == .rescue { lateRescue = loadRequestCounter }
        dropStandby()
    }

    /// The change comes once the other source is ready. False when it can't
    /// be made ready first.
    /// - Parameters:
    ///   - exactly: only this source will do, not another one that got ready already.
    ///   - orElse: when it could not be loaded after all.
    private func changeWhenReady(to index: Int, exactly: Bool = false, noting: @escaping @MainActor () -> Void,
                                 orElse: @escaping @MainActor () -> Void) -> Bool {
        let isReady = standby?.purpose == .rescue && (!exactly || standby?.link == session?.links[index])
        if !isReady { guard standBy(with: index, for: .rescue, at: elapsed) else { return false } }
        guard let standby else { return false }
        standby.isDue = true
        standby.onTakeover = noting
        standby.onFailure = orElse
        limitStandby(standby)
        considerTakeover()
        return true
    }

    /// What the second player says about its file.
    func handleStandby(_ report: PlayerReport) {
        guard let standby else { return }
        switch report {
        case .failed(let reason):
            standbyFailed(reason)
        case .engineFailed:
            // No second player on this Mac now: when its time has come, it loads in place of the first one.
            let index = session?.links.firstIndex(of: standby.link)
            giveUpStandby()
            if standby.isDue, phase == .ready, let index {
                standby.onTakeover?()
                failover(to: index)
            }
        case .endOfFile:
            standbyFailed("premature_eof")
        case .property("seekable", let value) where value.boolValue == false && standby.position > 1:
            // It would start over instead of going on.
            standbyFailed("unseekable")
        case .property("duration", let value) where value.doubleValue.map({ $0 > 0 && $0 + 1 < standby.position }) == true:
            // Something shorter than the video, such as a notice in its place.
            standbyFailed("too_short")
        case .tracks(let tracks):
            standby.note(report)
            if !standby.purpose.isForStart {
                matchSound(tracks, in: standby)
                matchSubtitles(tracks, in: standby)
            }
        default:
            standby.note(report)
            considerTakeover()
        }
    }

    private func standbyFailed(_ reason: String) {
        guard let failed = standby else { return }
        DaemonLog.client("player.standby_failed", fields: ["for": failed.purpose.name, "reason": reason])
        if case .quality = failed.purpose { giveUpStandby(failed: true); return }
        // One that can only play from the start may still have to.
        if reason != "unseekable" || !failed.purpose.isForStart { failedLinkURLs.insert(failed.link.url) }
        if SetAsideHosts.isTheHosts(reason) { setAside.add(failed.link) }
        dropStandby()
        if failed.purpose.isForStart {
            startCompanion()
        } else if failed.isDue, phase == .ready {
            failed.onFailure?()
        }
    }

    /// The sound and subtitles the user hears and sees go on in the other source.
    /// - Parameter again: the user just chose, whatever was matched before.
    private func matchSound(_ tracks: [MpvTrack], in standby: StandbySource, again: Bool = false) {
        guard again || !standby.hasSound, let playing = playingSound else { return }
        let match = Self.track(like: playing, in: tracks)
        standby.hasSound = match != nil
        if let match, again || !match.isSelected { standby.transport?.selectAudioTrack(match.id) }
    }

    private func matchSubtitles(_ tracks: [MpvTrack], in standby: StandbySource, again: Bool = false) {
        guard again || !standby.hasSubtitles else { return }
        if let shown = shownSubtitle {
            let match = Self.track(like: shown, in: tracks)
            standby.hasSubtitles = match != nil
            if let match, again || !match.isSelected { standby.transport?.selectSubtitleTrack(match.id) }
        } else if again || tracks.contains(where: { $0.type == "sub" && $0.isSelected }) {
            standby.transport?.selectSubtitleTrack(0)
        }
    }

    private var playingSound: MpvTrack? { audioTracks.first { $0.id == activeAudioTrackId } }
    private var shownSubtitle: MpvTrack? { subtitleTracks.first { $0.id == activeSubtitleTrackId } }

    private static func track(like wanted: MpvTrack, in tracks: [MpvTrack]) -> MpvTrack? {
        let others = tracks.filter { $0.type == wanted.type }
        return others.first { $0.preferenceKey == wanted.preferenceKey }
            ?? others.first { $0.lang != nil && LanguageMatcher.code($0.lang) == LanguageMatcher.code(wanted.lang) }
    }

    /// Lets the source that stands by take over when it is time.
    private func considerTakeover() {
        guard let standby, standby.hasPicture else { return }
        switch standby.purpose {
        case .race:
            if phase == .loading { takeOver(because: "race") }
        case .reserve:
            break
        case .rescue:
            // At the limits of old, or sooner when it has proven better while
            // the playing one stands still. A source picked by hand gets all of its time.
            // It may have been switched off since.
            guard preferences.stallAction != .never else { dropStandby(); return }
            let isBetter = starvation.isStalled && learningLoad?.manual != true && pickedQuality == nil && standby.hasProvenFaster
            if phase == .ready, standby.isDue || isBetter { meet(standby) }
        case .quality:
            if phase == .ready { meet(standby) }
        }
    }

    private func meet(_ standby: StandbySource) {
        standby.waiting?.cancel()
        switch standby.meet(at: videoView?.playhead ?? elapsed, isMoving: isPlaying && !isBuffering, speed: speed) {
        case .takeOver:
            takeOver(because: "ready")
        case .wait(let seconds):
            standby.waiting = Task { [weak self, weak standby] in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled, let self, let standby, self.standby === standby else { return }
                self.considerTakeover()
            }
        case .jump(let target):
            standby.jump(to: target)
        case .giveUp:
            giveUpStandby()
        }
    }

    /// The source that stands by is the playing one from here on, with a
    /// picture or without.
    private func takeOver(because why: String) {
        // Another start, or an error the user has to answer, came first.
        guard let next = standby, let stage, let current = session, phase == .ready || phase == .loading else { return }
        guard let found = current.links.firstIndex(of: next.link) else { dropStandby(); return }
        let plays = isPlaying || pausedByFailure
        var isNewQuality = false
        if case .quality = next.purpose { isNewQuality = true }
        if why == "race", let slow = activeLink {
            learn(.slowStart, slow)
            if videoView?.hasAnswered == false { setAside.add(slow) }
        }
        // What the user hears and sees goes on, or follows when it is there.
        let (hadSound, hadSubtitles, wantedStart) = (playingSound, shownSubtitle, intendedStart)
        intendedStart = next.position
        next.onTakeover?()
        standby = nil
        next.stop()
        restsForStandby = false
        var fields = ["for": next.purpose.name, "why": why, "readyMs": String(Int((ContinuousClock.now - next.since) / .milliseconds(1)))]
        fields["mirror"] = String(found + 1)
        DaemonLog.client("player.takeover", fields: fields)
        videoView?.suspendFileEvents()
        loadRequestCounter = next.request.id
        learnLoadIssued(next.link, at: next.since, countsStart: next.purpose.isForStart, isNewQuality: isNewQuality)
        releaseRelay()
        queuedNext = nil
        // It moves up to the first one's place: whatever ranks between them is still untried.
        var links = current.links, index = found
        if found > current.selectedLinkIndex + 1 {
            index = current.selectedLinkIndex + 1
            links.insert(links.remove(at: found), at: index)
            session?.links = links
        }
        session?.selectedLinkIndex = index
        begin(next.request, link: next.link, isNewQuality: isNewQuality, after: ContinuousClock.now - next.since)
        if !isNewQuality { ownVerifier(for: current.persistsProgress ? next.link : nil) }
        if !next.purpose.isForStart {
            trackPrefsAppliedForLoad = next.request.id
            if !next.hasSound { carriedSound = hadSound }
            if !next.hasSubtitles { carriedSubtitle = hadSubtitles }
        }
        stage.bringStandbyForward(for: next.request, telling: next.log.replay)
        guard phase != .failed else { return }
        videoView?.setBufferPlan(.standard)
        if let videoView { applyUserSettings(to: videoView) }
        // The user jumped while both were loading.
        if next.purpose.isForStart, abs(wantedStart - next.position) > 1 { seek(to: wantedStart) }
        if plays {
            setPlaying(true)
        } else {
            videoView?.setPlaying(false)
        }
        updateNowPlaying()
    }
}

// MARK: - Streams with several qualities

extension PlayerViewModel {
    /// The playing stream offers several qualities, and which one it plays.
    func handleQualities(_ ladder: HLSLadder, playing: Int, rate: Double?) {
        guard let link = activeLink else { return }
        if let rate, let host = activeHost { connectionSpeed.record(host: host, bytesPerSecond: rate) }
        qualitiesOf = link.url
        self.ladder = ladder
        streamQualities = ladder.qualities.reversed()
        playingQuality = playing
        if qualityWatch == nil { qualityWatch = QualityWatch(current: playing) } else { qualityWatch?.changed(to: playing) }
    }

    /// The menu's name for a quality, with its speed where two have the same size.
    func label(of quality: HLSLadder.Quality) -> String {
        streamQualities.count { $0.label == quality.label } > 1 ? "\(quality.label), \(quality.speedLabel)" : quality.label
    }

    /// What is known about one stream's qualities says nothing about another's.
    private func forgetQualities(unless link: StreamLinkDto) {
        if qualitiesOf != link.url { clearQualities() }
    }

    private func clearQualities() {
        qualitiesOf = nil
        ladder = nil
        qualityWatch = nil
        if !streamQualities.isEmpty { streamQualities = [] }
        playingQuality = nil
        pickedQuality = nil
    }

    /// Up when the line has proven faster, down before the video in hand runs
    /// out. The source stays, so the setting for sources that keep buffering
    /// has no say here.
    private func considerQuality() {
        // A jump came between the user's pick and its picture.
        if let pickedQuality, pickedQuality != playingQuality, standby == nil, stage != nil, phase == .ready, seekTarget == nil {
            if ladder?.quality(pickedQuality).map({ changeQuality(to: $0) }) != true { self.pickedQuality = playingQuality }
            return
        }
        guard let ladder, let qualityWatch, pickedQuality == nil, standby == nil, stage != nil, phase == .ready, isPlaying, !isLive,
              seekTarget == nil, isOnline() else { return }
        var facts = QualityWatch.Facts(ahead: isBuffering ? 0 : bufferedAhead)
        // A full buffer reads only as fast as it plays.
        if pace.isIdle != true {
            facts.speed = (facts.ahead < qualityWatch.rules.lowOnVideo ? pace.averageRate() : pace.sustainedRate()).map { $0 * 8 }
        }
        facts.lately = activeHost.flatMap { connectionSpeed.rate(of: $0) }.map { $0 * 8 }
        facts.bitrate = pace.bitrate
        if clock.duration > 0 { facts.remaining = clock.duration - elapsed }
        guard let next = qualityWatch.next(in: ladder, facts) else { return }
        if !changeQuality(to: next) { self.qualityWatch?.gaveUp() }
    }

    /// The same stream in another quality, ready before it shows. False when
    /// that isn't possible.
    private func changeQuality(to quality: HLSLadder.Quality) -> Bool {
        guard let session, phase == .ready else { return false }
        let here = videoView?.playhead ?? elapsed
        // It gets ready a little ahead of the picture, within what is in hand.
        let goesDown = quality.bandwidth < (playingQuality ?? 0)
        let moves = isPlaying && !isBuffering
        let lead = moves ? min(goesDown ? 6 : 10, bufferedAhead * 0.6) : 0
        guard clock.duration <= 0 || here + lead < clock.duration - 3,
              standBy(with: session.selectedLinkIndex, for: .quality(quality.bandwidth), at: here + lead, quality: quality.bandwidth) else { return false }
        // The line is the new quality's until then.
        if moves, bufferedAhead > lead + 1 {
            restsForStandby = true
            videoView?.setBufferPlan(.resting)
        }
        return true
    }

    /// The user's pick in the menu; nil leaves it to the player again.
    func selectQuality(_ bandwidth: Int?) {
        guard let session, let ladder, bandwidth != pickedQuality else { return }
        if standby?.purpose.isForStart == false { dropStandby() }
        pickedQuality = bandwidth
        guard let bandwidth, let quality = ladder.quality(bandwidth), bandwidth != playingQuality else {
            considerQuality()
            return
        }
        if !changeQuality(to: quality) { failover(to: session.selectedLinkIndex) }
    }
}

// MARK: - Late mirrors

extension PlayerViewModel {
    /// A link that arrives after playback started joins the mirrors not tried
    /// yet, in the user's ranking: appended at the end, a better source that
    /// resolved a moment late was the last one failover ever reached.
    private func appendCandidate(_ link: StreamLinkDto) {
        guard let session, !session.links.contains(link) else { return }
        let split = min(session.selectedLinkIndex + 1, session.links.count)
        let untried = rankLinks(Array(session.links[split...]) + [link], remembered: titlePrefs?.rememberedSource)
        self.session?.links = Array(session.links[..<split]) + untried
        // Every earlier mirror failed and the card is up: this one may play.
        if phase == .failed, awaitingLateCandidate {
            awaitingLateCandidate = false
            failover(to: split, startAt: elapsed)
        }
    }
}

// MARK: - Live playback (ADR-0022)

extension PlayerViewModel {
    /// mpv's cached seekable ranges. Only a live stream's timeline is drawn
    /// from them; for a video they say how much is buffered.
    func handleSeekableRanges(_ ranges: [PlaybackRange]) {
        guard isLive else {
            noteBufferedRanges(ranges)
            return
        }
        let wasAllowed = allowsSeeking
        let valid = ranges.filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }
        if valid != seekableRanges { seekableRanges = valid }
        if wasAllowed != allowsSeeking { updateNowPlaying() }
    }

    /// Back to the live position: the stream is opened again, which is where
    /// a live playlist starts. Seeking to the end of the cache would only
    /// reach the newest data already downloaded.
    func goLive() {
        guard isLive, let session else { return }
        recoveryBudget.reset()
        failover(to: session.selectedLinkIndex, resumes: true)
    }

    private func recordLiveVisitIfNeeded() {
        guard isLive, !liveVisitRecorded, let session, session.persistsProgress, let owner = liveHistoryOwner else { return }
        liveVisitRecorded = LibraryStore.shared.perform { try LibraryStore.shared.recordLiveVisit(details: session.details, owner: owner) }
    }

    private func cancelLiveRecovery() {
        recoveryTask?.cancel()
        recoveryTask = nil
        recoveryDeferredByPause = false
        recoveryBudget.reset()
        liveHealth.interrupt()
    }

    /// A live stream reported its end. A broadcast that really finished says
    /// so in its playlist; anything else is an interruption. The playlist is
    /// asked once, here, and an unanswered question counts as an interruption.
    private func handleLiveEndOfFile() {
        guard let link = activeLink else { return }
        let generation = playGeneration
        let load = loadRequestCounter
        let inspect = inspectManifest
        phase = .recovering
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            let sample = try? await inspect(MediaRelayResourceDto(url: link.url, headers: link.headers))
            guard !Task.isCancelled, let self, self.playGeneration == generation, self.loadRequestCounter == load else { return }
            self.recoveryTask = nil
            if sample?.ended == true {
                DaemonLog.client("player.live_ended")
                self.close()
            } else {
                self.recoverLive(reason: "unexpected_eof")
            }
        }
    }

    /// Reconnects a live stream at its live position. One interruption gets
    /// `recoveryBudget`: a deadline and a few loads, with a growing pause
    /// between them. The first attempt asks the provider for fresh links (the
    /// usual cause is an expired address); later ones move to the next mirror
    /// when there is one. A first frame does not refill the budget — only
    /// playback that stayed healthy does — so a stream that dies every few
    /// seconds ends with an error instead of reconnecting forever.
    private func recoverLive(reason: String) {
        guard isLive, let session, recoveryTask == nil else { return }
        if !isPlaying {
            // Paused: nothing to keep alive. Reconnect when the user plays.
            recoveryDeferredByPause = true
            if phase == .recovering { phase = .ready }
            return
        }
        recoveryBudget.begin()
        guard let deadline = recoveryBudget.deadline, ContinuousClock.now < deadline,
              recoveryBudget.loads < recoveryBudget.maximumLoads else {
            fail(Self.liveGiveUpDetail(played: livePlayed, failure: liveFailure))
            return
        }
        let generation = playGeneration
        let load = loadRequestCounter
        let attempt = recoveryBudget.loads
        phase = .recovering
        error = nil
        isBuffering = false
        liveHealth.interrupt()
        loadDeadlineTask?.cancel()
        silentSourceTask?.cancel()
        resetStallTracking()
        DaemonLog.client("player.live_recovery", fields: ["reason": reason, "attempt": String(attempt + 1)])
        let pause = recoveryDelay * (1 << min(attempt, 2))
        let (refresh, online) = (freshLinks, isOnline)
        recoveryTask = Task { [weak self] in
            @MainActor func current() -> PlayerViewModel? {
                guard !Task.isCancelled, let self, self.playGeneration == generation, self.loadRequestCounter == load else { return nil }
                return self
            }
            @MainActor func expire(_ model: PlayerViewModel) {
                model.recoveryTask = nil
                model.fail("The live stream didn’t come back. Retry, or choose another source.")
            }
            do { try await Task.sleep(for: min(pause, max(.zero, ContinuousClock.now.duration(to: deadline)))) } catch { return }
            // Offline: wait for the network inside the same deadline rather than spend loads on it.
            while !online() {
                guard let model = current() else { return }
                guard ContinuousClock.now < deadline else { expire(model); return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            var fresh: [StreamLinkDto] = []
            if let model = current(), model.recoveryBudget.takeRefresh(),
               let data = session.episode?.data ?? session.details.movieData, !data.isEmpty {
                let remaining = max(1_000, Int(ContinuousClock.now.duration(to: deadline) / .milliseconds(1)))
                if let response = try? await refresh(session.details.providerKey, data, remaining) {
                    fresh = response.links.filter { (try? MediaResourcePolicy.validate($0)) != nil }
                }
            }
            guard let model = current() else { return }
            model.recoveryTask = nil
            guard model.recoveryBudget.takeLoad() else { expire(model); return }
            var index = model.session?.selectedLinkIndex ?? 0
            if !fresh.isEmpty {
                model.session?.links = model.rankLinks(fresh, remembered: model.titlePrefs?.rememberedSource)
                index = 0
            } else if attempt > 0, model.hasNextMirror {
                index += 1
            }
            guard let links = model.session?.links, links.indices.contains(index) else { expire(model); return }
            model.session?.selectedLinkIndex = index
            // issueLoad, not failover: failover is the user's or a mirror's
            // switch and would cancel the budget this reconnect is spending.
            guard model.issueLoad(link: links[index], startAt: nil), model.phase != .failed else { return }
            model.error = nil
            model.isPlaying = true
            model.videoView?.setPlaying(true)
        }
    }
}
