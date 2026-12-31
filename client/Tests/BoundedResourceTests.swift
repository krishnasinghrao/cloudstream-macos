import AppKit
import ImageIO
import SwiftUI
import Synchronization
import XCTest
import zlib
@testable import CloudStream

/// Physical memory footprint of this process, as Activity Monitor reports it.
private func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

/// A reference-backed lock for state shared between concurrent test tasks. A
/// local `Mutex` is noncopyable, and Swift 6.2 rejects capturing one in the
/// `sending` closures of a task group.
private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let mutex: Mutex<Value>
    init(_ initial: Value) { self.mutex = Mutex(initial) }
    func withLock<R: Sendable>(_ body: (inout Value) throws -> R) rethrows -> R {
        try mutex.withLock { try body(&$0) }
    }
}

/// Artwork and subtitle bodies are bounded while they arrive, and
/// image dimensions cannot dictate decode memory.
final class BoundedResourceTests: XCTestCase {
    private var server: RangeHTTPServer!
    private var directory: URL!

    override func setUpWithError() throws {
        server = try RangeHTTPServer()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("bounded-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        server = nil
    }

    private func load(_ path: String, maxBytes: Int = 4096, headers: [String: String] = [:]) async throws -> Data {
        var request = URLRequest(url: URL(string: server.url(path))!)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        return try await BoundedHTTPResource.load(request, maxBytes: maxBytes)
    }

    private func assertFailure(_ expected: BoundedHTTPResource.Failure, _ path: String, maxBytes: Int = 4096,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await load(path, maxBytes: maxBytes)
            XCTFail("expected \(expected)", file: file, line: line)
        } catch { XCTAssertEqual(error as? BoundedHTTPResource.Failure, expected, file: file, line: line) }
    }

