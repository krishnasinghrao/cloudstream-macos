import XCTest
@testable import CloudStream

// Downloads of streams that their source sends encrypted and gives the key for
// (ADR-0031): saved encrypted with the same key, by the bundled ffmpeg, from a
// local server. The media is made here, by that same ffmpeg, from one small
// unencrypted clip.

private let testKey = "00112233445566778899aabbccddeeff"
private let testKID = "ffeeddccbbaa99887766554433221100"

private func keyedLink(_ url: String, type: String = "VIDEO", quality: Int = 1080, key: String = testKey, kid: String? = nil,
                       headers: [String: String] = [:], audio: [AudioTrackDto] = []) -> StreamLinkDto {
    StreamLinkDto(url: url, name: "locked", source: "s1", quality: quality, type: type, headers: headers, audioTracks: audio,
                  drm: ClearKeyDto(kid: kid, key: key))
}

private func permissions(_ url: URL) throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
}

private func temporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cs-keyed-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func next() -> Int { lock.withLock { value += 1; return value } }
}

// MARK: - The key and the arguments

final class KeyedDownloadPolicyTests: XCTestCase {
    private var folder: URL!
    private var keys: DownloadKeys!

    override func setUpWithError() throws {
        folder = try temporaryFolder()
        keys = DownloadKeys(root: folder.appendingPathComponent("DownloadKeys.noindex", isDirectory: true))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    func testNoArgumentHoldsTheKey() throws {
        let cases: [(kid: String?, type: String, option: String)] = [(nil, "VIDEO", "-/decryption_key"), (testKID, "VIDEO", "-/decryption_keys"),
                                                                    (nil, "DASH", "-/cenc_decryption_key"), (testKID, "DASH", "-/cenc_decryption_keys"),
                                                                    (nil, "M3U8", "-/seg_format_options"), (testKID, "M3U8", "-/seg_format_options")]
        for (kid, type, option) in cases {
            let link = keyedLink("https://cdn.example/v", type: type, kid: kid,
                                 audio: [AudioTrackDto(url: "https://cdn.example/a.m4a", language: "en")])
            let keyed = KeyedDownload(id: UUID(), key: try XCTUnwrap(link.drm), inputs: [.init(url: link.url, type: type), .file], keys: keys)
            try keyed.prepare()
            let arguments = try DownloadService.ffmpegArguments(link: link, outputPath: "/tmp/x.part", format: "mp4", keyed: keyed)
            XCTAssertFalse(arguments.contains { $0.contains(testKey) }, "\(arguments)")
            XCTAssertFalse(keyed.checkArguments(file: folder, at: 1).contains { $0.contains(testKey) })
            // Each input takes the key before its address, the output before its own.
            let inputs = arguments.indices.filter { arguments[$0] == "-i" }
            let first = try XCTUnwrap(arguments.firstIndex(of: option))
            XCTAssertLessThan(first, inputs[0])
            let second = try XCTUnwrap(arguments[inputs[0]...].firstIndex { $0.hasPrefix("-/decryption_key") })
            XCTAssertLessThan(second, inputs[1])
            let output = try XCTUnwrap(arguments.firstIndex(of: "-/encryption_key"))
            XCTAssertGreaterThan(output, inputs[1])
            XCTAssertEqual(arguments[arguments.firstIndex(of: "-encryption_scheme")! + 1], "cenc-aes-ctr")
            let written = arguments[arguments.firstIndex(of: "-encryption_kid")! + 1]
            XCTAssertEqual(written, kid ?? written)
            XCTAssertTrue(MediaResourcePolicy.isHexKey(written), "a source without a key ID gets a random one")
            // The files it names hold the key, for this user alone.
            for argument in [arguments[first + 1], arguments[second + 1], arguments[output + 1]] {
                XCTAssertTrue(try String(contentsOfFile: argument, encoding: .utf8).hasSuffix(testKey))
                XCTAssertEqual(try permissions(URL(fileURLWithPath: argument)), 0o600)
            }
            XCTAssertEqual(try permissions(keys.folder(keyed.id)), 0o700)
            XCTAssertEqual(try permissions(keys.root), 0o700)
        }
    }

    func testAnEncryptedStreamIsNeverWrittenAnyOtherWay() throws {
        let link = keyedLink("https://cdn.example/v.mp4")
        let keyed = KeyedDownload(id: UUID(), key: try XCTUnwrap(link.drm), inputs: [.file], keys: keys)
        XCTAssertThrowsError(try DownloadService.ffmpegArguments(link: link, outputPath: "/tmp/x.part", format: "mp4"))
        XCTAssertThrowsError(try DownloadService.ffmpegArguments(link: link, outputPath: "/tmp/x.part", format: "matroska", keyed: keyed))
        let other = KeyedDownload(id: UUID(), key: ClearKeyDto(kid: nil, key: testKID), inputs: [.file], keys: keys)
        XCTAssertThrowsError(try DownloadService.ffmpegArguments(link: link, outputPath: "/tmp/x.part", format: "mp4", keyed: other))
        let plain = StreamLinkDto(url: link.url, name: "n", source: "s", quality: 1, type: "VIDEO")
        XCTAssertThrowsError(try DownloadService.ffmpegArguments(link: plain, outputPath: "/tmp/x.part", format: "mp4", keyed: keyed))
        XCTAssertFalse(try DownloadService.ffmpegArguments(link: plain, outputPath: "/tmp/x.part", format: "mp4").contains { $0.contains("cryption") })
    }

    func testInputsAreToldApart() {
        XCTAssertEqual(KeyedDownload.Input(url: "https://a.example/x.mpd?t=1", type: "VIDEO"), .dash)
        XCTAssertEqual(KeyedDownload.Input(url: "https://a.example/x", type: "DASH"), .dash)
        XCTAssertEqual(KeyedDownload.Input(url: "https://a.example/x.m3u8", type: nil), .hls)
        XCTAssertEqual(KeyedDownload.Input(url: "https://a.example/x.mp4", type: "VIDEO"), .file)
        // ffmpeg says that the option doesn't fit, but not what it opened.
        func guess(_ input: KeyedDownload.Input, kid: String? = nil, _ log: String) -> DirectFileJob.Manifest? {
            KeyedDownload(id: UUID(), key: ClearKeyDto(kid: kid, key: testKey), inputs: [input], keys: keys).nextGuess(stderrTail: log)
        }
        XCTAssertEqual(guess(.file, "[in#0 @ 0x1] Opening\nOption decryption_key not found.\n"), .dash)
        XCTAssertEqual(guess(.file, kid: testKID, "Option decryption_keys not found.\n"), .dash)
        XCTAssertEqual(guess(.dash, "Option cenc_decryption_key not found.\n"), .hls)
        XCTAssertEqual(guess(.file, "[hls @ 0x1] Not detecting m3u8/hls with non standard extension and non standard mime type\n"), .hls)
        XCTAssertNil(guess(.hls, "Option seg_format_options not found.\n"))
        XCTAssertNil(guess(.file, "Server returned 404 Not Found"))
    }

    func testKeysAreKeptPerDownloadAndGoWithIt() throws {
        let (kept, gone) = (UUID(), UUID())
        for id in [kept, gone] {
            let keyed = KeyedDownload(id: id, key: ClearKeyDto(kid: testKID, key: testKey), inputs: [.dash], keys: keys)
            try keyed.prepare()
            keyed.finish(keepsKey: true)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: keys.folder(id).path), ["key"], "only the key stays")
        }
        // The file has one key, so its ID doesn't matter to the player.
        XCTAssertEqual(keys.key(kept), ClearKeyDto(kid: nil, key: testKey))
        try FileManager.default.createDirectory(at: keys.root.appendingPathComponent("not ours"), withIntermediateDirectories: true)
        keys.removeAll(except: [kept])
        XCTAssertTrue(keys.hasKey(kept))
        XCTAssertFalse(keys.hasKey(gone))
        XCTAssertNil(keys.key(gone))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keys.root.appendingPathComponent("not ours").path))
        try Data("rm -rf".utf8).write(to: keys.keyFile(kept))
        XCTAssertNil(keys.key(kept), "only a key is read back")
        KeyedDownload(id: kept, key: ClearKeyDto(kid: nil, key: testKey), inputs: [.file], keys: keys).finish(keepsKey: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: keys.folder(kept).path))
    }

    func testAKeyThatIsNoKeyIsRefused() {
        for (kid, key) in [(nil, "short"), ("x=y", testKey)] as [(String?, String)] {
            let keyed = KeyedDownload(id: UUID(), key: ClearKeyDto(kid: kid, key: key), inputs: [.file], keys: keys)
            XCTAssertThrowsError(try keyed.prepare())
            XCTAssertFalse(keys.hasKey(keyed.id))
        }
    }

    func testFailuresMoveOnToTheNextSource() {
        XCTAssertEqual(DownloadPolicy.FailureReason.encryptedFormat.disposition, .nextMirror)
        XCTAssertEqual(DownloadPolicy.FailureReason.wrongKey.disposition, .nextMirror)
        XCTAssertEqual(DownloadPolicy.FailureReason.keyNotStored.disposition, .terminal)
        XCTAssertEqual(KeyedDownload.checkPositions(duration: nil), [0])
        XCTAssertEqual(KeyedDownload.checkPositions(duration: 100), [0, 25, 50, 75])
    }
}

