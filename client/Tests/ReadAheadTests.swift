import Network
import XCTest
@testable import CloudStream

/// Minutes ahead on disk, what a slow source needs, and which files the
/// app's own loader reads.
@MainActor
final class ReadAheadTests: XCTestCase {
    private let gigabyte: Int64 = 1 << 30

    func testTheDiskIsUsedOnlyWhereThereIsRoom() {
        XCTAssertNil(ReadAheadDisk.budget(free: nil))
        XCTAssertNil(ReadAheadDisk.budget(free: 9 * gigabyte), "a full disk is left alone")
        XCTAssertEqual(ReadAheadDisk.budget(free: 20 * gigabyte), 2 * gigabyte, "a tenth of what is free")
        XCTAssertEqual(ReadAheadDisk.budget(free: 2000 * gigabyte), ReadAheadDisk.most)
    }

    func testMinutesAheadOnDisk() {
        func ahead(_ bitrate: Double, _ budget: Int64?) -> Int {
            StreamFit.bufferPlan(bitrate: bitrate, physicalMemory: 8 << 30, diskBudget: budget).aheadSeconds
        }
        XCTAssertEqual(ahead(25e6, 6 * gigabyte), 600, "4K: ten minutes")
        XCTAssertEqual(ahead(80e6, 6 * gigabyte), 480, "never more than fits")
        XCTAssertEqual(ahead(80e6, gigabyte), 60, "one minute at least")
        XCTAssertEqual(ahead(25e6, nil), StreamFit.BufferPlan.standard.aheadSeconds, "in memory only bytes count")
    }

    func testWhatWasPlayedKeepsWithinItsShare() {
        func behind(_ bitrate: Double, _ budget: Int64) -> Int {
            StreamFit.bufferPlan(bitrate: bitrate, physicalMemory: 8 << 30, diskBudget: budget).behindSeconds
        }
        XCTAssertEqual(behind(25e6, 6 * gigabyte), 120)
        XCTAssertEqual(behind(60e6, gigabyte), 30)
        XCTAssertEqual(behind(400e6, gigabyte), 15)
    }

    func testTheFilesAverageStandsInUntilTheVideoIsMeasured() {
        var pace = DownloadPace()
        pace.noteBitrate(audio: 128_000)
        XCTAssertNil(pace.bitrate, "sound alone says nothing")
        pace.noteFileBitrate(15e6)
        XCTAssertEqual(pace.bitrate, 15e6)
        pace.noteBitrate(video: 12e6)
        XCTAssertEqual(pace.bitrate, 12_128_000)
        pace.reset()
        XCTAssertNil(pace.bitrate)
    }

    func testAHostIsSilentOnlyWhileItIsAsked() {
        var pace = DownloadPace()
        let start = ContinuousClock.now
        XCTAssertEqual(pace.silence(now: start), .zero, "nothing came yet")
        pace.noteCacheEnd(100, now: start)
        pace.noteCacheEnd(100, now: start + .seconds(5))
        XCTAssertEqual(pace.silence(now: start + .seconds(8)), .seconds(8))
        pace.noteCacheEnd(101, now: start + .seconds(9))
        XCTAssertEqual(pace.silence(now: start + .seconds(10)), .seconds(1))
        pace.noteIdle(true, now: start + .seconds(11))
        XCTAssertEqual(pace.silence(now: start + .seconds(60)), .zero, "a full buffer asks for nothing")
        pace.noteIdle(false, now: start + .seconds(60))
        XCTAssertEqual(pace.silence(now: start + .seconds(62)), .seconds(2))
        pace.noteJump(now: start + .seconds(63))
        XCTAssertEqual(pace.silence(now: start + .seconds(64)), .seconds(1), "a jump starts over")
    }

    // MARK: Which files

    private func link(_ url: String, _ type: String = "VIDEO") -> StreamLinkDto {
        StreamLinkDto(url: url, name: "n", source: "s", quality: 2160, type: type)
    }

    func testOnlySingleFilesCount() {
        XCTAssertTrue(StreamFit.isSingleFile(link("https://a.example/film.mkv?token=1")))
        XCTAssertTrue(StreamFit.isSingleFile(link("https://a.example/get/1")))
        XCTAssertFalse(StreamFit.isSingleFile(link("https://a.example/get/1", "M3U8")))
        XCTAssertFalse(StreamFit.isSingleFile(link("https://a.example/get/1", "DASH")))
        XCTAssertFalse(StreamFit.isSingleFile(link("https://a.example/list.m3u8")))
        XCTAssertFalse(StreamFit.isSingleFile(link("https://a.example/list.MPD?x=1")))
        XCTAssertFalse(StreamFit.isSingleFile(StreamLinkDto(
            url: "https://a.example/film.mp4", name: "n", source: "s", quality: 1080, type: "VIDEO",
            audioTracks: [AudioTrackDto(url: "https://a.example/sound.m4a")])))
    }

