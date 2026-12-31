import AppKit
import XCTest
@testable import CloudStream

/// The player test set: every clip of scripts/player-set/clips.json, eight bad
/// connections, the first seconds of a video and three kinds of encryption,
/// through the app's own player view. The tests measure and print one JSON
/// line for each; scripts/player-set/report.py says what was wrong and what
/// changed. Gated: scripts/run_player_set.sh starts the servers and sets the
/// environment (docs/Maintenance.md, "Player test set").
@MainActor
final class PlayerSetTests: XCTestCase {
    private struct Plan: Decodable {
        struct Clip: Decodable {
            let file: String
            var sound: String?
            var kid: String?
            var key: String?
            /// Played from a file on this Mac, as a download is.
            var saved: Bool?
        }

        struct Connection: Decodable {
            let name: String
            let path: String
            var from: Double?
            var headers: [String: String]?
        }

        struct Change: Decodable {
            let name: String
            let links: [String]
            var headers: [String: String]?
        }

        struct Encryption: Decodable {
            let name: String
            let server: String
        }

        let clips: [Clip]
        let connections: [Connection]
        let changes: [Change]
        let starts: [Connection]
        let encryption: [Encryption]
    }

    /// One printed line. Fields a kind doesn't measure stay out of it.
    private struct Line: Encodable {
        let kind: String
        let name: String
        var played: Bool?
        var reason: String?
        var firstMs: Int?
        var fps: Double?
        var speed: Double?
        var cpu: Int?
        var memoryMB: Int?
        var seekMs: Int?
        var decoder: String?
        var height: Int?
        var channels: Int?
        var sounds: Int?
        var subtitles: Int?
        var dropped: Int?
        var playedSeconds: Double?
        var waitedSeconds: Double?
        var waits: Int?
        var heldSeconds: Double?
        var gapMs: Int?
        var source: Int?
        var startedAtNs: UInt64?
        var frames: [[UInt64]]?
        var keptMB: Double?
        var alive: Int?
        var engine: String?
        var ffmpeg: String?
        var files: Int?
        var pictures: Int?
        var requests: Int?
        var connections: Int?
        /// What the server sent while it had something to send.
        var sentMbps: Double?
    }

    private struct Setup {
        let plan: Plan
        let ports: [String: Int]

        func url(_ path: String, server: String = "http", host: String = "127.0.0.1") throws -> String {
            let port = try XCTUnwrap(ports[server], "no server for \(server)")
            return "\(server == "http" ? "http" : "https")://\(host):\(port)/\(path)"
        }
    }

    /// A player in a window of its own, closed by `close`.
    private struct Stage {
        let view: MetalVideoView
        let window: NSWindow

        @MainActor func close() async throws {
            view.shutdown()
            window.close()
            // AppKit keeps this window for a while, and with it the view's pictures.
            window.contentView = nil
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    /// What the player reported since `setup`.
    @MainActor private final class Events {
        var restarts = 0
        var failed = false

        init(_ view: MetalVideoView) {
            view.onPlaybackRestart = { [weak self] in self?.restarts += 1 }
            view.onPlaybackFailed = { [weak self] in self?.failed = true }
        }
    }

    /// Reads the frame number out of each drawn picture (make_clips.sh, "The start").
    private final class FrameLog: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [[UInt64]] = []

        func add(_ buffer: CVPixelBuffer) {
            let now = mach_absolute_time()
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
            let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
            let line = height / 20 * CVPixelBufferGetBytesPerRow(buffer)
            var number: UInt64 = 0
            for cell in 0..<16 where base.load(fromByteOffset: line + (width * (2 * cell + 1) / 32) * 4 + 1, as: UInt8.self) > 128 {
                number |= 1 << UInt64(cell)
            }
            // Black, before the first picture, has no last cell.
            guard number & 0x8000 != 0 else { return }
            lock.withLock {
                if frames.last?[1] != number & 0x7fff { frames.append([Self.nanoseconds(now), number & 0x7fff]) }
            }
        }

        var all: [[UInt64]] { lock.withLock { frames } }

        static func nanoseconds(_ ticks: UInt64) -> UInt64 {
            var base = mach_timebase_info_data_t()
            mach_timebase_info(&base)
            return ticks * UInt64(base.numer) / UInt64(base.denom)
        }
    }