// MARK: - Real downloads

@MainActor
final class KeyedDownloadEndToEndTests: XCTestCase {
    private var server: RangeHTTPServer!
    private var folder: URL!
    private var ffmpeg: String!
    private var restore: [() -> Void] = []
    private var service: DownloadService { .shared }

    override func setUp() async throws {
        guard let path = DownloadService.ffmpegBinaryPath() else { throw XCTSkip("ffmpeg not bundled") }
        ffmpeg = path
        server = try RangeHTTPServer()
        folder = try temporaryFolder()
        let service = DownloadService.shared
        let (ready, failure, wait, resolver) = (service.isEngineReady, service.engineFailure, service.engineWait, service.linkResolver)
        restore = [{
            service.isEngineReady = ready
            service.engineFailure = failure
            service.engineWait = wait
            service.linkResolver = resolver
        }]
        service.isEngineReady = { true }
        service.engineFailure = { nil }
        service.engineWait = nil
    }

    override func tearDown() async throws {
        for item in service.queue where item.provider == "Keyed" {
            if item.state == .completed { service.deleteCompleted(item) } else { service.removeFromQueue(item) }
        }
        restore.forEach { $0() }
        if let folder { try? FileManager.default.removeItem(at: folder) }
        server = nil
    }

    // MARK: Helpers