    func testWhatTheLoaderReads() throws {
        let hosts = MediaHosts()
        func reads(_ url: String) throws -> Bool { MediaLoader.canRead(try .remote(url), hosts: hosts) }
        XCTAssertTrue(try reads("https://media.example/film.mkv?sig=a%2Fb"))
        XCTAssertTrue(try reads("http://media.example/get/1"))
        XCTAssertFalse(try reads("https://media.example/list.m3u8"))
        for local in ["http://192.168.1.4/film.mkv", "http://nas.local/film.mkv", "http://10.0.0.1:8096/film.mkv", "http://[fd00::1]/film.mkv"] {
            XCTAssertFalse(try reads(local), "a server at home plays as it always did: \(local)")
            XCTAssertFalse(MediaLoader.allows(URL(string: local)!), "and no redirect leads there")
        }
        XCTAssertFalse(MediaLoader.allows(URL(string: "ftp://media.example/film.mkv")!))
        XCTAssertFalse(MediaLoader.allows(URL(string: "file:///etc/hosts")!))
        hosts.stepAside("media.example")
        XCTAssertFalse(try reads("https://media.example/film.mkv"))
        let file = try PlaybackResource.authorizedLocal(URL(fileURLWithPath: "/tmp/film.mkv"))
        XCTAssertFalse(MediaLoader.canRead(file, hosts: hosts))
    }

    func testTheLoadersAddress() {
        let url = URL(string: "https://media.example/a/film.MKV?x=1")!
        XCTAssertEqual(MediaLoaderStream.address(7, for: url), "csmedia://7/video.mkv")
        XCTAssertEqual(MediaLoaderStream.id(in: "csmedia://7/video.mkv"), 7)
        XCTAssertEqual(MediaLoaderStream.address(7, for: URL(string: "https://media.example/get")!), "csmedia://7/video")
        XCTAssertNil(MediaLoaderStream.id(in: "https://7/video.mkv"))
        XCTAssertNil(MediaLoaderStream.id(in: "csmedia://x/video.mkv"))
        XCTAssertThrowsError(try PlaybackResource.remote("csmedia://7/video.mkv"), "no source can name one")
    }

    func testTheViewIsToldWhatItMayDo() {
        let saved = UserPreferences.shared.usesMoreConnections
        defer { UserPreferences.shared.usesMoreConnections = saved }
        UserPreferences.shared.usesMoreConnections = false
        let movie = DetailsDto(provider: "test", url: "read-ahead", name: "Film", type: "Movie")
        let vm = PlayerViewModel()
        defer { vm.close() }
        vm.playResolved(details: movie, episode: nil, links: [link("https://a.example/film.mkv")], persistsProgress: false)
        XCTAssertEqual(vm.loadRequest?.loading, MediaLoading(isFile: true, moreConnections: false, aheadOnDisk: true, hls: nil))
        vm.playResolved(details: movie, episode: nil, links: [link("https://a.example/list.m3u8", "M3U8")], persistsProgress: false)
        XCTAssertEqual(vm.loadRequest?.loading, MediaLoading(isFile: false, moreConnections: false, aheadOnDisk: false, hls: HLSPlan(isCertain: true)),
                       "a playlist may name a key, and what is kept is unscrambled")
    }

    // MARK: Apple's networking

    /// What the loader builds on: a request that was held goes on with the
    /// next byte, and one connection doesn't wait for another.
    func testAHeldRequestGoesOnWithTheNextByte() async throws {
        let server = try RangeServer(size: 24 << 20)
        let url = URL(string: "http://127.0.0.1:\(server.port)/film.mkv")!
        let source = MediaLoader.Source(url: url, headers: [:])
        var limits = MediaLoader.Limits()
        limits.window = 1 << 20
        let loader = MediaLoader(source: source, hosts: MediaHosts(), opened: OpenedFiles(), limits: limits,
                                 transport: URLSessionMediaTransport(redirect: { _ in nil }))
        defer { loader.close() }
        let reader = try XCTUnwrap(loader.openReader(.video))
        let good = await withCheckedContinuation { done in
            Thread.detachNewThread {
                let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 128 << 10, alignment: 16)
                defer { buffer.deallocate() }
                var place = 0
                while true {
                    let got = reader.read(into: buffer)
                    guard got > 0 else { break }
                    guard buffer[0..<got].elementsEqual(server.bytes[place..<place + got]) else { return done.resume(returning: -place) }
                    // Rests now and then, so the request is held each time.
                    if place / (4 << 20) != (place + got) / (4 << 20) { Thread.sleep(forTimeInterval: 0.5) }
                    place += got
                }
                done.resume(returning: place)
            }
        }
        XCTAssertEqual(good, 24 << 20)
        XCTAssertEqual(loader.log.requests, 1)
    }
}

/// Answers any request with the rest of one file.
private final class RangeServer: @unchecked Sendable {
    let bytes: Data
    private(set) var port = 0
    private let listener: NWListener

    init(size: Int) throws {
        var bytes = Data(count: size)
        bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for index in stride(from: 0, to: size, by: 8) { buffer.storeBytes(of: UInt64(index) &* 0x9E37_79B9_7F4A_7C15, toByteOffset: index, as: UInt64.self) }
        }
        self.bytes = bytes
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                guard let self, let data else { return }
                let head = String(decoding: data, as: UTF8.self)
                let from = head.range(of: "bytes=").flatMap { Int(head[$0.upperBound...].prefix { $0.isNumber }) } ?? 0
                let answer = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(size - from)\r\nContent-Range: bytes \(from)-\(size - 1)/\(size)\r\n\r\n"
                connection.send(content: Data(answer.utf8) + self.bytes[from...], completion: .contentProcessed { _ in })
            }
        }
        listener.start(queue: .global())
        _ = ready.wait(timeout: .now() + 5)
        port = Int(listener.port?.rawValue ?? 0)
    }

    deinit { listener.cancel() }
}
