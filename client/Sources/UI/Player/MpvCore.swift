import Foundation
import Synchronization

// The libmpv playback core: value/track types, the `mpv_node` reader, the
// drain-queue owner (`MpvCore`) and its main-actor event sink. The view that
// renders the frames lives in MetalVideoView.swift.

enum MpvValue: Sendable {
    /// `demuxer-cache-state`'s seekable ranges (a live stream's rewind window).
    case ranges([PlaybackRange])
    case double(Double)
    case flag(Int32)
    case int64(Int64)
    case string(String)

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var doubleValue: Double? {
        if case .double(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .flag(let value) = self { return value != 0 }
        return nil
    }

    var int64Value: Int64? {
        if case .int64(let value) = self { return value }
        return nil
    }
}

/// Why a file ended (mpv_event_end_file.reason). Drives failover vs. next-episode.
enum MpvEndFileReason: Int32, Sendable {
    case eof = 0
    case stop = 2
    case quit = 3
    case error = 4
    case redirect = 5
    case other = -1
}

/// One entry of mpv's `track-list`.
struct MpvTrack: Identifiable, Sendable, Hashable {
    let id: Int64
    let type: String // "audio" | "sub" | "video"
    let title: String?
    let lang: String?
    let codec: String?
    var isDefault = false
    var isSelected = false
    var isCommentary = false
    var isAudioDescription = false
    var channels: Int64? = nil
    /// The shape the file gives its picture, known before the first frame.
    var displaySize: CGSize? = nil

    /// Identifies "the same track" across mirrors and reloads, where native
    /// IDs change: language, title, codec, channel count and role.
    var preferenceKey: String {
        let fields = [LanguageMatcher.code(lang) ?? lang ?? "", title?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "",
                      codec ?? "", channels.map(String.init) ?? "", isAudioDescription ? "description" : isCommentary ? "commentary" : "main"]
        return (try? String(data: JSONEncoder().encode(fields), encoding: .utf8)) ?? ""
    }

    var label: String {
        var parts: [String] = []
        if let title, !title.isEmpty { parts.append(title) }
        if let lang, !lang.isEmpty { parts.append(lang) }
        if let codec, !codec.isEmpty { parts.append(codec) }
        if let channels { parts.append("\(channels) channels") }
        if isCommentary, !(title?.localizedCaseInsensitiveContains("commentary") ?? false) { parts.append("Commentary") }
        if isAudioDescription { parts.append("Audio description") }
        if isDefault { parts.append("Default") }
        let joined = parts.joined(separator: " · ")
        return joined.isEmpty ? "Track \(id)" : joined
    }
}

/// One entry of mpv's `chapter-list`.
struct MpvChapter: Sendable, Hashable {
    let index: Int
    let title: String?
    /// Start, seconds.
    let time: Double
}

/// Recursive `mpv_node` reader: converts mpv's tagged C tree
/// into plain Swift values so `track-list` and other NODE properties are
/// observable without a third-party binding.
enum MpvNodeReader {
    enum NodeValue: Sendable {
        case string(String)
        case flag(Bool)
        case int(Int64)
        case double(Double)
        case array([NodeValue])
        case map([String: NodeValue])
    }

    /// Nesting deeper than any property this app reads; a malformed or
    /// hostile node tree cannot exhaust the stack.
    static let maximumDepth = 16