    private static let clip = LiveEngine.repositoryRoot.appendingPathComponent("scripts/tests/fixtures/small-clip.mp4")

    /// Runs the bundled ffmpeg; returns its exit status and what it printed.
    @discardableResult
    private func run(_ arguments: [String]) throws -> (status: Int32, output: Data) {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-nostdin", "-y"] + arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    private static let encryption = ["-encryption_scheme", "cenc-aes-ctr", "-encryption_key", testKey, "-encryption_kid", testKID]

    /// The two-second clip `times` over, copied with `arguments` into `name`.
    private func make(_ name: String, _ arguments: [String], from clip: URL = KeyedDownloadEndToEndTests.clip, times: Int = 40) throws -> URL {
        let file = folder.appendingPathComponent(name)
        XCTAssertEqual(try run(["-stream_loop", "\(times - 1)", "-i", clip.path, "-c", "copy"] + arguments + [file.path]).status, 0, name)
        return file
    }

    private func serve(_ file: URL, at path: String, type: String = "video/mp4", header: String? = nil, delay: Double = 0) throws {
        var route = RangeHTTPServer.Route(body: try Data(contentsOf: file), contentType: type, requiredHeader: header)
        route.chunkDelay = delay
        server.set(path, route)
    }

    private func serveKeyedFile(header: String? = nil, delay: Double = 0) throws {
        try serve(try make("source.mp4", Self.encryption + ["-movflags", "+faststart"]), at: "/locked.mp4", header: header, delay: delay)
    }

    /// A DASH stream in pieces, its manifest at `path`.
    private func serveKeyedDASH(manifest path: String) throws {
        let dash = folder.appendingPathComponent("dash", isDirectory: true)
        try FileManager.default.createDirectory(at: dash, withIntermediateDirectories: true)
        _ = try make("dash/index.mpd", ["-f", "dash", "-seg_duration", "10", "-format_options",
                                        "encryption_scheme=cenc-aes-ctr:encryption_key=\(testKey):encryption_kid=\(testKID)"])
        for file in try FileManager.default.contentsOfDirectory(at: dash, includingPropertiesForKeys: nil) {
            let isManifest = file.pathExtension == "mpd"
            try serve(file, at: isManifest ? path : "/dash/" + file.lastPathComponent, type: isManifest ? "application/dash+xml" : "video/mp4")
        }
    }

    private func enqueue(_ name: String, _ links: [StreamLinkDto]) throws -> DownloadService.QueueItem {
        service.linkResolver = { provider, _, _ in LinksResponseDto(provider: provider, links: links, subtitles: []) }
        let data = "data-\(UUID().uuidString)"
        XCTAssertEqual(service.enqueue(.init(title: name, episodeLabel: "Movie", provider: "Keyed", episodeData: data,
                                             directory: folder, baseName: name, durationSeconds: nil)), .enqueued)
        return try XCTUnwrap(service.queueItem(forProvider: "Keyed", episodeData: data))
    }

    private func finish(_ item: DownloadService.QueueItem, timeout: TimeInterval = 60) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !item.state.isFinished, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
    }

