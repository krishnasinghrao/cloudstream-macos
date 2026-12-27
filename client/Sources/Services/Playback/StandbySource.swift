import Foundation

/// What a player engine says about its file. The playing engine's reports go
/// to the model as they come; those of a second one are kept until it plays.
enum PlayerReport {
    /// mpv began the file, before it connects.
    case started
    /// The stream is open, before its first picture.
    case opened
    /// The first picture, or the first one after a jump.
    case restarted
    case property(String, MpvValue)
    case tracks([MpvTrack])
    case chapters([MpvChapter])
    /// The stream has several qualities; the one that plays, by its bandwidth,
    /// and what the host delivered just now (bytes/s).
    case qualities(HLSLadder, playing: Int, rate: Double?)
    case endOfFile
    case failed(String)
    case engineFailed(String)
    case reply(MpvCommandReply)
}

/// The newest state a second engine reported, to be told once it takes over.
struct PlayerReportLog {
    private var started = false, opened = false, showed = false
    private var values: [(name: String, value: MpvValue)] = []
    private var tracks: [MpvTrack]?
    private var chapters: [MpvChapter]?
    private var qualities: PlayerReport?

    /// What is the player's own and not the file's: the second engine was
    /// paused, and has the user's volume already.
    private static let own: Set<String> = ["pause", "volume", "mute", "speed", "eof-reached"]

    mutating func add(_ report: PlayerReport) {
        switch report {
        case .started: started = true
        case .opened: opened = true
        case .restarted: showed = true
        case .property(let name, let value):
            guard !Self.own.contains(name) else { return }
            values.removeAll { $0.name == name }
            values.append((name, value))
        case .tracks(let new): tracks = new
        case .chapters(let new): chapters = new
        case .qualities: qualities = report
        case .endOfFile, .failed, .engineFailed, .reply: break
        }
    }

    /// In the order a file reports them: opened, its facts, then its picture.
    var replay: [PlayerReport] {
        var reports: [PlayerReport] = []
        if started { reports.append(.started) }
        if opened { reports.append(.opened) }
        if let qualities { reports.append(qualities) }
        if let tracks { reports.append(.tracks(tracks)) }
        if let chapters { reports.append(.chapters(chapters)) }
        reports += values.map { .property($0.name, $0.value) }
        if showed { reports.append(.restarted) }
        return reports
    }
}

/// A source that gets ready in a second player behind the first one, and takes
/// over once it has a picture (docs/adr/0033-standby-player.md).
@MainActor
final class StandbySource {
    enum Purpose: Equatable {
        /// The first source sends nothing: whichever shows a picture first plays.
        case race
        /// Takes over only when the first one is given up: it has another
        /// quality, or the user chose the first one for this title.
        case reserve
        /// The playing source keeps stopping.
        case rescue
        /// A better link, found just after the start.
        case upgrade
        /// Another quality of the stream that plays.
        case quality(Int)

        var name: String {
            switch self {
            case .race: "race"
            case .reserve: "reserve"
            case .rescue: "rescue"
            case .upgrade: "upgrade"
            case .quality: "quality"
            }
        }

        var isForStart: Bool { self == .race || self == .reserve }
    }

    /// Subtitles may be found while it loads.
    var request: StreamLoadRequest
    let link: StreamLinkDto
    var purpose: Purpose
    let since: ContinuousClock.Instant
    /// Owned by the stage that shows it.
    weak var transport: (any PlayerTransport)?
    private(set) var log = PlayerReportLog()
    /// It stands at `position` with a picture.
    private(set) var hasPicture = false
    /// It takes over as soon as it can, whatever it has proven.
    var isDue = false
    /// Said and noted when it takes over.
    var onTakeover: (@MainActor () -> Void)?
    /// What follows when it was due and could not be loaded.
    var onFailure: (@MainActor () -> Void)?
    /// Its tracks, as far as they are known.
    private(set) var tracks: [MpvTrack] = []
    var waiting: Task<Void, Never>?
    var limit: Task<Void, Never>?
    /// It plays the track that the user hears, and shows the subtitles they see.
    var hasSound = false
    var hasSubtitles = false
    /// It has the same sound as the one that plays: tracks are matched to what
    /// the user hears. Otherwise they are chosen as for a new file.
    var carriesTracks = true

    /// Where its picture is, or will be after the jump under way.
    private(set) var position: Double
    private var jumps = 0
    /// It loaded clearly faster than the video plays.
    private(set) var hasProvenFaster = false
    private var openedAt: ContinuousClock.Instant?

    init(request: StreamLoadRequest, link: StreamLinkDto, purpose: Purpose, now: ContinuousClock.Instant = .now) {
        self.request = request
        self.link = link
        self.purpose = purpose
        position = request.startAt ?? 0
        since = now
    }

    func note(_ report: PlayerReport, now: ContinuousClock.Instant = .now) {
        log.add(report)
        switch report {
        case .opened: openedAt = openedAt ?? now
        case .tracks(let new): tracks = new
        case .restarted:
            hasPicture = true
        case .property("demuxer-cache-state", .ranges(let ranges)):
            let ahead = ranges.first { $0.start - 1 <= position && position <= $0.end }.map { $0.end - position } ?? 0
            if hasPicture, let openedAt, ahead >= Self.proof.seconds, ahead >= Self.proof.pace * ((now - openedAt) / .seconds(1)) {
                hasProvenFaster = true
            }
        default: break
        }
    }

    func stop() {
        waiting?.cancel()
        limit?.cancel()
    }

    /// How much video a source has to bring, and how much faster than it plays,
    /// before it is trusted more than one that stands still.
    static let proof = (seconds: 5.0, pace: 1.3)

    // MARK: Meeting the first one's place

    enum Step: Equatable {
        case takeOver
        /// The first one plays up to this one's picture in so many seconds.
        case wait(Double)
        case jump(to: Double)
        case giveUp
    }

    static let mostJumps = 4

    /// How the second picture comes to the place of the first one.
    /// - Parameter isMoving: the first one plays; it stands still when paused
    ///   or out of data.
    func meet(at here: Double, isMoving: Bool, speed: Double) -> Step {
        let distance = position - here
        if isMoving {
            // A quarter of a second seen twice goes unnoticed, one left out doesn't.
            if distance <= 0.06, distance >= -0.25 { return .takeOver }
            if distance > 0, distance <= 20 { return .wait(distance / max(0.1, speed)) }
        } else if abs(distance) <= 0.5 {
            return .takeOver
        }
        guard jumps < Self.mostJumps else { return purpose == .rescue ? .takeOver : .giveUp }
        // A jump takes a moment, each time a little more is allowed for it.
        return .jump(to: isMoving ? here + Double(1 << jumps) * max(1, speed) : here)
    }

    func jump(to target: Double) {
        jumps += 1
        position = target
        hasPicture = false
        transport?.seek(to: target)
    }
}