    // MARK: - The set

    func testClips() async throws {
        let setup = try requireSet()
        for clip in setup.plan.clips {
            var line = try await play(clip, of: setup)
            // A 4K clip is drawn by the processor on GitHub's Macs, and what
            // else a Mac does then took up to 40 % of its pictures. That only
            // ever slows a clip, so a slow one plays again and the better
            // numbers count. A slower player is slow both times.
            if line.played == true, let fps = line.fps, fps < 22 {
                line = Self.better(line, try await play(clip, of: setup))
            }
            Self.write(line)
        }
    }

    private static func better(_ one: Line, _ other: Line) -> Line {
        guard other.played == true else { return other }
        var line = (one.fps ?? 0) >= (other.fps ?? 0) ? one : other
        line.firstMs = [one.firstMs, other.firstMs].compactMap { $0 }.min()
        line.seekMs = [one.seekMs, other.seekMs].compactMap { $0 }.min()
        // A second play fills pools that are still there. The first is what a
        // player that was quick enough is measured by too.
        line.memoryMB = one.memoryMB
        return line
    }

    private func play(_ clip: Plan.Clip, of setup: Setup) async throws -> Line {
        let stage = makeStage(width: 1728, height: 972), view = stage.view
        let events = Events(view)
        let start = Date()
        let address = try setup.url("plain/" + clip.file)
        var file: URL?
        if clip.saved == true {
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(clip.file)
            try await URLSession.shared.data(from: try XCTUnwrap(URL(string: address))).0.write(to: copy)
            file = copy
        }
        defer { file.map { try? FileManager.default.removeItem(at: $0) } }
        view.setup(
            resource: try file.map(PlaybackResource.authorizedLocal) ?? .remote(address), headers: [:], subtitles: [],
            audioTracks: try clip.sound.map { [try .remote(AudioTrackDto(url: try setup.url("plain/" + $0), label: "Sound", language: "en"))] } ?? [],
            startAt: nil, decryption: clip.key.map { ClearKeyDto(kid: clip.kid, key: $0) },
        )
        _ = try await wait(20) { events.restarts > 0 || events.failed }
        var line = Line(kind: "clip", name: clip.file)
        line.firstMs = Self.milliseconds(since: start)
        line.played = events.restarts > 0 && !events.failed
        guard line.played == true else {
            line.reason = events.failed ? view.lastFailureReason : "no picture in 20 s"
            try await stage.close()
            return line
        }
        try await Task.sleep(for: .milliseconds(700))
        let from = (cpu: Self.processorSeconds, frames: view.presentedFrameCount, at: Date(), position: number(view, "time-pos") ?? 0)
        try await Task.sleep(for: .seconds(2.5))
        let span = Date().timeIntervalSince(from.at)
        line.cpu = Int((Self.processorSeconds - from.cpu) / span * 100)
        line.fps = Self.rounded(Double(view.presentedFrameCount - from.frames) / span)
        line.speed = Self.rounded(((number(view, "time-pos") ?? 0) - from.position) / span)
        line.memoryMB = Self.memoryMB
        line.decoder = view.diagnosticProperty("hwdec-current")
        line.height = number(view, "video-params/h").map { Int($0) }
        line.channels = number(view, "audio-params/channel-count").map { Int($0) }
        line.dropped = number(view, "frame-drop-count").map { Int($0) }
        let kinds = (0..<Int(number(view, "track-list/count") ?? 0)).map { view.diagnosticProperty("track-list/\($0)/type") }
        line.sounds = kinds.count { $0 == "audio" }
        line.subtitles = kinds.count { $0 == "sub" }
        let before = events.restarts, asked = Date()
        view.seek(to: 1)
        if try await wait(6, { events.restarts > before }) { line.seekMs = Self.milliseconds(since: asked) }
        try await stage.close()
        return line
    }