    /// One picture of a file as JPEG; nil when there is none to decode.
    private func picture(_ file: URL, at seconds: Double, key: String?) throws -> Data? {
        let result = try run(["-xerror", "-err_detect", "explode"] + (key.map { ["-decryption_key", $0] } ?? [])
            + ["-ss", "\(seconds)", "-i", file.path, "-map", "0:v:0", "-frames:v", "1", "-c:v", "mjpeg", "-f", "mjpeg", "-"])
        return result.status == 0 && !result.output.isEmpty ? result.output : nil
    }

    /// Saved whole, encrypted, openable with its key and with no other.
    private func assertSavedEncrypted(_ item: DownloadService.QueueItem, tracks: Int = 2, line: UInt = #line) throws {
        XCTAssertEqual(item.state, .completed, item.failureReason?.label ?? "", line: line)
        guard item.state == .completed else { return }
        let file = item.destinationURL
        XCTAssertEqual(file.pathExtension, "mp4", line: line)
        XCTAssertEqual(DownloadPolicy.encryptedTracks(inMP4: file), tracks, line: line)
        XCTAssertNil(DownloadPolicy.encryptedTracks(inMP4: Self.clip), line: line)
        let plain = try make("plain.mp4", [])
        for second in [0.0, 41, 77] {
            let expected = try XCTUnwrap(try picture(plain, at: second, key: nil), line: line)
            XCTAssertEqual(try picture(file, at: second, key: testKey), expected, "the source's own picture at \(second) s", line: line)
            XCTAssertNil(try picture(file, at: second, key: testKID), "a wrong key", line: line)
            XCTAssertNil(try picture(file, at: second, key: nil), "no key", line: line)
        }
        XCTAssertEqual(service.savedKey(for: file), ClearKeyDto(kid: nil, key: testKey), line: line)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: DownloadKeys.standard.folder(item.id).path), ["key"], line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.partURL.path), line: line)
    }

    // MARK: What is saved

    func testAKeyedFileIsSavedEncryptedAndItsKeyIsInNoArgument() async throws {
        try serveKeyedFile(delay: 0.25)
        let item = try enqueue("Keyed File", [keyedLink(server.url("/locked.mp4"))])
        // What every program of this user can read while it runs.
        var seen = ""
        for _ in 0..<200 where !item.state.isFinished {
            let list = Process(), output = Pipe()
            list.executableURL = URL(fileURLWithPath: "/bin/ps")
            list.arguments = ["-axww", "-o", "args="]
            list.standardOutput = output
            try list.run()
            let lines = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            list.waitUntilExit()
            seen += lines.split(separator: "\n").filter { $0.contains("cryption_key") }.joined(separator: "\n")
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(seen.contains("-/encryption_key"), "the run was looked at")
        XCTAssertFalse(seen.contains(testKey))
        try await finish(item)
        try assertSavedEncrypted(item)
    }

    func testAKeyedDASHStreamIsSavedAlsoWhenItsAddressDoesNotSaySo() async throws {
        try serveKeyedDASH(manifest: "/dash/index.mpd")
        let named = try enqueue("Keyed DASH", [keyedLink(server.url("/dash/index.mpd"), type: "DASH", kid: testKID)])
        try await finish(named)
        try assertSavedEncrypted(named)

        try serve(folder.appendingPathComponent("dash/index.mpd"), at: "/dash/watch", type: "application/dash+xml")
        let unnamed = try enqueue("Keyed Surprise", [keyedLink(server.url("/dash/watch"))])
        try await finish(unnamed)
        try assertSavedEncrypted(unnamed)
    }

    func testKeyedHLSAndSeparateSoundAreSaved() async throws {
        let hls = folder.appendingPathComponent("hls", isDirectory: true)
        try FileManager.default.createDirectory(at: hls, withIntermediateDirectories: true)
        // Picture and sound apart: ffmpeg writes a wrong key record for a
        // second track in the same pieces.
        for (name, only) in [("index", "-an"), ("sound", "-vn")] {
            _ = try make("hls/\(name).m3u8", [only, "-f", "hls", "-hls_time", "10", "-hls_playlist_type", "vod", "-hls_segment_type", "fmp4",
                                              "-hls_segment_options", "encryption_scheme=cenc-aes-ctr:encryption_key=\(testKey):encryption_kid=\(testKID)",
                                              "-hls_fmp4_init_filename", "\(name)-start.mp4",
                                              "-hls_segment_filename", hls.appendingPathComponent("\(name)-%d.m4s").path])
        }
        for file in try FileManager.default.contentsOfDirectory(at: hls, includingPropertiesForKeys: nil) {
            try serve(file, at: "/hls/" + file.lastPathComponent, type: file.pathExtension == "m3u8" ? "application/vnd.apple.mpegurl" : "video/mp4")
        }
        let stream = try enqueue("Keyed HLS", [keyedLink(server.url("/hls/index.m3u8"), type: "M3U8", kid: testKID,
                                                         audio: [AudioTrackDto(url: server.url("/hls/sound.m3u8"), language: "en")])])
        try await finish(stream)
        try assertSavedEncrypted(stream)
        // At an address that names neither a playlist nor a manifest.
        try serve(hls.appendingPathComponent("index.m3u8"), at: "/hls/watch", type: "application/vnd.apple.mpegurl")
        let unnamed = try enqueue("Keyed HLS Surprise", [keyedLink(server.url("/hls/watch"))])
        try await finish(unnamed)
        try assertSavedEncrypted(unnamed, tracks: 1)

        try serve(try make("video.mp4", ["-an"] + Self.encryption), at: "/video.mp4")
        try serve(try make("sound.m4a", ["-vn"] + Self.encryption + ["-f", "mp4"]), at: "/sound.m4a")
        let split = try enqueue("Keyed Split", [keyedLink(server.url("/video.mp4"), audio: [AudioTrackDto(url: server.url("/sound.m4a"), language: "en")])])
        try await finish(split)
        try assertSavedEncrypted(split)
        XCTAssertEqual(try run(["-decryption_key", testKey, "-i", split.destinationURL.path, "-map", "0:a:0", "-c", "copy", "-f", "null", "-"]).status, 0,
                       "the sound is there")
    }

    func testCredentialsAndTheKeyBothStayOutOfTheRequestAndTheArguments() async throws {
        try serveKeyedFile()
        try serve(folder.appendingPathComponent("source.mp4"), at: "/private.mp4", header: "Cookie: session=s3cret")
        // Stands in for the engine's relay, which adds the cookie itself.
        let (registrar, revoker) = (service.relayRegistrar, service.relayRevoker)
        let relayed = server.url("/locked.mp4"), origin = server.url("/private.mp4")
        service.relayRegistrar = { resources in
            XCTAssertEqual(resources.map(\.url), [origin])
            XCTAssertEqual(resources.first?.headers["Cookie"], "session=s3cret")
            return .init(sessionID: "fixture", urls: [relayed])
        }
        service.relayRevoker = { _ in }
        defer { (service.relayRegistrar, service.relayRevoker) = (registrar, revoker) }
        let item = try enqueue("Keyed Relay", [keyedLink(origin, headers: ["Cookie": "session=s3cret"])])
        try await finish(item)
        try assertSavedEncrypted(item)
        XCTAssertFalse(server.requests.contains { $0.contains(testKey) || $0.contains("s3cret") || $0.contains("/private.mp4") })
    }

    /// ffmpeg's own MP4 writer leaves this kind of sound open
    /// (scripts/media-patches/ffmpeg-encrypt-ac3.patch).
    func testSurroundSoundIsEncryptedToo() async throws {
        let clip = Self.clip.deletingLastPathComponent().appendingPathComponent("small-clip-eac3.mp4")
        try serve(try make("surround.mp4", Self.encryption + ["-movflags", "+faststart"], from: clip), at: "/surround.mp4")
        let item = try enqueue("Surround", [keyedLink(server.url("/surround.mp4"))])
        try await finish(item)
        XCTAssertEqual(item.state, .completed, item.failureReason?.label ?? "")
        let sound = try Data(contentsOf: try make("sound.eac3", ["-vn", "-f", "eac3"], from: clip))
        let saved = try Data(contentsOf: item.destinationURL)
        XCTAssertGreaterThan(sound.count, 8000)
        for start in stride(from: 0, to: 8000, by: 400) {
            XCTAssertNil(saved.range(of: sound.subdata(in: start..<(start + 40))), "open sound at \(start)")
        }
        XCTAssertEqual(try run(["-xerror", "-err_detect", "explode", "-decryption_key", testKey, "-i", item.destinationURL.path,
                                "-map", "0:a:0", "-c:a", "pcm_s16le", "-f", "null", "-"]).status, 0, "it plays with the key")
    }

    // MARK: Which source, and what is refused

    func testASourceWithoutAKeyComesFirst() async throws {
        try serveKeyedFile()
        // The direct downloader takes less than half a megabyte for an error page.
        try serve(try make("open.mp4", ["-movflags", "+faststart"], times: 80), at: "/open.mp4")
        let open = StreamLinkDto(url: server.url("/open.mp4"), name: "open", source: "s2", quality: 480, type: "VIDEO")
        let item = try enqueue("Both Ways", [keyedLink(server.url("/locked.mp4")), open])
        try await finish(item)
        XCTAssertEqual(item.state, .completed, item.failureReason?.label ?? "")
        XCTAssertFalse(server.requests.contains { $0.contains("/locked.mp4") })
        XCTAssertNil(service.savedKey(for: item.destinationURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: DownloadKeys.standard.folder(item.id).path))
        let offered = try await service.availableSources(provider: "Keyed", providerID: nil, episodeData: "d")
        XCTAssertEqual(offered.map(\.name), ["open", "locked"], "the encrypted one can still be picked")
    }

    func testAWrongKeySavesNothingAndTheNextSourceIsUsed() async throws {
        try serveKeyedFile()
        let wrong = keyedLink(server.url("/locked.mp4"), key: testKID)
        let failed = try enqueue("Wrong Key", [wrong])
        try await finish(failed)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.failureReason, .wrongKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failed.partURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: failed.destinationURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: DownloadKeys.standard.folder(failed.id).path))

        let item = try enqueue("Second Key", [wrong, keyedLink(server.url("/locked.mp4"), quality: 720)])
        try await finish(item)
        try assertSavedEncrypted(item)
    }

    func testSoundUnderAnotherKeyIsNotTakenForSaved() async throws {
        try serve(try make("video.mp4", ["-an"] + Self.encryption), at: "/video.mp4")
        let other = ["-encryption_scheme", "cenc-aes-ctr", "-encryption_key", testKID, "-encryption_kid", testKey]
        try serve(try make("sound.m4a", ["-vn"] + other + ["-f", "mp4"]), at: "/sound.m4a")
        // Without a key ID the sound is noise, with one it is left out.
        for kid in [nil, testKID] {
            let item = try enqueue("Two Keys \(kid == nil ? 1 : 2)", [keyedLink(server.url("/video.mp4"), kid: kid,
                                                                               audio: [AudioTrackDto(url: server.url("/sound.m4a"), language: "en")])])
            try await finish(item)
            XCTAssertEqual(item.state, .failed)
            XCTAssertEqual(item.failureReason, .wrongKey)
            XCTAssertFalse(DownloadKeys.standard.hasKey(item.id))
        }
    }

    // MARK: How long a key lives

    /// The file has its final name, or is about to get it: from here on the
    /// key belongs to it, whatever goes wrong.
    func testAFinishedFileNeverLosesItsKey() async throws {
        enum Fault: Error { case rename, save }
        try serveKeyedFile()
        let store = LibraryStore.shared, oldFault = store.persistenceFault
        defer {
            store.persistenceFault = oldFault
            service.finalizationFault = nil
            service.finalizationRenameFault = nil
        }
        // A crash before and after the rename; the next launch goes on.
        for boundary in [DownloadService.FinalizationBoundary.intentSaved, .renamed] {
            service.finalizationFault = { $0 == boundary }
            let item = try enqueue("Crash \(boundary)", [keyedLink(server.url("/locked.mp4"))])
            for _ in 0..<600 where item.state != .finalizing { try await Task.sleep(for: .milliseconds(50)) }
            service.discardInMemoryItem(id: item.id)
            service.finalizationFault = nil
            try service.retryRestoringQueue()
            // Finished from the file that is there.
            let record = try XCTUnwrap(try store.downloadRecord(id: item.id))
            XCTAssertEqual(record.status, .completed)
            XCTAssertEqual(service.savedKey(for: record.destinationURL), ClearKeyDto(kid: nil, key: testKey), "\(boundary)")
            XCTAssertEqual(service.deleteCompleted(recordID: item.id, provider: "Keyed", destinationURL: record.destinationURL), .deleted(sidecarFailures: []))
        }
        // A rename that fails, then a completion that can't be recorded: Retry
        // finishes both without a second download.
        let renamed = Counter()
        service.finalizationRenameFault = { renamed.next() == 1 ? Fault.rename : nil }
        let item = try enqueue("Rename", [keyedLink(server.url("/locked.mp4"))])
        try await finish(item)
        XCTAssertEqual(item.state, .failed)
        XCTAssertTrue(DownloadKeys.standard.hasKey(item.id))
        let requests = server.requests.count
        store.persistenceFault = { [weak item] in if $0 == .mutationCommit, item?.state == .completed { throw Fault.save } }
        service.retry(item)
        XCTAssertEqual(item.state, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.destinationURL.path), "it has its final name")
        XCTAssertTrue(DownloadKeys.standard.hasKey(item.id))
        // Tidying the list must not take the key of a video that is there.
        service.clearFinished()
        service.removeFromQueue(item)
        XCTAssertTrue(service.queue.contains { $0.id == item.id })
        XCTAssertTrue(DownloadKeys.standard.hasKey(item.id))
        store.persistenceFault = oldFault
        service.retry(item)
        XCTAssertEqual(server.requests.count, requests, "nothing was downloaded again")
        try assertSavedEncrypted(item)
        // Tidying the list hides the row and keeps the video.
        let file = item.destinationURL, id = item.id
        service.clearFinished()
        XCTAssertEqual(service.savedKey(for: file), ClearKeyDto(kid: nil, key: testKey))
        XCTAssertEqual(service.deleteCompleted(recordID: id, provider: "Keyed", destinationURL: file), .deleted(sidecarFailures: []))
        XCTAssertFalse(DownloadKeys.standard.hasKey(id))
    }

    /// Paused while the relay is being asked, then resumed: the first run's
    /// answer comes late and must leave the second one's key alone.
    func testARunThatWasReplacedLeavesTheNewKeyAlone() async throws {
        try serveKeyedFile(delay: 0.3)
        let address = server.url("/locked.mp4"), calls = Counter(), gate = AsyncStream<Void>.makeStream()
        let (registrar, revoker) = (service.relayRegistrar, service.relayRevoker)
        defer { (service.relayRegistrar, service.relayRevoker) = (registrar, revoker) }
        service.relayRevoker = { _ in }
        service.relayRegistrar = { _ in
            if calls.next() == 1 { for await _ in gate.stream { break } }
            return .init(sessionID: "fixture", urls: [address])
        }
        let item = try enqueue("Replaced", [keyedLink(address, headers: ["Cookie": "a=b"])])
        for _ in 0..<200 where calls.count < 1 { try await Task.sleep(for: .milliseconds(20)) }
        service.pause(item)
        XCTAssertEqual(item.state, .paused)
        service.resume(item)
        for _ in 0..<200 where !DownloadKeys.standard.hasKey(item.id) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(calls.count, 2)
        gate.continuation.yield()
        gate.continuation.finish()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(DownloadKeys.standard.hasKey(item.id))
        try await finish(item)
        try assertSavedEncrypted(item)
    }

    func testAQuitInTheMiddleStartsAgainAndDeletingTakesTheKeyAlong() async throws {
        try serveKeyedFile(delay: 0.5)
        let item = try enqueue("Quit", [keyedLink(server.url("/locked.mp4"))])
        for _ in 0..<200 where !DownloadKeys.standard.hasKey(item.id) { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(DownloadKeys.standard.hasKey(item.id))
        // As a quit would: the item is forgotten, its record says where it was.
        service.discardInMemoryItem(id: item.id)
        try await Task.sleep(for: .seconds(1))
        try serveKeyedFile()
        try service.retryRestoringQueue()
        let restored = try XCTUnwrap(service.queue.first { $0.id == item.id })
        try await finish(restored)
        try assertSavedEncrypted(restored)

        // Reopening the list keeps the key of a download that exists.
        try service.retryRestoringQueue()
        XCTAssertTrue(DownloadKeys.standard.hasKey(item.id))
        XCTAssertEqual(service.deleteCompleted(recordID: item.id, provider: "Keyed", destinationURL: restored.destinationURL), .deleted(sidecarFailures: []))
        XCTAssertFalse(FileManager.default.fileExists(atPath: DownloadKeys.standard.folder(item.id).path))
    }

    func testCancellingTakesTheKeyAlong() async throws {
        try serveKeyedFile(delay: 0.5)
        let item = try enqueue("Cancelled", [keyedLink(server.url("/locked.mp4"))])
        for _ in 0..<200 where !DownloadKeys.standard.hasKey(item.id) { try await Task.sleep(for: .milliseconds(50)) }
        service.cancel(item)
        for _ in 0..<200 where DownloadKeys.standard.hasKey(item.id) || FileManager.default.fileExists(atPath: item.partURL.path) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: DownloadKeys.standard.folder(item.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.partURL.path))
    }

    func testTheKeyShowsUpNowhereElse() async throws {
        try serveKeyedFile()
        let item = try enqueue("Nowhere Else", [keyedLink(server.url("/locked.mp4"), kid: testKID)])
        try await finish(item)
        try assertSavedEncrypted(item)
        let store = LibraryStore.shared
        service.addCompletedToCurrentLibrary(try XCTUnwrap(try store.downloadRecord(id: item.id)))

        let record = try XCTUnwrap(try store.downloadRecord(id: item.id))
        let texts = [record.episodeData, record.destinationPath, record.failureReason, record.preferredSource, record.title]
        XCTAssertFalse(texts.contains { $0?.contains(testKey) == true }, "the downloads list")

        var places: [String: Data] = [:]
        places["the diagnostics export"] = await DiagnosticsExporter.bundle(appState: .shared)
        let backup = folder.appendingPathComponent("backup.json")
        _ = try BackupService.shared.write(try BackupService.shared.makeDocument(appState: nil), to: backup)
        places["a backup"] = try Data(contentsOf: backup)
        ClientLogFile.shared.flush()
        places["the log"] = try Data(contentsOf: ClientLogFile.shared.url)
        places["the video"] = try Data(contentsOf: item.destinationURL)
        for (place, data) in places {
            XCTAssertFalse(data.isEmpty, place)
            XCTAssertNil(data.range(of: Data(testKey.utf8)), place)
        }
        // The key itself, as bytes, in the file that anyone can copy.
        let digits = Array(testKey)
        let bytes = Data(stride(from: 0, to: digits.count, by: 2).compactMap { UInt8(String(digits[$0...($0 + 1)]), radix: 16) })
        XCTAssertEqual(bytes.count, 16)
        XCTAssertNil(places["the video"]?.range(of: bytes))
        XCTAssertTrue(DownloadKeys.standard.root.lastPathComponent.hasSuffix(".noindex"), "Spotlight leaves such a folder out")
    }

    // MARK: Playing it

    func testTheSavedFileOpensWithItsKeyHereAndInNoOtherPlayer() async throws {
        try serveKeyedFile()
        let item = try enqueue("Played", [keyedLink(server.url("/locked.mp4"))])
        try await finish(item)
        try assertSavedEncrypted(item)
        let record = try XCTUnwrap(try LibraryStore.shared.downloadRecord(id: item.id))
        let player = PlayerViewModel()
        defer { player.close() }
        await player.play(details: LibraryStore.details(ofDownload: record), episode: nil, preferences: .shared, localMediaURL: record.destinationURL)
        XCTAssertEqual(player.loadRequest?.resource.origin, .authorizedLocal)
        XCTAssertEqual(player.loadRequest?.decryption, ClearKeyDto(kid: nil, key: testKey))
        let link = try XCTUnwrap(player.activeLink)
        XCTAssertTrue(ExternalPlayer.allCases.allSatisfy { !$0.supports(link) })

        let other = folder.appendingPathComponent("Another.mp4")
        try FileManager.default.copyItem(at: Self.clip, to: other)
        await player.play(details: LibraryStore.details(ofDownload: record), episode: nil, preferences: .shared, localMediaURL: other)
        XCTAssertNotNil(player.loadRequest)
        XCTAssertNil(player.loadRequest?.decryption, "the key belongs to its own file")
    }
}
