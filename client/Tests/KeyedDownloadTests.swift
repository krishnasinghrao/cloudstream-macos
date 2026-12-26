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
        for (kid, type, option) in [(nil, "VIDEO", "-/decryption_key"), (testKID, "VIDEO", "-/decryption_keys"),
                                    (nil, "DASH", "-/cenc_decryption_key"), (testKID, "DASH", "-/cenc_decryption_keys"),
                                    (nil, "M3U8", "-/seg_format_options"), (testKID, "M3U8", "-/seg_format_options")] {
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
        // What ffmpeg says when a demuxer has no such option.
        XCTAssertEqual(KeyedDownload.servedManifest(stderrTail: "[in#0] Opening\nOption decryption_key not found.\n"), .dash)
        XCTAssertEqual(KeyedDownload.servedManifest(stderrTail: "[hls @ 0x1] Opening\nOption decryption_keys not found.\n"), .hls)
        XCTAssertNil(KeyedDownload.servedManifest(stderrTail: "Server returned 404 Not Found"))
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

    /// 80 seconds of the clip, copied with `arguments` into `name`.
    private func make(_ name: String, _ arguments: [String]) throws -> URL {
        let file = folder.appendingPathComponent(name)
        XCTAssertEqual(try run(["-stream_loop", "39", "-i", Self.clip.path, "-c", "copy"] + arguments + [file.path]).status, 0, name)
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
    private func assertSavedEncrypted(_ item: DownloadService.QueueItem, line: UInt = #line) throws {
        XCTAssertEqual(item.state, .completed, item.failureReason?.label ?? "", line: line)
        guard item.state == .completed else { return }
        let file = item.destinationURL
        XCTAssertEqual(file.pathExtension, "mp4", line: line)
        XCTAssertTrue(DownloadPolicy.isEncrypted(mp4: file), line: line)
        XCTAssertFalse(DownloadPolicy.isEncrypted(mp4: Self.clip), line: line)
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
        _ = try make("hls/index.m3u8", ["-f", "hls", "-hls_time", "10", "-hls_playlist_type", "vod", "-hls_segment_type", "fmp4",
                                        "-hls_segment_options", "encryption_scheme=cenc-aes-ctr:encryption_key=\(testKey):encryption_kid=\(testKID)",
                                        "-hls_segment_filename", hls.appendingPathComponent("%d.m4s").path])
        for file in try FileManager.default.contentsOfDirectory(at: hls, includingPropertiesForKeys: nil) {
            try serve(file, at: "/hls/" + file.lastPathComponent, type: file.pathExtension == "m3u8" ? "application/vnd.apple.mpegurl" : "video/mp4")
        }
        let stream = try enqueue("Keyed HLS", [keyedLink(server.url("/hls/index.m3u8"), type: "M3U8", kid: testKID)])
        try await finish(stream)
        try assertSavedEncrypted(stream)

        try serve(try make("video.mp4", ["-an"] + Self.encryption), at: "/video.mp4")
        try serve(try make("sound.m4a", ["-vn"] + Self.encryption + ["-f", "mp4"]), at: "/sound.m4a")
        let split = try enqueue("Keyed Split", [keyedLink(server.url("/video.mp4"), audio: [AudioTrackDto(url: server.url("/sound.m4a"), language: "en")])])
        try await finish(split)
        try assertSavedEncrypted(split)
        XCTAssertEqual(try run(["-decryption_key", testKey, "-i", split.destinationURL.path, "-map", "0:a:0", "-c", "copy", "-f", "null", "-"]).status, 0,
                       "the sound is there")
    }

    func testCredentialsAndTheKeyBothStayOutOfTheRequestAndTheArguments() async throws {
        try serveKeyedFile(header: "Cookie: session=s3cret")
        let engine = try await LiveEngine.start()
        defer { engine.stop() }
        let client = engine.client
        let (registrar, revoker) = (service.relayRegistrar, service.relayRevoker)
        service.relayRegistrar = { try await client.registerMediaRelay($0) }
        service.relayRevoker = { await client.revokeMediaRelay(sessionID: $0) }
        defer { (service.relayRegistrar, service.relayRevoker) = (registrar, revoker) }
        let item = try enqueue("Keyed Relay", [keyedLink(server.url("/locked.mp4"), headers: ["Cookie": "session=s3cret"])])
        try await finish(item)
        try assertSavedEncrypted(item)
        XCTAssertFalse(server.requests.contains { $0.contains(testKey) })
    }

    // MARK: Which source, and what is refused

    func testASourceWithoutAKeyComesFirst() async throws {
        try serveKeyedFile()
        try serve(try make("open.mp4", ["-movflags", "+faststart"]), at: "/open.mp4")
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

    // MARK: How long a key lives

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
        for _ in 0..<200 where DownloadKeys.standard.hasKey(item.id) { try await Task.sleep(for: .milliseconds(50)) }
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