    func testBadConnections() async throws {
        let setup = try requireSet()
        for connection in setup.plan.connections {
            let stage = makeStage(width: 1280, height: 720), view = stage.view
            let events = Events(view)
            let asked = try await serverStats(setup, connection.path)
            let start = Date()
            view.setup(resource: try .remote(try setup.url(connection.path)), headers: connection.headers ?? [:], subtitles: [], startAt: connection.from)
            var line = Line(kind: "connection", name: connection.name)
            var waited = 0.0, waits = 0, waiting = false, last = Date(), trace: [String] = []
            while Date().timeIntervalSince(start) < 45, !events.failed {
                try await Task.sleep(for: .milliseconds(100))
                let now = Date()
                if now.timeIntervalSince(last) > 0.3 { trace.append(String(format: "late %.2f", now.timeIntervalSince(last))) }
                if line.firstMs == nil, events.restarts > 0 { line.firstMs = Self.milliseconds(since: start) }
                let stopped = events.restarts > 0 && view.diagnosticProperty("paused-for-cache") == "yes"
                if stopped { waited += now.timeIntervalSince(last) }
                if stopped, !waiting { waits += 1 }
                if stopped != waiting {
                    trace.append(String(format: "%@ %.2f at %.2f held %.2f", stopped ? "stop" : "go", now.timeIntervalSince(start),
                                        number(view, "time-pos") ?? -1, number(view, "demuxer-cache-duration") ?? -1))
                }
                (waiting, last) = (stopped, now)
            }
            print("error: trace \(connection.name): ended \(Date().timeIntervalSince(start)); " + trace.joined(separator: "; "))
            line.played = events.restarts > 0 && !events.failed
            line.reason = events.failed ? view.lastFailureReason : nil
            line.playedSeconds = Self.rounded((number(view, "time-pos") ?? 0) - (connection.from ?? 0))
            line.waitedSeconds = Self.rounded(waited)
            line.waits = waits
            line.heldSeconds = number(view, "demuxer-cache-duration").map(Self.rounded)
            line.height = number(view, "video-params/h").map { Int($0) }
            line.memoryMB = Self.memoryMB
            let answered = try await serverStats(setup, connection.path)
            func more(_ name: String) -> Int { answered[name, default: 0] - asked[name, default: 0] }
            line.requests = more("requests")
            line.connections = more("connections")
            line.sentMbps = more("sending_ms") > 0 ? Self.rounded(Double(more("bytes")) * 8 / 1000 / Double(more("sending_ms"))) : nil
            Self.write(line)
            try await stage.close()
        }
    }

    /// What the server behind a path was asked for so far.
    private func serverStats(_ setup: Setup, _ path: String) async throws -> [String: Int] {
        let host = path.prefix { $0 != "/" }
        let url = try XCTUnwrap(URL(string: try setup.url("stats/\(host)")))
        return try JSONDecoder().decode([String: Int].self, from: try await URLSession.shared.data(from: url).0)
    }

