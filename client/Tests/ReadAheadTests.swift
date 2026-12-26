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
        let budget = 6 * gigabyte
        func ahead(_ bitrate: Double, _ rate: Double?, _ budget: Int64?) -> Int {
            StreamFit(bitrate: bitrate, sourceRate: rate).bufferPlan(physicalMemory: 8 << 30, diskBudget: budget).aheadSeconds
        }
        XCTAssertEqual(ahead(25e6, 12.5e6, budget), 300, "4K on a fast source: five minutes")
        XCTAssertEqual(ahead(25e6, 4e6, budget), 600, "closer to its limit: ten")
        XCTAssertEqual(ahead(25e6, 2.5e6, budget), 1500, "too slow: what fits, so a pause can fill it")
        XCTAssertEqual(ahead(80e6, 12e6, budget), 480, "never more than fits")
        XCTAssertEqual(ahead(80e6, 40e6, gigabyte), 60, "one minute at least")
        XCTAssertEqual(ahead(25e6, nil, budget), 300, "the average alone, before the source is measured")
        XCTAssertEqual(ahead(25e6, 2.5e6, nil), StreamFit.BufferPlan.standard.aheadSeconds, "in memory only bytes count")
    }

    func testWhatWasPlayedKeepsWithinItsShare() {
        func behind(_ bitrate: Double, _ budget: Int64) -> Int {
            StreamFit(bitrate: bitrate, sourceRate: 20e6).bufferPlan(physicalMemory: 8 << 30, diskBudget: budget).behindSeconds
        }
        XCTAssertEqual(behind(25e6, 6 * gigabyte), 120)
        XCTAssertEqual(behind(60e6, gigabyte), 30)
        XCTAssertEqual(behind(400e6, gigabyte), 15)
    }

    func testHowLongToLoadFirst() throws {
        // 90 % of what a video with 50 minutes left needs.
        let fit = StreamFit(bitrate: 20e6, sourceRate: 2.25e6)
        let wait = try XCTUnwrap(fit.headStart(remaining: 3000, ahead: 0, limit: 1800))
        XCTAssertEqual(wait, 3000 * 0.1 * 1.1 / 0.9, accuracy: 0.01)
        XCTAssertLessThan(try XCTUnwrap(fit.headStart(remaining: 3000, ahead: 100, limit: 1800)), wait)
        XCTAssertNil(fit.headStart(remaining: 3000, ahead: 320, limit: 1800), "nearly there: not worth a word")
        XCTAssertNil(fit.headStart(remaining: 3000, ahead: 0, limit: 300), "more than may be held")
        XCTAssertNil(StreamFit(bitrate: 20e6, sourceRate: 0.8e6).headStart(remaining: 3000, ahead: 0, limit: 1800), "far too slow")
        XCTAssertNil(StreamFit(bitrate: 20e6, sourceRate: 5e6).headStart(remaining: 3000, ahead: 0, limit: 1800), "fast enough")
        XCTAssertNil(StreamFit(bitrate: nil, sourceRate: 5e6).headStart(remaining: 3000, ahead: 0, limit: 1800))
    }

    func testTheFilesAverageStandsInUntilTheVideoIsMeasured() {
        var pace = DownloadPace(sampling: .init(busyFor: .zero, span: .zero))
        pace.noteBitrate(audio: 128_000)
        XCTAssertNil(pace.bitrate, "sound alone says nothing")
        pace.noteFileBitrate(15e6)
        XCTAssertEqual(pace.bitrate, 15e6)
        pace.noteBitrate(video: 12e6)
        XCTAssertEqual(pace.bitrate, 12_128_000)
        pace.noteSpeed(1e6)
        XCTAssertEqual(pace.averageRate() ?? 0, 1e6, accuracy: 1)
        pace.reset()
        XCTAssertNil(pace.bitrate)
        XCTAssertNil(pace.averageRate())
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
        let loader = MediaLoader(source: source, hosts: MediaHosts(), limits: limits,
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