    static func read(_ node: mpv_node, depth: Int = 0) -> NodeValue? {
        guard depth < maximumDepth else { return nil }
        switch node.format {
        case MPV_FORMAT_STRING:
            guard let raw = node.u.string else { return nil }
            return .string(String(cString: raw))
        case MPV_FORMAT_FLAG:
            return .flag(node.u.flag != 0)
        case MPV_FORMAT_INT64:
            return .int(node.u.int64)
        case MPV_FORMAT_DOUBLE:
            return .double(node.u.double_)
        case MPV_FORMAT_NODE_ARRAY:
            guard let list = node.u.list,
                  let values = list.pointee.values else { return .array([]) }
            let count = max(0, Int(list.pointee.num))
            let items = (0..<count).compactMap { index in
                read(values[index], depth: depth + 1)
            }
            return .array(items)
        case MPV_FORMAT_NODE_MAP:
            guard let list = node.u.list,
                  let keys = list.pointee.keys,
                  let values = list.pointee.values else { return .map([:]) }
            var map: [String: NodeValue] = [:]
            let count = max(0, Int(list.pointee.num))
            for index in 0..<count {
                guard let keyPtr = keys[index] else { continue }
                let key = String(cString: keyPtr)
                if let value = read(values[index], depth: depth + 1) {
                    map[key] = value
                }
            }
            return .map(map)
        default:
            return nil
        }
    }

    /// Builds `MpvChapter`s from the `chapter-list` node tree.
    static func chapters(from node: mpv_node) -> [MpvChapter] {
        chapters(from: read(node))
    }

    static func chapters(from value: NodeValue?) -> [MpvChapter] {
        guard case .array(let entries) = value ?? .array([]) else { return [] }
        return entries.enumerated().compactMap { index, entry in
            guard case .map(let map) = entry else { return nil }
            let time: Double
            switch map["time"] {
            case .double(let value): time = value
            case .int(let value): time = Double(value)
            default: return nil
            }
            var title: String?
            if case .string(let value) = map["title"], !value.isEmpty { title = value }
            return MpvChapter(index: index, title: title, time: time)
        }
    }

    /// What a `demuxer-cache-state` node says, in file time.
    struct CacheState {
        /// `seekable-ranges`. They end at a keyframe, so on a file with ten
        /// seconds between two they stand still that long.
        var ranges: [PlaybackRange] = []
        /// `cache-end`: the newest data, which moves with each packet.
        var end: Double?
    }

    static func cacheState(from node: mpv_node) -> CacheState {
        guard case .map(let state) = read(node) else { return CacheState() }
        func number(_ value: NodeValue?) -> Double? {
            switch value {
            case .double(let number): return number
            case .int(let number): return Double(number)
            default: return nil
            }
        }
        var entries: [NodeValue] = []
        if case .array(let found) = state["seekable-ranges"] { entries = found }
        return CacheState(ranges: entries.compactMap { entry in
            guard case .map(let range) = entry, let start = number(range["start"]), let end = number(range["end"]) else { return nil }
            return PlaybackRange(start: start, end: end)
        }, end: number(state["cache-end"]))
    }

    /// Builds `MpvTrack`s from the `track-list` node tree.
    static func tracks(from node: mpv_node) -> [MpvTrack] {
        guard case .array(let entries) = read(node) ?? .array([]) else { return [] }
        return entries.compactMap { entry in
            guard case .map(let map) = entry else { return nil }
            guard case .int(let id) = map["id"] else { return nil }
            guard case .string(let type) = map["type"] else { return nil }

            func string(_ key: String) -> String? {
                if case .string(let value) = map[key] {
                    return value.isEmpty ? nil : value
                }
                return nil
            }
            func flag(_ key: String) -> Bool {
                if case .flag(true) = map[key] { return true }
                return false
            }
            return MpvTrack(
                id: id,
                type: type,
                title: string("title"),
                lang: string("lang"),
                codec: string("codec"),
                isDefault: flag("default"),
                isSelected: flag("selected"),
                isCommentary: string("title")?.lowercased().contains("commentary") == true || flag("commentary"),
                isAudioDescription: flag("visual-impaired"),
                channels: { if case .int(let count) = map["demux-channel-count"] { return count }; return nil }(),
                displaySize: displaySize(map),
            )
        }
    }