    /// Sources and qualities that change, in the app's own window: when the
    /// first picture comes, how long the picture stands still in all and at
    /// most at once, and which source and quality play at the end.
    func testChanges() async throws {
        let setup = try requireSet()
        let movie = DetailsDto(provider: "test", url: "player-set", name: "Player test set", type: "Movie")
        for change in setup.plan.changes {
            // Two names for this Mac: the player takes them for two hosts.
            let links = try change.links.enumerated().map { index, path in
                StreamLinkDto(url: try setup.url(path, host: index == 0 ? "127.0.0.1" : "localhost"), name: "Source \(index + 1)", source: "source-\(index + 1)",
                              quality: 1080, type: path.hasSuffix(".m3u8") ? "M3U8" : path.hasSuffix(".mpd") ? "DASH" : "VIDEO", headers: change.headers ?? [:])
            }
            let player = PlayerViewModel()
            player.connectionSpeed = ConnectionSpeed()
            let start = Date()
            player.playResolved(details: movie, episode: nil, links: links, persistsProgress: false)
            PlayerWindowController.shared.present(player: player)
            var line = Line(kind: "change", name: change.name)
            var last = -1.0, moved = Date(), still = 0.0, longest = 0.0
            while Date().timeIntervalSince(start) < 45 {
                try await Task.sleep(for: .milliseconds(25))
                guard let view = player.videoView as? MetalVideoView, player.phase == .ready else {
                    // A source that loads anew shows nothing.
                    continue
                }
                let position = number(view, "time-pos") ?? 0, now = Date()
                if line.firstMs == nil { (line.firstMs, last, moved) = (Self.milliseconds(since: start), position, now) }
                guard position != last else { continue }
                let gap = now.timeIntervalSince(moved)
                // Two pictures are 42 ms apart, and the clock looks every 25.
                if gap > 0.15 { still += gap }
                longest = max(longest, gap)
                (last, moved) = (position, now)
            }
            let gap = Date().timeIntervalSince(moved)
            if gap > 0.15 { still += gap }
            line.gapMs = Int(max(longest, gap) * 1000)
            line.played = line.firstMs != nil
            line.reason = player.errorDetail
            line.playedSeconds = Self.rounded(player.elapsed)
            line.waitedSeconds = Self.rounded(still)
            line.source = player.activeLink.flatMap { Int($0.source.suffix(1)) }
            line.height = (player.videoView as? MetalVideoView).flatMap { number($0, "video-params/h") }.map { Int($0) }
            Self.write(line)
            player.close()
            PlayerWindowController.shared.closeWindow()
            try await Task.sleep(for: .milliseconds(700))
        }
    }

    /// The first seconds. The sound is recorded outside this process, from a
    /// loopback device; report.py lays it beside the frames.
    func testStarts() async throws {
        let setup = try requireSet()
        for start in setup.plan.starts {
            let stage = makeStage(width: 1280, height: 720), view = stage.view
            let log = FrameLog()
            view.renderedFrameObserverForTesting = { log.add($0) }
            let events = Events(view)
            var line = Line(kind: "start", name: start.name)
            line.startedAtNs = FrameLog.nanoseconds(mach_absolute_time())
            view.setup(resource: try .remote(try setup.url(start.path)), headers: [:], subtitles: [], startAt: start.from)
            _ = try await wait(20) { !log.all.isEmpty || events.failed }
            try await Task.sleep(for: .seconds(6))
            line.played = !log.all.isEmpty && !events.failed
            line.reason = events.failed ? view.lastFailureReason : nil
            line.dropped = number(view, "frame-drop-count").map { Int($0) }
            line.frames = log.all
            Self.write(line)
            try await stage.close()
        }
    }