    private func gzip(_ data: Data) throws -> Data {
        let deflated = try (data as NSData).compressed(using: .zlib) as Data
        var result = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3]) + deflated
        var crc = data.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))) }.littleEndian
        var size = UInt32(truncatingIfNeeded: data.count).littleEndian
        withUnsafeBytes(of: &crc) { result.append(contentsOf: $0) }
        withUnsafeBytes(of: &size) { result.append(contentsOf: $0) }
        return result
    }

    private func png(width: Int, height: Int) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func testBodyWithinBudgetLoadsAndOversizedDeclaredLengthIsRefusedBeforeTheBody() async throws {
        let body = Data(repeating: 7, count: 4096)
        server.set("/ok", .init(body: body))
        let loaded = try await load("/ok")
        XCTAssertEqual(loaded, body)
        server.set("/declared", .init(body: Data(repeating: 7, count: 4097)))
        await assertFailure(.tooLarge, "/declared")
        server.set("/missing-status", .init(body: body, status: 503))
        await assertFailure(.status(503), "/missing-status")
        await assertFailure(.status(404), "/absent")
    }

    func testUndeclaredSlowAndCompressedBodiesStopAtTheBudget() async throws {
        // No Content-Length: only counting received bytes can stop this.
        server.set("/undeclared", .init(body: Data(repeating: 1, count: 3 * 1_048_576), chunkDelay: 0.01, omitContentLength: true))
        let started = ContinuousClock.now
        await assertFailure(.tooLarge, "/undeclared", maxBytes: 100_000)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "the load is cancelled at the cap, not after the whole body")

        // 4 MiB of zeros arrive as a few KiB; the decoded size is what counts.
        let compressed = try gzip(Data(count: 4 * 1_048_576))
        XCTAssertLessThan(compressed.count, 64 * 1024)
        server.set("/gzip", .init(body: compressed, extraHeaders: ["Content-Encoding": "gzip"]))
        await assertFailure(.tooLarge, "/gzip", maxBytes: 256 * 1024)
        let inflated = try await load("/gzip", maxBytes: 8 * 1_048_576)
        XCTAssertEqual(inflated.count, 4 * 1_048_576)
    }

    func testRedirectsStayOnHTTPAndDropHeadersForAnotherOrigin() async throws {
        // The URL loading system refuses an http-to-file redirect by itself.
        server.set("/local", .init(body: Data(), redirectLocation: "file:///etc/hosts"))
        do { _ = try await load("/local"); XCTFail("a redirect to a local file returned data") }
        catch { XCTAssertNotNil(error as? BoundedHTTPResource.Failure) }
        server.set("/target", .init(body: Data("ok".utf8)))
        // An HTTP target the media policy forbids is refused by this loader.
        server.set("/userinfo", .init(body: Data(), redirectLocation: "http://user:secret@127.0.0.1:\(server.port)/target"))
        await assertFailure(.redirectRejected, "/userinfo")
        XCTAssertFalse(server.requests.contains { $0.hasPrefix("GET /target") }, "the rejected redirect was never requested")
        server.set("/same", .init(body: Data(), redirectLocation: server.url("/target")))
        let loaded = try await load("/same", headers: ["Cookie": "session=1"])
        XCTAssertEqual(loaded, Data("ok".utf8))
        XCTAssertTrue(server.requests.last { $0.hasPrefix("GET /target") }?.contains("Cookie: session=1") ?? false,
                      "the same origin keeps its authorized header")
        // "localhost" is a different origin than 127.0.0.1 for header purposes.
        server.set("/cross", .init(body: Data(), redirectLocation: "http://localhost:\(server.port)/target"))
        _ = try await load("/cross", headers: ["Cookie": "session=1", "X-Token": "t"])
        let crossed = try XCTUnwrap(server.requests.last { $0.hasPrefix("GET /target") })
        XCTAssertFalse(crossed.contains("session=1"))
        XCTAssertFalse(crossed.contains("X-Token"))
    }

    @MainActor
    func testALoadStartedAfterItsProxyWasReplacedFailsInsteadOfCrashing() async throws {
        LocalDestination.testingAllowsLoopback.store(false, ordering: .relaxed)
        defer { LocalDestination.testingAllowsLoopback.store(true, ordering: .relaxed) }
        let egress = ArtworkEgress()
        egress.waitLimit = .seconds(1)
        egress.egressSource = { WebContentEgressDto(host: "127.0.0.1", port: 1, username: "u", password: "p") }
        let session = try await egress.session()
        egress.reset() // the engine restarted while the load waited for its turn
        do {
            _ = try await BoundedHTTPResource.load(URLRequest(url: URL(string: "https://poster.example/a.jpg")!), maxBytes: 4096, session: session)
            XCTFail("the old proxy is gone")
        } catch {
            guard case .transport = error as? BoundedHTTPResource.Failure else { return XCTFail("\(error)") }
        }
    }

    func testNonHTTPRequestsAndCancellationAreRejected() async throws {
        do {
            _ = try await BoundedHTTPResource.load(URLRequest(url: URL(fileURLWithPath: "/etc/hosts")), maxBytes: 10)
            XCTFail("a local file is not a remote resource")
        } catch { XCTAssertEqual(error as? BoundedHTTPResource.Failure, .invalidURL) }
        server.set("/slow", .init(body: Data(repeating: 1, count: 2 * 1_048_576), chunkDelay: 0.05))
        let slow = URLRequest(url: URL(string: server.url("/slow"))!)
        let task = Task { try await BoundedHTTPResource.load(slow, maxBytes: 8 * 1_048_576) }
        try await Task.sleep(for: .milliseconds(120))
        task.cancel()
        do { _ = try await task.value; XCTFail("cancelled load returned data") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        // Cancelled before it began: every one of them still ends.
        for _ in 0..<50 {
            let early = Task { try await BoundedHTTPResource.load(slow, maxBytes: 8 * 1_048_576) }
            early.cancel()
            do { _ = try await early.value; XCTFail("cancelled load returned data") }
            catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        }
    }

    func testDecoderRejectsHugeDimensionsAndDownsamplesLargeArtwork() throws {
        // A few KiB of PNG that would decode to ~400 MB of pixels.
        let bomb = try png(width: 10_000, height: 10_000)
        XCTAssertLessThan(bomb.count, 2 * 1_048_576)
        XCTAssertNil(BoundedImageDecoder.decode(bomb), "over the pixel budget: rejected before allocation")
        let backdrop = try XCTUnwrap(BoundedImageDecoder.decode(try png(width: 5000, height: 2500)))
        XCTAssertEqual(backdrop.pixelWidth, BoundedImageDecoder.maxRenditionDimension)
        XCTAssertEqual(backdrop.pixelHeight, BoundedImageDecoder.maxRenditionDimension / 2)
        let poster = try XCTUnwrap(BoundedImageDecoder.decode(try png(width: 300, height: 450)))
        XCTAssertEqual([poster.pixelWidth, poster.pixelHeight], [300, 450], "ordinary artwork is not rescaled")
        XCTAssertNil(BoundedImageDecoder.decode(Data("<html>not an image</html>".utf8)))
        // Card renditions: a full-size poster is decoded at display size, never upscaled.
        let card = try XCTUnwrap(BoundedImageDecoder.decode(try png(width: 2000, height: 3000),
                                                             maxDimension: ArtworkRendition.thumbnail.maxDimension))
        XCTAssertEqual([card.pixelWidth, card.pixelHeight], [427, 640])
        let small = try XCTUnwrap(BoundedImageDecoder.decode(try png(width: 300, height: 450),
                                                              maxDimension: ArtworkRendition.thumbnail.maxDimension))
        XCTAssertEqual([small.pixelWidth, small.pixelHeight], [300, 450])
    }

    @MainActor
    func testImageCacheBoundsBodiesScopesHeadersAndStillCaches() async throws {
        let cache = ImageCache(directory: directory, maxResponseBytes: 200_000)
        let poster = try png(width: 64, height: 96)
        server.set("/poster.png", .init(body: poster, contentType: "image/png"))
        let first = await cache.image(for: server.url("/poster.png"))
        XCTAssertNotNil(first)
        let before = server.requests.count
        let again = await cache.image(for: server.url("/poster.png"))
        XCTAssertNotNil(again)
        XCTAssertEqual(server.requests.count, before, "memory hit")
        XCTAssertNotNil(cache.synchronousMemoryImage(for: server.url("/poster.png")))
        // A card rendition is its own memory entry, decoded from the same disk file.
        XCTAssertNil(cache.synchronousMemoryImage(for: server.url("/poster.png"), rendition: .thumbnail))
        let thumbnail = await cache.image(for: server.url("/poster.png"), rendition: .thumbnail)
        XCTAssertNotNil(thumbnail)
        XCTAssertEqual(server.requests.count, before, "disk hit")
        XCTAssertNotNil(cache.synchronousMemoryImage(for: server.url("/poster.png"), rendition: .thumbnail))

        // Oversized, mislabelled and unavailable artwork are simply absent.
        server.set("/huge.png", .init(body: Data(repeating: 0, count: 300_000), contentType: "image/png"))
        let huge = await cache.image(for: server.url("/huge.png"))
        XCTAssertNil(huge)
        server.set("/page", .init(body: poster, contentType: "text/html"))
        let page = await cache.image(for: server.url("/page"))
        XCTAssertNil(page)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.filter { $0.hasSuffix(".img") }.count, 1, "rejected bodies are not written to the disk cache")

        // The same URL under different credentials is a different entry.
        server.set("/private.png", .init(body: poster, contentType: "image/png", requiredHeader: "Cookie: user=a"))
        let allowed = await cache.image(for: server.url("/private.png"), headers: ["Cookie": "user=a"])
        XCTAssertNotNil(allowed)
        let other = await cache.image(for: server.url("/private.png"), headers: ["Cookie": "user=b"])
        XCTAssertNil(other, "another credential does not receive the cached artwork")
        XCTAssertNil(cache.synchronousMemoryImage(for: server.url("/private.png")))
        XCTAssertNotEqual(ImageCache.cacheKey(for: "u", headers: ["Cookie": "a"]), ImageCache.cacheKey(for: "u", headers: ["Cookie": "b"]))
        XCTAssertEqual(ImageCache.cacheKey(for: "u", headers: nil), "u")

        // Concurrent requests for one key share a single load.
        server.set("/shared.png", .init(body: poster, contentType: "image/png", chunkDelay: 0.05))
        let shared = server.url("/shared.png")
        async let one = cache.image(for: shared)
        async let two = cache.image(for: shared)
        let pair = await [one, two]
        XCTAssertEqual(pair.compactMap { $0 }.count, 2)
        XCTAssertEqual(server.requests.filter { $0.hasPrefix("GET /shared.png") }.count, 1)

        cache.clearAll()
        XCTAssertNil(cache.synchronousMemoryImage(for: server.url("/poster.png")))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    /// A card is served from its own small file after a relaunch,
    /// without the original or the network; the original serves full size.
    @MainActor
    func testACachedThumbnailServesWithoutTheOriginal() async throws {
        let cache = ImageCache(directory: directory)
        server.set("/large.png", .init(body: try png(width: 1600, height: 2400), contentType: "image/png"))
        let url = server.url("/large.png")
        let loaded = await cache.image(for: url, rendition: .thumbnail)
        let card = try XCTUnwrap(loaded)
        XCTAssertEqual(pixelsHigh(card), 640)
        await cache.flushGeometryMetadata()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let original = try XCTUnwrap(files.first { $0.pathExtension == "img" })
        let thumbnail = try XCTUnwrap(files.first { $0.pathExtension == "thumb" })
        XCTAssertEqual(original.deletingPathExtension().lastPathComponent, thumbnail.deletingPathExtension().lastPathComponent)

        try FileManager.default.removeItem(at: original)
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: thumbnail.path)
        let requests = server.requests.count
        let relaunched = ImageCache(directory: directory)
        let reloaded = await relaunched.image(for: url, rendition: .thumbnail)
        let served = try XCTUnwrap(reloaded)
        XCTAssertEqual(pixelsHigh(served), 640)
        XCTAssertEqual(server.requests.count, requests, "served from the thumbnail file alone")
        let used = try FileManager.default.attributesOfItem(atPath: thumbnail.path)[.modificationDate] as? Date
        XCTAssertGreaterThan(used ?? .distantPast, Date().addingTimeInterval(-60), "a served thumbnail counts as recently used")

        // Full size never comes from the thumbnail.
        let fullSize = await relaunched.image(for: url, rendition: .full)
        let full = try XCTUnwrap(fullSize)
        XCTAssertEqual(pixelsHigh(full), 2400)
        XCTAssertEqual(server.requests.count, requests + 1)

        // Artwork that is already card-sized gets no second file.
        server.set("/small.png", .init(body: try png(width: 64, height: 96), contentType: "image/png"))
        _ = await relaunched.image(for: server.url("/small.png"), rendition: .thumbnail)
        let thumbnails = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".thumb") }
        XCTAssertEqual(thumbnails.count, 1)

        relaunched.clearAll()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    /// Originals and thumbnails share one limit, least recently used first.
    func testDiskCacheKeepsItsLimitLeastRecentlyUsedFirst() throws {
        XCTAssertEqual(ImageCache.defaultMaxDiskBytes, 1_000_000_000)
        let now = Date()
        for (name, hoursAgo) in [("a.img", 3.0), ("b.thumb", 2.0), ("c.img", 1.0)] {
            let file = directory.appendingPathComponent(name)
            try Data(repeating: 1, count: 400).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600 * hoursAgo)], ofItemAtPath: file.path)
        }
        try Data(repeating: 1, count: 4000).write(to: directory.appendingPathComponent("artwork-layout.json"))
        let names = { try FileManager.default.contentsOfDirectory(atPath: self.directory.path).sorted() }

        ImageCache.pruneDisk(at: directory, limit: 1200)
        XCTAssertEqual(try names(), ["a.img", "artwork-layout.json", "b.thumb", "c.img"], "within the limit nothing is removed")
        ImageCache.pruneDisk(at: directory, limit: 900)
        XCTAssertEqual(try names(), ["artwork-layout.json", "b.thumb", "c.img"])
        ImageCache.pruneDisk(at: directory, limit: 400)
        XCTAssertEqual(try names(), ["artwork-layout.json", "c.img"])
    }

    /// Bigger poster cards decode a larger copy of the same file, and show
    /// the copy already in memory until it is ready.
    @MainActor
    func testBiggerCardsDecodeALargerCopyAndKeepThePictureMeanwhile() async throws {
        server.set("/tall.png", .init(body: try png(width: 1000, height: 1500), contentType: "image/png"))
        let cache = ImageCache(directory: directory)
        let url = server.url("/tall.png")
        let small = try XCTUnwrap(ArtworkRequest(url: url, rendition: .card(scale: 1)))
        let large = try XCTUnwrap(ArtworkRequest(url: url, rendition: .card(scale: 1.6)))
        XCTAssertNotEqual(small, large)
        XCTAssertNil(cache.standIn(for: large))

        _ = await cache.image(for: url, rendition: small.rendition)
        XCTAssertEqual(cache.standIn(for: large)?.geometry.height, 640, "the standard card's picture stands in")
        XCTAssertNil(cache.standIn(for: small), "nothing else is in memory yet")
        let decoded = await cache.image(for: url, rendition: large.rendition)
        XCTAssertEqual(try XCTUnwrap(decoded).size.height, 1024)
        XCTAssertEqual(cache.standIn(for: small)?.geometry.height, 1024)
        XCTAssertEqual(server.requests.filter { $0.hasPrefix("GET /tall.png") }.count, 1, "the larger copy comes from the disk cache")
    }

    /// A shelf's next cards are loaded ahead into memory, the way the cards ask for them.
    @MainActor
    func testPrefetchLoadsAShelfAheadAndNeverTwice() async throws {
        let cache = ImageCache(directory: directory)
        let names = ["a", "b", "c"]
        for name in names {
            server.set("/ahead-\(name).png", .init(body: try png(width: 40, height: 60), contentType: "image/png"))
        }
        let requests = names.compactMap { ArtworkRequest(url: server.url("/ahead-\($0).png")) }
        await cache.prefetch(requests)
        for request in requests {
            XCTAssertNotNil(cache.synchronousMemoryImage(for: request.url, headers: request.headers, rendition: request.rendition),
                            "a card shows it in its first frame")
        }
        let loaded = server.requests.count
        await cache.prefetch(requests)
        XCTAssertEqual(server.requests.count, loaded, "artwork already in memory is not loaded again")
    }

    /// The page's hero and title logo never wait for a turn behind cards,
    /// even when every card turn is held by a slow host.
    @MainActor
    func testUrgentArtworkDoesNotWaitBehindSlowCards() async throws {
        let cache = ImageCache(directory: directory)
        let slow = Data(repeating: 7, count: 4 * 65_536)
        for index in 0..<ImageCache.maxConcurrentLoads {
            server.set("/slow-\(index).png", .init(body: slow, contentType: "image/png", chunkDelay: 1.5))
        }
        server.set("/logo.png", .init(body: try png(width: 120, height: 40), contentType: "image/png"))
        let cards = (0..<ImageCache.maxConcurrentLoads).map { index in
            Task { await cache.image(for: server.url("/slow-\(index).png"), rendition: .thumbnail) }
        }
        try await Task.sleep(for: .milliseconds(300))
        let started = ContinuousClock.now
        let logo = await cache.image(for: server.url("/logo.png"), rendition: .thumbnail, urgent: true)
        XCTAssertNotNil(logo)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3), "the cards' slow hosts held every ordinary turn")
        for card in cards { _ = await card.value }
    }

    /// Cards scrolled past before their turn load nothing; one that somebody
    /// still waits for comes.
    @MainActor
    func testACardThatLeftBeforeItsTurnIsNotLoaded() async throws {
        let cache = ImageCache(directory: directory)
        for index in 0..<ImageCache.maxConcurrentLoads {
            server.set("/held-\(index).png", .init(body: Data(repeating: 7, count: 3 * 65_536), contentType: "image/png", chunkDelay: 0.5))
        }
        let holding = (0..<ImageCache.maxConcurrentLoads).map { index in
            Task { await cache.image(for: server.url("/held-\(index).png"), rendition: .thumbnail) }
        }
        // All turns are taken, though a session opens only six connections to one host.
        try await requested("/held-", times: 6)
        for name in ["wanted"] + (0..<10).map({ "gone-\($0)" }) {
            server.set("/\(name).png", .init(body: try png(width: 40, height: 60), contentType: "image/png"))
        }
        let gone = (0..<10).map { index in Task { await cache.image(for: server.url("/gone-\(index).png"), rendition: .thumbnail) } }
        let wanted = server.url("/wanted.png")
        let leaving = Task { await cache.image(for: wanted, rendition: .thumbnail) }
        let staying = Task { await cache.image(for: wanted, rendition: .thumbnail) }
        try await Task.sleep(for: .milliseconds(100))
        (gone + [leaving]).forEach { $0.cancel() }
        for task in gone { _ = await task.value }
        let image = await staying.value
        XCTAssertNotNil(image)
        for task in holding { _ = await task.value }
        XCTAssertFalse(server.requests.contains { $0.hasPrefix("GET /gone-") })
        XCTAssertEqual(server.requests.filter { $0.hasPrefix("GET /wanted.png") }.count, 1)
        // Back in view, a card that left is loaded after all.
        let back = await cache.image(for: server.url("/gone-0.png"), rendition: .thumbnail)
        XCTAssertNotNil(back)
    }

    @MainActor
    private func requested(_ prefix: String, times: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while server.requests.filter({ $0.hasPrefix("GET \(prefix)") }).count < times, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    func testAnAddressThatJustFailedIsNotAskedAgainUntilThereIsAReason() async throws {
        let cache = ImageCache(directory: directory)
        let url = server.url("/dead.png")
        let first = await cache.image(for: url, rendition: .thumbnail)
        XCTAssertNil(first)
        server.set("/dead.png", .init(body: try png(width: 40, height: 60), contentType: "image/png"))
        let asked = server.requests.count
        let again = await cache.image(for: url, rendition: .thumbnail)
        XCTAssertNil(again)
        XCTAssertEqual(server.requests.count, asked)
        cache.forgetFailures()
        let later = await cache.image(for: url, rendition: .thumbnail)
        XCTAssertNotNil(later)
    }

    func testTheNewestWaitingCallerGoesFirstWhereAsked() async {
        let limiter = AsyncLimiter(limit: 1, newestFirst: true)
        let order = Locked<[Int]>([])
        let first = Task { try? await limiter.run { try? await Task.sleep(for: .milliseconds(300)) } }
        try? await Task.sleep(for: .milliseconds(50))
        var waiting: [Task<Void?, Never>] = []
        for index in 0..<3 {
            waiting.append(Task { try? await limiter.run { order.withLock { $0.append(index) } } })
            try? await Task.sleep(for: .milliseconds(20))
        }
        _ = await first.value
        for task in waiting { _ = await task.value }
        XCTAssertEqual(order.withLock { $0 }, [2, 1, 0])
    }

    /// Settings ▸ Storage changes the artwork limit at once and remembers it.
    @MainActor
    func testANewArtworkLimitPrunesAtOnceAndIsRemembered() async throws {
        let cache = ImageCache(directory: directory, maxDiskBytes: 10_000)
        let now = Date()
        for (name, hoursAgo) in [("a.img", 2.0), ("b.thumb", 1.0)] {
            let file = directory.appendingPathComponent(name)
            try Data(repeating: 1, count: 600).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600 * hoursAgo)], ofItemAtPath: file.path)
        }
        await cache.setMaxDiskBytes(800)
        XCTAssertEqual(cache.maxDiskBytes, 800)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("a.img").path), "least recently used first")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("b.thumb").path))

        XCTAssertEqual(ImageCache.diskLimitOptions, [500_000_000, 1_000_000_000, 2_000_000_000, 5_000_000_000])
        let suite = try XCTUnwrap(AppEnvironment.scratchDefaults("cs-artwork-limit-\(UUID().uuidString)"))
        XCTAssertEqual(UserPreferences(defaults: suite).artworkCacheLimitBytes, ImageCache.defaultMaxDiskBytes)
        let preferences = UserPreferences(defaults: suite)
        preferences.artworkCacheLimitBytes = 2_000_000_000
        XCTAssertEqual(UserPreferences(defaults: suite).artworkCacheLimitBytes, 2_000_000_000)
        suite.set(Int64(3_000_000_000), forKey: "artworkCacheLimitBytes")
        XCTAssertEqual(UserPreferences(defaults: suite).artworkCacheLimitBytes, ImageCache.defaultMaxDiskBytes, "only an offered limit is used")
    }

    /// The Storage pane lists downloads and every profile's library, read-only.
    func testStorageSizesCountDownloadsAndLibraryStoresOnly() throws {
        let video = directory.appendingPathComponent("Episode 1.mp4")
        try Data(repeating: 1, count: 1_000).write(to: video)
        try Data(repeating: 1, count: 100).write(to: DownloadPolicy.partURL(for: video))
        try Data(repeating: 1, count: 5_000).write(to: directory.appendingPathComponent("Unrelated.mov"))
        XCTAssertEqual(AppCaches.downloadFilesBytes(for: [video, directory.appendingPathComponent("Missing.mp4")]), 1_100)

        let support = directory.appendingPathComponent("support", isDirectory: true)
        let hidden = support.appendingPathComponent(".CloudStreamMac_SUPPORT", isDirectory: true)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        for (name, bytes) in [("CloudStreamMac.store", 300), ("CloudStreamMac.store-wal", 20),
                              ("CloudStreamMac-Profile-00000000-0000-0000-0000-000000000001.store", 40),
                              (".CloudStreamMac_SUPPORT/blob", 5), ("Other.store", 7_000), ("CloudStream", 9_000)] {
            try Data(repeating: 1, count: bytes).write(to: support.appendingPathComponent(name))
        }
        XCTAssertEqual(AppCaches.libraryStoreBytes(in: support), 365)
    }

    /// The decoded image's own pixels: an `NSImage(cgImage:)` representation
    /// reports pixels at the screen's backing scale on a Retina Mac.
    private func pixelsHigh(_ image: NSImage) -> Int? {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil)?.height
    }

    /// A decoded poster costs its own pixels, not the screen's
    /// backing scale (on Retina the representation reports twice each side).
    func testDecodedCostCountsTheImagesOwnPixels() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 150, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let decoded = try XCTUnwrap(context.makeImage())
        let image = NSImage(cgImage: decoded, size: NSSize(width: 100, height: 150))
        XCTAssertEqual(ImageMemoryBox.decodedCost(of: image), 100 * 150 * 4)
        // An image with no pixels yet is costed by its size.
        XCTAssertEqual(ImageMemoryBox.decodedCost(of: NSImage(size: NSSize(width: 20, height: 10))), 20 * 10 * 4)
    }

    /// The background keeps 128 MB of artwork (64 MB on a Mac
    /// with 8 GB, which keeps half); memory pressure trims to 48 MB, oldest
    /// first.
    @MainActor
    func testDeactivationKeepsHalfAndMemoryPressureTrimsTo48MB() {
        XCTAssertEqual(ImageCache.memoryBudget(physicalMemory: 8 << 30), 128 << 20)
        let cache = ImageCache(directory: directory, memoryBudget: ImageCache.memoryBudget(physicalMemory: 16 << 30))
        let megabyte = 1_048_576
        // 16 MB of decoded pixels each, counted without allocating them.
        for index in 0..<16 {
            cache.memory.set(NSImage(size: NSSize(width: 2048, height: 2048)), forKey: "art-\(index)")
        }
        XCTAssertEqual(cache.memory.totalCost, 256 * megabyte)

        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        XCTAssertEqual(cache.memory.totalCost, 128 * megabyte)
        XCTAssertNil(cache.memory.object(forKey: "art-7"))
        XCTAssertNotNil(cache.memory.object(forKey: "art-15"))

        cache.trimForMemoryPressure()
        XCTAssertEqual(cache.memory.totalCost, 48 * megabyte)
        XCTAssertNil(cache.memory.object(forKey: "art-12"))
        XCTAssertNotNil(cache.memory.object(forKey: "art-15"))
    }

    @MainActor
    func testGeometryIndexSurvivesRelaunchWithoutImagesOrExtraNetworkRequests() async throws {
        let cache = ImageCache(directory: directory)
        server.set("/remember.png", .init(body: try png(width: 640, height: 360), contentType: "image/png"))
        let url = server.url("/remember.png")
        let headers = ["Cookie": "private-credential"]
        _ = await cache.image(for: url, headers: headers, rendition: .thumbnail)
        await cache.flushGeometryMetadata()
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where file.pathExtension == "img" {
            try FileManager.default.removeItem(at: file)
        }
        let text = try String(contentsOf: directory.appendingPathComponent("artwork-layout.json"), encoding: .utf8)
        XCTAssertFalse(text.contains(url))
        XCTAssertFalse(text.contains("private-credential"))
        let restored = ImageCache(directory: directory)
        let requests = server.requests.count
        await restored.prepareGeometryIndex()
        let request = try XCTUnwrap(ArtworkRequest(url: url, headers: headers))
        XCTAssertEqual(restored.geometry(for: request)?.aspectRatio, 16 / 9)
        XCTAssertNil(restored.geometry(for: try XCTUnwrap(ArtworkRequest(url: url))))
        XCTAssertEqual(server.requests.count, requests)
        restored.clearAll()
        XCTAssertNil(restored.geometry(for: request))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testArtworkClassificationUsesOrientationCorrectDimensions() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png(width: 200, height: 400)))
        let buffer = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(buffer, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(bitmap.cgImage), [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let decoded = try XCTUnwrap(BoundedImageDecoder.decode(buffer as Data))
        let geometry = try XCTUnwrap(ArtworkGeometry(image: decoded.image))
        XCTAssertEqual(geometry.width, 400)
        XCTAssertEqual(geometry.height, 200)
        XCTAssertTrue(geometry.isLandscape)
    }

    @MainActor
    func testArtworkFailureCanBeRetriedAndResetForAnEmptyRequest() async throws {
        let cache = ImageCache(directory: directory)
        let loader = ArtworkLoader()
        let request = try XCTUnwrap(ArtworkRequest(url: server.url("/retry.png")))
        server.set("/retry.png", .init(body: Data("not an image".utf8), contentType: "image/png"))
        await loader.load(request, cache: cache)
        if case .failure = loader.phase(for: request, cache: cache) {} else { XCTFail("expected failed artwork") }
        server.set("/retry.png", .init(body: try png(width: 640, height: 360), contentType: "image/png"))
        await loader.load(request, cache: cache, force: true)
        XCTAssertNotNil(loader.phase(for: request, cache: cache).asset)
        await loader.load(nil, cache: cache)
        if case .empty = loader.phase(for: nil, cache: cache) {} else { XCTFail("an empty request reused old artwork") }
    }

    @MainActor
    func testArtworkLoadersFenceOldRequestsAndScopeCredentialsAndRenditions() async throws {
        let cache = ImageCache(directory: directory)
        let loader = ArtworkLoader()
        let landscape = try png(width: 640, height: 360)
        server.set("/private-art.png", .init(body: landscape, contentType: "image/png", requiredHeader: "Cookie: user=a"))
        let allowed = try XCTUnwrap(ArtworkRequest(url: server.url("/private-art.png"), headers: ["Cookie": "user=a"]))
        let denied = try XCTUnwrap(ArtworkRequest(url: allowed.url, headers: ["Cookie": "user=b"]))
        await loader.load(allowed, cache: cache)
        XCTAssertEqual(loader.phase(for: allowed, cache: cache).asset?.geometry.aspectRatio, 16 / 9)
        XCTAssertNil(loader.phase(for: denied, cache: cache).asset, "credentials change before the replacement task runs")
        await loader.load(denied, cache: cache)
        if case .failure = loader.phase(for: denied, cache: cache) {} else { XCTFail("failed image must have a terminal phase") }
        XCTAssertNil(cache.geometry(for: denied), "geometry is credential-scoped too")
        let full = ArtworkRequest(url: allowed.url, headers: allowed.headers, rendition: .full)
        XCTAssertNil(loader.phase(for: full, cache: cache).asset, "a thumbnail cannot masquerade as a full rendition")
        XCTAssertEqual(cache.geometry(for: try XCTUnwrap(full))?.aspectRatio, 16 / 9,
                       "…but its shape answers for the full rendition, so the details hero lays out landscape on frame zero")

        // The first request finishes after its replacement. Clearing the shared
        // cache proves that the loader retained the new result, not the old one.
        server.set("/old.png", .init(body: landscape + Data(count: 262_144), contentType: "image/png", chunkDelay: 0.05))
        server.set("/new.png", .init(body: try png(width: 200, height: 300), contentType: "image/png"))
        let old = try XCTUnwrap(ArtworkRequest(url: server.url("/old.png")))
        let new = try XCTUnwrap(ArtworkRequest(url: server.url("/new.png")))
        let pending = Task { await loader.load(old, cache: cache) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !server.requests.contains(where: { $0.hasPrefix("GET /old.png") }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(server.requests.contains(where: { $0.hasPrefix("GET /old.png") }))
        await loader.load(new, cache: cache)
        await pending.value
        cache.clearAll()
        XCTAssertEqual(loader.phase(for: new, cache: cache).asset?.geometry.aspectRatio ?? 0, 2 / 3, accuracy: 0.001)
        XCTAssertNil(loader.phase(for: old, cache: cache).asset)

        // Out of sight, only the cache decides how long the picture is kept.
        loader.release()
        if case .loading = loader.phase(for: new, cache: cache) {} else { XCTFail("a card out of sight still holds its picture") }
    }

    @MainActor
    func testCancellingACardDoesNotCancelAnotherSubscriberOrPublishFailure() async throws {
        let cache = ImageCache(directory: directory)
        let first = ArtworkLoader()
        let second = ArtworkLoader()
        server.set("/subscribers.png", .init(body: try png(width: 640, height: 360) + Data(count: 262_144),
                                             contentType: "image/png", chunkDelay: 0.05))
        let request = try XCTUnwrap(ArtworkRequest(url: server.url("/subscribers.png")))
        let cancelled = Task { await first.load(request, cache: cache) }
        let survivor = Task { await second.load(request, cache: cache) }
        cancelled.cancel()
        await cancelled.value
        await survivor.value
        XCTAssertNotNil(second.phase(for: request, cache: cache).asset)
        XCTAssertEqual(server.requests.filter { $0.hasPrefix("GET /subscribers.png") }.count, 1)
        cache.clearAll()
        if case .loading = first.phase(for: request, cache: cache) {} else { XCTFail("cancelled subscriber published a result") }
        XCTAssertNotNil(second.phase(for: request, cache: cache).asset)
    }

    @MainActor
    func testRenderedCardsPreserveThumbnailEdgesAndAdaptShelfAndGridGeometry() async throws {
        let cache = ImageCache(directory: directory)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 360,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        for y in 0..<360 {
            for x in 0..<640 {
                let offset = y * bitmap.bytesPerRow + x * 3
                bytes[offset] = x < 160 ? 255 : 0
                bytes[offset + 1] = x >= 160 && x < 480 ? 255 : 0
                bytes[offset + 2] = x >= 480 ? 255 : 0
            }
        }
        server.set("/edges.png", .init(body: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), contentType: "image/png"))
        server.set("/portrait.png", .init(body: try png(width: 200, height: 300), contentType: "image/png"))
        let landscapeURL = server.url("/edges.png")
        let portraitURL = server.url("/portrait.png")
        _ = await cache.image(for: landscapeURL, rendition: .thumbnail)
        _ = await cache.image(for: portraitURL, rendition: .thumbnail)
        let landscape = PosterCard(title: "Landscape", subtitle: "Video", posterURL: landscapeURL,
                                   progressFraction: 0.4, highlightBadge: "NEW", isSelected: true, layout: .shelf(posterWidth: 168), imageCache: cache)
        let portrait = PosterCard(title: "Portrait", subtitle: "Movie", posterURL: portraitURL,
                                  layout: .shelf(posterWidth: 168), imageCache: cache)
        let wide = try renderArtwork(landscape)
        let tall = try renderArtwork(portrait)
        XCTAssertGreaterThan(wide.pixelsWide, tall.pixelsWide)
        // Row-height parity: a 16:9 card in a shelf is exactly as tall as its
        // 2:3 neighbours, so mixed rows line up.
        XCTAssertEqual(wide.pixelsHigh, tall.pixelsHigh, "landscape and portrait shelf cards share one row height")
        let mixed = try renderArtwork(HStack(alignment: .top, spacing: 16) { landscape; portrait })
        // Neither selection nor progress may grow the landscape card past the row.
        XCTAssertEqual(mixed.pixelsHigh, tall.pixelsHigh, "badges/progress must not stretch the landscape card")
        let left = try XCTUnwrap(wide.colorAt(x: 16, y: 40)?.usingColorSpace(.deviceRGB))
        let right = try XCTUnwrap(wide.colorAt(x: wide.pixelsWide - 17, y: 40)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(left.redComponent, 0.8, "left thumbnail text/subjects must survive")
        XCTAssertGreaterThan(right.blueComponent, 0.8, "right thumbnail text/subjects must survive")
        let grid = try renderArtwork(PosterCard(title: "Grid", subtitle: nil, posterURL: landscapeURL,
                                                imageCache: cache).frame(width: 180))
        XCTAssertEqual(grid.pixelsWide, 180)
        XCTAssertLessThan(grid.pixelsHigh, 150, "the grid must use landscape geometry, not a portrait slot")
        let requests = server.requests.count
        _ = try renderArtwork(landscape)
        XCTAssertEqual(server.requests.count, requests, "rendering does not request metadata over the network")
    }

    @MainActor
    private func renderArtwork(_ view: some View) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, .dark))
        renderer.scale = 1
        return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
    }

    /// Peak process memory while many large backdrops load at once (plan N01
    /// acceptance). A measurement with a ceiling derived from the design:
    /// the memory cache's cost limit plus what the in-flight loads may hold.
    @MainActor
    func testPeakMemoryUnderSimultaneousLargeArtworkLoads() async throws {
        guard ProcessInfo.processInfo.environment["CS_LARGE_LIBRARY_TESTS"] == "1" else {
            throw XCTSkip("Set CS_LARGE_LIBRARY_TESTS=1 to run memory measurements")
        }
        // A 4000x3000 photo-like JPEG: noise, so it neither compresses to nothing nor decodes cheaply.
        let (width, height) = (4000, 3000)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let pixels = try XCTUnwrap(bitmap.bitmapData)
        var seed: UInt32 = 12345
        for index in 0..<(bitmap.bytesPerRow * height) {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            pixels[index] = UInt8(truncatingIfNeeded: (seed >> 24) / 4 + UInt32(index % 191))
        }
        let body = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.85]))
        let loads = 24
        for index in 0..<loads { server.set("/backdrop-\(index).jpg", .init(body: body, contentType: "image/jpeg")) }

        let cache = ImageCache(directory: directory)
        let baseline = footprint()
        let peak = Mutex(baseline)
        let sampling = Mutex(true)
        let sampler = Thread {
            while sampling.withLock({ $0 }) {
                let now = footprint()
                peak.withLock { $0 = max($0, now) }
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
        sampler.start()
        let started = ContinuousClock.now
        let loaded = await withTaskGroup(of: Bool.self) { group in
            let addresses = (0..<loads).map { server.url("/backdrop-\($0).jpg") }
            for address in addresses { group.addTask { await cache.image(for: address) != nil } }
            var succeeded = 0
            for await success in group where success { succeeded += 1 }
            return succeeded
        }
        let elapsed = ContinuousClock.now - started
        sampling.withLock { $0 = false }
        while !sampler.isFinished { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(loaded, loads)

        let megabyte = 1_048_576.0
        let peakDelta = Double(peak.withLock { $0 } - baseline) / megabyte
        let settled = Double(footprint() - baseline) / megabyte
        let rendition = 2560.0 * 1920.0 * 4 / megabyte
        print(String(format: "IMAGE-MEMORY %d x %dx%d JPEG (%.1f MB each): peak +%.0f MB, settled +%.0f MB, %.2f s; one rendition %.1f MB",
                     loads, width, height, Double(body.count) / megabyte, peakDelta, settled, Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18, rendition))
        // Ceiling: everything the cache may retain, the decode budget, and
        // for each concurrent load its response body (once in the transport,
        // once delivered) and its finished rendition.
        let decoding = Double(ImageCache.maxConcurrentDecodePixels * 4) / megabyte
        let inFlight = Double(ImageCache.maxConcurrentLoads) * (2 * Double(body.count) / megabyte + rendition)
        XCTAssertLessThan(peakDelta, 256 + decoding + inFlight)
        cache.clearAll()
    }

    func testLimiterNeverExceedsItsLimitAndServesEveryCaller() async {
        let limiter = AsyncLimiter(limit: 3)
        let finished = await withTaskGroup(of: Int.self) { group -> Int in
            for index in 0..<24 {
                group.addTask {
                    (try? await limiter.run { try? await Task.sleep(for: .milliseconds(5)); return index }) ?? -1
                }
            }
            return await group.reduce(0) { count, _ in count + 1 }
        }
        XCTAssertEqual(finished, 24)
        let peak = await limiter.peak
        XCTAssertEqual(peak, 3)
    }

    func testWeightedLimiterKeepsTotalCostWithinTheLimitAndRunsAnOversizedJobAlone() async {
        let limiter = AsyncLimiter(limit: 10)
        let running = Locked(0), worst = Locked(0)
        let finished = await withTaskGroup(of: Int.self) { group -> Int in
            // Costs 1...7 repeated, plus two jobs larger than the whole limit.
            for cost in (0..<28).map({ $0 % 7 + 1 }) + [25, 400] {
                group.addTask {
                    (try? await limiter.run(cost: cost) {
                        let effective = min(cost, 10)
                        let now = running.withLock { $0 += effective; return $0 }
                        worst.withLock { $0 = max($0, now) }
                        try? await Task.sleep(for: .milliseconds(3))
                        running.withLock { $0 -= effective }
                        return cost
                    }) ?? -1
                }
            }
            return await group.reduce(0) { count, _ in count + 1 }
        }
        XCTAssertEqual(finished, 30, "every job ran, including the oversized ones")
        XCTAssertLessThanOrEqual(worst.withLock { $0 }, 10)
        let peak = await limiter.peak
        XCTAssertLessThanOrEqual(peak, 10)
        XCTAssertGreaterThan(peak, 7, "small jobs do run together")
    }

    func testSubtitleSidecarsRespectTheirBudgetWhileReceiving() async throws {
        let video = directory.appendingPathComponent("Video.mp4")
        try Data("video".utf8).write(to: video)
        server.set("/small.vtt", .init(body: Data("WEBVTT\n".utf8), contentType: "text/vtt"))
        server.set("/big.vtt", .init(body: Data(repeating: 0x20, count: 2 * 1_048_576), chunkDelay: 0.01, omitContentLength: true))
        func subtitle(_ path: String, _ language: String) -> SubtitleDto {
            SubtitleDto(url: server.url(path), language: language, label: nil, mimeType: nil)
        }
        await DownloadService.downloadSubtitles([subtitle("/big.vtt", "Big"), subtitle("/small.vtt", "English")],
                                                for: video, maxBytes: 64 * 1024)
        let saved = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0 != "Video.mp4" }.sorted()
        XCTAssertEqual(saved.count, 1, "the oversized sidecar is skipped; the valid one is still saved: \(saved)")
        XCTAssertTrue(saved[0].hasPrefix("Video.English."))
    }
}