    /// Width and height with the pixel shape and rotation applied, as mpv shows them.
    static func displaySize(_ track: [String: NodeValue]) -> CGSize? {
        guard case .int(let width) = track["demux-w"], case .int(let height) = track["demux-h"], width > 0, height > 0 else { return nil }
        var size = CGSize(width: CGFloat(width), height: CGFloat(height))
        if case .double(let pixelShape) = track["demux-par"], pixelShape.isFinite, pixelShape > 0 { size.width *= pixelShape }
        if case .int(let degrees) = track["demux-rotation"], degrees % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
        return size
    }
}

/// C-callback-safe bundle of everything the mpv threads touch: the raw handle,
/// a private drain queue, and main-actor-bound handlers.
/// `@unchecked Sendable`: all mutable state is confined to `queue`.
final class MpvCore: @unchecked Sendable {
    let handle: OpaquePointer
    let queue: DispatchQueue
    let sink: MpvEventSink
    private var isStopped = false

    /// Drain-side 4 Hz gate for time-pos forwarding; owned by MpvCore so the
    /// gate resets with each MetalVideoView/engine generation.
    private var lastForwardedDrainTimePos: Double = -1

    /// Playlist entry of the file currently loading/playing. END_FILE events
    /// for any other entry (a replaced mirror) are stale and dropped.
    private var currentEntryId: Int64 = 0

    /// The load whose events are being drained (see `enqueueLoad`).
    private var loadGeneration: UInt64 = 0
    /// A load was submitted and its START_FILE has not arrived: everything
    /// before it still describes the outgoing file.
    private var awaitingStartFile = false
    private var lastForwardedRangesAt: ContinuousClock.Instant?
    /// The newest cache state, told once half a second has passed since the last
    /// ones: a buffer that is full, or a host that stopped, changes no more.
    private var heldCacheState: MpvNodeReader.CacheState?
    /// The last HTTP error status ffmpeg logged for the current file, for
    /// `player.mirror_failed` (OBS-01).
    private var lastHTTPStatus: Int?
    /// What mpv and FFmpeg complained about since the current file began.
    private let said = Mutex(PlayerComplaints())
    var complaints: String? { said.withLock { $0.summary } }

    init(handle: OpaquePointer, queue: DispatchQueue, sink: MpvEventSink) {
        self.handle = handle
        self.queue = queue
        self.sink = sink
    }

    /// Must be called on `queue`.
    func stop() {
        isStopped = true
        let sink = sink
        sink.invalidate()
        DispatchQueue.main.async {
            MainActor.assumeIsolated { sink.clear() }
        }
    }

    /// Submits a load so that no event of the file it replaces can reach the
    /// model as if it were the new file's (a late error advancing a second
    /// mirror, a late restart ending the new load's spinner).
    ///
    /// The fence moves on the caller's thread at once. On the drain queue the
    /// outgoing file's queued events are flushed under its own generation
    /// (which the main actor now drops), the load is submitted, and everything
    /// up to its START_FILE is discarded. Never blocks the caller.
    func enqueueLoad(_ operation: @escaping @Sendable (OpaquePointer) -> Void) {
        let generation = sink.beginLoad()
        queue.async { [self] in
            guard !isStopped else { return }
            drainEvents()
            // A newer load (or a suspension for one) took the fence meanwhile.
            guard !isStopped, sink.isCurrentLoad(generation) else { return }
            loadGeneration = generation
            awaitingStartFile = true
            heldCacheState = nil
            operation(handle)
        }
    }