    /// Minutes of 4K held ahead: how many, what that costs in memory, and
    /// whether the disk is as it was once the video closes.
    func testReadAhead() async throws {
        let setup = try requireSet()
        // Made by run_player_set.sh from the 4K clip; five minutes and more.
        let path = "long-4k.mkv"
        let stage = makeStage(width: 640, height: 360), view = stage.view
        let events = Events(view)
        let start = Date(), before = Self.memoryMB
        view.setup(resource: try .remote(try setup.url("plain/" + path)), headers: [:], subtitles: [], startAt: nil)
        _ = try await wait(20) { events.restarts > 0 || events.failed }
        var line = Line(kind: "ahead", name: "4K from a fast source")
        line.firstMs = Self.milliseconds(since: start)
        line.played = events.restarts > 0 && !events.failed
        let opened = Self.memoryMB
        _ = try await wait(40) { (self.number(view, "demuxer-cache-duration") ?? 0) >= 280 }
        line.heldSeconds = number(view, "demuxer-cache-duration").map(Self.rounded)
        line.memoryMB = Self.memoryMB - before
        line.keptMB = Double(Self.memoryMB - opened)
        // A jump inside what is held shows at once.
        let restarts = events.restarts, asked = Date()
        // Just after a keyframe, so any player decodes as little for it.
        view.seek(to: (((line.heldSeconds ?? 0) - 20) / 2).rounded(.down) * 2 + 0.1)
        if try await wait(6, { events.restarts > restarts }) { line.seekMs = Self.milliseconds(since: asked) }
        try await stage.close()
        try await Task.sleep(for: .seconds(1))
        line.files = Self.readAheadFiles
        Self.write(line)
    }

    /// Timeline previews while the video loads from a slow source.
    func testPreviews() async throws {
        let setup = try requireSet()
        for (name, path, length) in [("Fast source", "plain/minute.mkv", 60.0), ("6 Mbit/s for each connection", "per-connection/minute.mkv", 60.0)] {
            let stage = makeStage(width: 640, height: 360), view = stage.view
            let events = Events(view)
            let resource = try PlaybackResource.remote(try setup.url(path))
            view.setup(resource: resource, headers: [:], subtitles: [], startAt: nil)
            _ = try await wait(20) { events.restarts > 0 || events.failed }
            try await Task.sleep(for: .seconds(4))
            let frames = Frames()
            let decoder = ScrubPreviewDecoder { _, key, _ in frames.add(key) }
            decoder.setSource(ScrubPreviewSource(id: 1, resource: resource, headers: [:]))
            var line = Line(kind: "preview", name: name)
            let start = Date()
            for key in 0..<6 {
                decoder.request(key: key, seconds: length * (Double(key) + 0.5) / 6)
                _ = try await wait(8) { frames.has(key) }
                if key == 0 { line.firstMs = Self.milliseconds(since: start) }
            }
            line.pictures = frames.count
            line.played = frames.count > 0
            line.seekMs = Self.milliseconds(since: start) / 6
            decoder.close()
            Self.write(line)
            try await stage.close()
        }
    }

    private final class Frames: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: Set<Int> = []
        func add(_ key: Int) { lock.withLock { _ = keys.insert(key) } }
        func has(_ key: Int) -> Bool { lock.withLock { keys.contains(key) } }
        var count: Int { lock.withLock { keys.count } }
    }

    /// Whatever a player left where it keeps videos ready (`ReadAheadDisk`),
    /// spelled out here so that an older player is asked the same.
    private static var readAheadFiles: Int {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let folder = caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "").appendingPathComponent("ReadAhead")
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).count
    }

    /// What a video closed in the app's own window leaves behind: memory for
    /// each of eight, after two that fill the caches, and players that are
    /// still there.
    func testClosing() async throws {
        let setup = try requireSet()
        let url = try setup.url("plain/transport.ts")
        let movie = DetailsDto(provider: "test", url: "player-set", name: "Player test set", type: "Movie")
        let link = StreamLinkDto(url: url, name: "Test", source: "Test", quality: 1080, type: "VIDEO")
        var stillThere: [@MainActor () -> Bool] = []
        var start = 0
        for round in 0..<10 {
            let player = PlayerViewModel()
            player.playResolved(details: movie, episode: nil, links: [link], persistsProgress: false)
            PlayerWindowController.shared.present(player: player)
            _ = try await wait(10) { ((player.videoView as? MetalVideoView)?.presentedFrameCount ?? 0) > 10 }
            XCTAssertNotNil(player.videoView as? MetalVideoView, "the app's window shows no player")
            stillThere.append { [weak view = player.videoView as? MetalVideoView] in view != nil }
            player.close()
            PlayerWindowController.shared.closeWindow()
            try await Task.sleep(for: .milliseconds(700))
            if round == 1 { start = Self.memoryMB }
        }
        try await Task.sleep(for: .seconds(1))
        var line = Line(kind: "closing", name: "The app's window")
        line.played = true
        line.memoryMB = Self.memoryMB
        line.keptMB = Self.rounded(Double(Self.memoryMB - start) / 8)
        line.alive = stillThere.count { $0() }
        Self.write(line)
    }

    func testEncryption() async throws {
        let setup = try requireSet()
        for encryption in setup.plan.encryption where setup.ports[encryption.server] != nil {
            for (kind, file) in [("file", "base.mkv"), ("stream", "hls/index.m3u8")] {
                let stage = makeStage(width: 640, height: 360), view = stage.view
                let events = Events(view)
                let start = Date()
                view.setup(resource: try .remote(try setup.url("plain/" + file, server: encryption.server)), headers: [:], subtitles: [], startAt: nil)
                _ = try await wait(15) { events.restarts > 0 || events.failed }
                var line = Line(kind: "encryption", name: "\(encryption.name), \(kind)")
                line.played = events.restarts > 0 && !events.failed
                line.reason = events.failed ? view.lastFailureReason : nil
                line.firstMs = Self.milliseconds(since: start)
                Self.write(line)
                try await stage.close()
            }
        }
    }

    // MARK: - Helpers

    private func requireSet() throws -> Setup {
        let environment = ProcessInfo.processInfo.environment
        guard let plan = environment["CS_PLAYER_SET_PLAN"], let ports = environment["CS_PLAYER_SET_PORTS"] else {
            throw XCTSkip("scripts/run_player_set.sh runs the player test set")
        }
        // For trying a player option against the set: name=value, separated by spaces.
        MetalVideoView.optionOverridesForTesting = (environment["CS_PLAYER_SET_OPTIONS"] ?? "").split(separator: " ").compactMap {
            let pair = $0.split(separator: "=", maxSplits: 1).map(String.init)
            return pair.count == 2 ? (pair[0], pair[1]) : nil
        }
        addTeardownBlock { @MainActor in MetalVideoView.optionOverridesForTesting = [] }
        return Setup(plan: try JSONDecoder().decode(Plan.self, from: Data(contentsOf: URL(fileURLWithPath: plan))),
                     ports: try JSONDecoder().decode([String: Int].self, from: Data(ports.utf8)))
    }

    func testVersions() async throws {
        _ = try requireSet()
        let stage = makeStage(width: 64, height: 64), view = stage.view
        view.setup(resource: try .remote("http://127.0.0.1:9/none"), headers: [:], subtitles: [], startAt: nil)
        var line = Line(kind: "versions", name: "player")
        line.engine = view.diagnosticProperty("mpv-version")
        line.ffmpeg = view.diagnosticProperty("ffmpeg-version")
        line.decoder = view.rendererName
        Self.write(line)
        XCTAssertNotNil(line.engine)
        try await stage.close()
    }

    private func makeStage(width: Double, height: Double) -> Stage {
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        let view = MetalVideoView(frame: frame)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.contentView = view
        window.orderFrontRegardless()
        return Stage(view: view, window: window)
    }

    private func wait(_ seconds: Double, _ done: @MainActor () -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if done() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return done()
    }

    private func number(_ view: MetalVideoView, _ property: String) -> Double? {
        view.diagnosticProperty(property).flatMap(Double.init)
    }

    /// Printed, since the test host shares only its output with the script.
    private static func write(_ line: Line) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(line) else { return XCTFail("unreadable result for \(line.name)") }
        print("\nPLAYERSET " + String(decoding: data, as: UTF8.self))
    }

    private static func milliseconds(since start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

    private static func rounded(_ value: Double) -> Double { (value * 100).rounded() / 100 }

    private static var processorSeconds: Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }

    private static var memoryMB: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : 0
    }
}