    /// Delivers on the main queue, FIFO — unlike one `Task { @MainActor }`
    /// per event, which has no ordering guarantee.
    /// Internal for deterministic lifetime tests; callers still enqueue from
    /// the core's serial drain queue, exactly like native events.
    /// - Parameter scopedToLoad: dropped when another load began since it was
    ///   queued. False only for outcomes that outlive a file (a screenshot).
    func deliver(scopedToLoad: Bool = true, _ body: @escaping @MainActor @Sendable (MpvEventSink) -> Void) {
        let sink = sink
        let generation = loadGeneration
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard sink.acceptsEvents, !scopedToLoad || sink.isCurrentLoad(generation) else { return }
                body(sink)
            }
        }
    }

    /// An mpv message as it goes to the system log. mpv and ffmpeg quote
    /// whole addresses: the website and the query (signed links carry their
    /// tokens there) are left out.
    static func logLine(level: String, prefix: String, text: String) -> String {
        // Without its own scheme, each address inside an edl:// list counts as one.
        let plain = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "edl://", with: "edl:")
        // A playlist handed over as an address: every address in it is encoded there.
        let message = LogRedactor.redact(plain.replacingOccurrences(of: #"(data:[a-z./-]*;base64),[A-Za-z0-9+/=]*"#, with: "$1", options: .regularExpression))
            .replacingOccurrences(of: #"(://[^\s?"']*)\?[^\s"']+"#, with: "$1", options: .regularExpression)
        return "[mpv:\(level)] [\(prefix)] \(message)"
    }

    /// The status in ffmpeg's "HTTP error 403 Forbidden" log line, if the
    /// line is one.
    static func httpStatus(inLog text: String) -> Int? {
        guard let range = text.range(of: "HTTP error ") else { return nil }
        guard let status = Int(text[range.upperBound...].prefix(3)), (400...599).contains(status) else { return nil }
        return status
    }

    /// Why a file failed, for the log: mpv's error name (`loading_failed`),
    /// with the HTTP status ffmpeg reported for the file, if any
    /// (`loading_failed/http_403`). Never a URL.
    static func failureReason(mpvError: String?, httpStatus: Int?) -> String {
        var reason = (mpvError ?? "").lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
        if reason.isEmpty { reason = "unknown" }
        return httpStatus.map { "\(reason)/http_\($0)" } ?? reason
    }

    private func forward(_ state: MpvNodeReader.CacheState) {
        let now = ContinuousClock.now, pause = Duration.milliseconds(500)
        if let last = lastForwardedRangesAt, now - last < pause {
            if heldCacheState == nil {
                queue.asyncAfter(deadline: .now() + (pause - (now - last)) / .seconds(1)) { [weak self] in
                    guard let self, !isStopped, let held = heldCacheState else { return }
                    heldCacheState = nil
                    forward(held)
                }
            }
            heldCacheState = state
            return
        }
        lastForwardedRangesAt = now
        let (ranges, end) = (state.ranges, state.end)
        deliver { sink in
            if let end { sink.onProperty?("demuxer-cache-end", .double(end)) }
            sink.onProperty?("demuxer-cache-state", .ranges(ranges))
        }
    }

    func drainEvents() {
        while !isStopped {
            guard let event = mpv_wait_event(handle, 0) else { return }
            if awaitingStartFile {
                switch event.pointee.event_id {
                case MPV_EVENT_NONE, MPV_EVENT_SHUTDOWN, MPV_EVENT_LOG_MESSAGE, MPV_EVENT_START_FILE,
                     MPV_EVENT_COMMAND_REPLY, MPV_EVENT_SET_PROPERTY_REPLY:
                    break
                default:
                    continue // the outgoing file's
                }
            }
            switch event.pointee.event_id {
            case MPV_EVENT_NONE:
                return
            case MPV_EVENT_SHUTDOWN:
                isStopped = true
                return
            case MPV_EVENT_LOG_MESSAGE:
                if let data = event.pointee.data {
                    let msg = data.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                    let prefix = msg.prefix.map { String(cString: $0) } ?? "mpv"
                    let text = msg.text.map { String(cString: $0) } ?? ""
                    let level = msg.level.map { String(cString: $0) } ?? ""
                    NSLog("%@", Self.logLine(level: level, prefix: prefix, text: text))
                    if let status = Self.httpStatus(inLog: text) { lastHTTPStatus = status }
                    said.withLock { $0.add(text) }
                }
            case MPV_EVENT_START_FILE:
                awaitingStartFile = false
                lastHTTPStatus = nil
                said.withLock { $0 = PlayerComplaints() }
                lastForwardedRangesAt = nil
                heldCacheState = nil
                if let data = event.pointee.data {
                    currentEntryId = data.assumingMemoryBound(to: mpv_event_start_file.self).pointee.playlist_entry_id
                }
                lastForwardedDrainTimePos = -1
                deliver { $0.onStartFile?() }
            case MPV_EVENT_END_FILE:
                // Read the reason before hopping to the main actor (plain values only).
                let reason: MpvEndFileReason
                var failure: String?
                if let data = event.pointee.data {
                    let endFile = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                    if currentEntryId != 0, endFile.playlist_entry_id != currentEntryId {
                        continue // a replaced file's late END_FILE
                    }
                    reason = MpvEndFileReason(rawValue: Int32(endFile.reason.rawValue)) ?? .other
                    if reason == .error {
                        failure = Self.failureReason(mpvError: mpv_error_string(endFile.error).map { String(cString: $0) },
                                                     httpStatus: lastHTTPStatus)
                    }
                } else {
                    reason = .other
                }
                let detail = failure
                deliver { sink in
                    if let detail { sink.onEndFileFailure?(detail) }
                    sink.onEndFile?(reason)
                }
            case MPV_EVENT_FILE_LOADED:
                // Not "ready": PLAYBACK_RESTART follows once decoders and
                // audio output are actually running. Treating FILE_LOADED as
                // ready hid the spinner over a frozen first frame.
                deliver { $0.onFileLoaded?() }
            case MPV_EVENT_SET_PROPERTY_REPLY, MPV_EVENT_COMMAND_REPLY:
                // Async writes report failures here — never let them vanish.
                var failure: String?
                if event.pointee.error < 0 {
                    let reason = mpv_error_string(event.pointee.error).map { String(cString: $0) } ?? "\(event.pointee.error)"
                    let kind = event.pointee.event_id == MPV_EVENT_COMMAND_REPLY ? "command" : "property write"
                    NSLog("%@", "[mpv:error] async \(kind) failed: \(reason)")
                    failure = reason
                }
                // Plain values only cross to the main queue, in FIFO order.
                let userdata = event.pointee.reply_userdata
                if event.pointee.event_id == MPV_EVENT_COMMAND_REPLY, userdata != 0 || failure != nil {
                    // A screenshot or still was asked for by the user, not by a file.
                    let kind = userdata & 0xff
                    let outlivesLoad = kind == MpvCommandReply.Kind.screenshot.rawValue
                        || kind == MpvCommandReply.Kind.still.rawValue
                    deliver(scopedToLoad: !outlivesLoad) { $0.onCommandReply?(userdata, failure) }
                }
            case MPV_EVENT_PLAYBACK_RESTART:
                deliver { $0.onPlaybackRestart?() }
            case MPV_EVENT_PROPERTY_CHANGE:
                guard let data = event.pointee.data else { continue } // keep draining
                let property = data.assumingMemoryBound(to: mpv_event_property.self)
                let name = property.pointee.name.map { String(cString: $0) } ?? ""

                if name == "demuxer-cache-state" {
                    // Changes with every packet read; the timeline needs it a few times a second.
                    let state: MpvNodeReader.CacheState
                    if property.pointee.format == MPV_FORMAT_NODE, let propData = property.pointee.data {
                        state = MpvNodeReader.cacheState(from: propData.assumingMemoryBound(to: mpv_node.self).pointee)
                    } else {
                        state = .init()
                    }
                    forward(state)
                    continue
                }

                // Plain-value hops only: read C memory on this thread.
                if name == "track-list" {
                    let tracks: [MpvTrack]
                    if property.pointee.format == MPV_FORMAT_NODE, let propData = property.pointee.data {
                        // The NODE tree is owned by mpv_event and released on
                        // the next mpv_wait_event — never free it here.
                        let node = propData.assumingMemoryBound(to: mpv_node.self).pointee
                        tracks = MpvNodeReader.tracks(from: node)
                    } else {
                        tracks = []
                    }
                    deliver { $0.onTracks?(tracks) }
                    continue
                }
                if name == "chapter-list" {
                    let chapters: [MpvChapter]
                    if property.pointee.format == MPV_FORMAT_NODE, let propData = property.pointee.data {
                        chapters = MpvNodeReader.chapters(from: propData.assumingMemoryBound(to: mpv_node.self).pointee)
                    } else {
                        chapters = []
                    }
                    deliver { $0.onChapters?(chapters) }
                    continue
                }

                let value: MpvValue?
                switch property.pointee.format {
                case MPV_FORMAT_DOUBLE:
                    value = property.pointee.data.map { .double($0.assumingMemoryBound(to: Double.self).pointee) }
                case MPV_FORMAT_FLAG:
                    value = property.pointee.data.map { .flag($0.assumingMemoryBound(to: Int32.self).pointee) }
                case MPV_FORMAT_INT64:
                    value = property.pointee.data.map { .int64($0.assumingMemoryBound(to: Int64.self).pointee) }
                case MPV_FORMAT_STRING:
                    value = property.pointee.data
                        .flatMap { $0.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee }
                        .map { .string(String(cString: $0)) }
                case MPV_FORMAT_NONE where StreamInfo.observedStringProperties.contains(name):
                    // Unavailable (for example no video yet): clear the value.
                    value = .string("")
                case MPV_FORMAT_NONE where StreamInfo.observedIntegerProperties.contains(name):
                    value = .int64(0)
                case MPV_FORMAT_NONE where name == "aid" || name == "sid":
                    // "no" track selected: surface as 0 so the UI's "Off" is accurate.
                    value = .int64(0)
                default:
                    value = nil
                }
                guard let value else { continue }

                // Gate the high-frequency clock property at the drain queue:
                // monotonic-forward ≥ interval, or any discontinuity.
                if name == "time-pos", case .double(let now) = value {
                    let last = lastForwardedDrainTimePos
                    guard last < 0 || now < last || now - last >= MetalVideoView.timePosForwardInterval else { continue }
                    lastForwardedDrainTimePos = now
                }

                deliver { $0.onProperty?(name, value) }
            default:
                continue
            }
        }
    }
}

/// What mpv and FFmpeg said was wrong with the loading file, for the app's own
/// log. It used to go to macOS's log only, so an exported log said "silent
/// source" where FFmpeg had said "HTTP error 403". No address stays in it.
struct PlayerComplaints: Equatable, Sendable {
    private struct Line: Equatable { let text: String; var count: Int }
    private var lines: [Line] = []
    private static let most = 5, length = 90

    mutating func add(_ message: String) {
        let text = String(LogRedactor.redact(message)
            // A file on this Mac, spaces included: the account and the title.
            .replacingOccurrences(of: #"(?<![:/\w])(/[^/'"\n:]+){2,}"#, with: "…", options: .regularExpression)
            .replacingOccurrences(of: #"[A-Za-z][A-Za-z0-9+.-]*:(//|base64,|[a-z]+/)[^\s'"]*"#, with: "…", options: .regularExpression)
            // A name or number that stands alone, as in "Failed to resolve hostname …".
            .replacingOccurrences(of: #"\b(([\w-]+\.)+[a-zA-Z][\w-]+|([0-9]{1,3}\.){3}[0-9]{1,3}|([0-9a-fA-F]{1,4}:){2,}[0-9a-fA-F:]*)(:[0-9]+)?\b"#, with: "…", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.length))
        guard !text.isEmpty else { return }
        if let index = lines.firstIndex(where: { $0.text == text }) { lines[index].count += 1; return }
        // The first ones tell the cause.
        guard lines.count < Self.most else { return }
        lines.append(Line(text: text, count: 1))
    }

    /// nil when nothing was wrong.
    var summary: String? {
        lines.isEmpty ? nil : lines.map { $0.count > 1 ? "\($0.text) ×\($0.count)" : $0.text }.joined(separator: "; ")
    }
}

/// Handler storage is exclusively main-actor owned. Only the small locked
/// lifetime fence is reachable from the drain/teardown queues.
@MainActor
final class MpvEventSink {
    nonisolated private let active = Mutex(true)
    /// The load the model is waiting for; events queued for an earlier one are dropped.
    nonisolated private let load = Mutex<UInt64>(0)

    nonisolated var acceptsEvents: Bool { active.withLock { $0 } }
    nonisolated func invalidate() { active.withLock { $0 = false } }
    /// Moves the fence: from now on only the next load's events are delivered.
    @discardableResult
    nonisolated func beginLoad() -> UInt64 { load.withLock { $0 &+= 1; return $0 } }
    nonisolated func isCurrentLoad(_ generation: UInt64) -> Bool { load.withLock { $0 == generation } }

    var onProperty: (@MainActor (String, MpvValue) -> Void)?
    var onEndFile: (@MainActor (MpvEndFileReason) -> Void)?
    var onTracks: (@MainActor ([MpvTrack]) -> Void)?
    var onFileLoaded: (@MainActor () -> Void)?
    var onStartFile: (@MainActor () -> Void)?
    var onPlaybackRestart: (@MainActor () -> Void)?
    var onChapters: (@MainActor ([MpvChapter]) -> Void)?
    var onCommandReply: (@MainActor (UInt64, String?) -> Void)?
    /// Delivered just before `onEndFile(.error)`: `MpvCore.failureReason`.
    var onEndFileFailure: (@MainActor (String) -> Void)?

    init(
        onProperty: @escaping @MainActor (String, MpvValue) -> Void,
        onEndFile: @escaping @MainActor (MpvEndFileReason) -> Void,
        onTracks: @escaping @MainActor ([MpvTrack]) -> Void,
        onFileLoaded: (@MainActor () -> Void)? = nil,
        onStartFile: (@MainActor () -> Void)? = nil,
        onPlaybackRestart: (@MainActor () -> Void)? = nil,
        onChapters: (@MainActor ([MpvChapter]) -> Void)? = nil,
        onCommandReply: (@MainActor (UInt64, String?) -> Void)? = nil,
        onEndFileFailure: (@MainActor (String) -> Void)? = nil,
    ) {
        self.onProperty = onProperty
        self.onEndFile = onEndFile
        self.onTracks = onTracks
        self.onFileLoaded = onFileLoaded
        self.onStartFile = onStartFile
        self.onPlaybackRestart = onPlaybackRestart
        self.onChapters = onChapters
        self.onCommandReply = onCommandReply
        self.onEndFileFailure = onEndFileFailure
    }

    func clear() {
        invalidate()
        onProperty = nil
        onEndFile = nil
        onTracks = nil
        onFileLoaded = nil
        onStartFile = nil
        onPlaybackRestart = nil
        onChapters = nil
        onCommandReply = nil
        onEndFileFailure = nil
    }
}

/// The outcome of one asynchronous player command.
struct MpvCommandReply: Equatable, Sendable {
    /// `still`: a clean frame for the gallery (ADR-0024).
    enum Kind: UInt64, Sendable { case other = 0, seek = 1, screenshot = 2, load = 3, still = 4 }
    let kind: Kind
    /// nil on success.
    let error: String?
    /// The file a screenshot or still command was asked to write.
    var url: URL? = nil

    /// Reply tag: the kind in the low byte, a sequence above it.
    static func tag(_ kind: Kind, sequence: UInt64) -> UInt64 { (sequence << 8) | kind.rawValue }
}
