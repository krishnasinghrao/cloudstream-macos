import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CloudStream

/// Fixes from the December 2026 adversarial review: artwork through the
/// engine's proxy, gallery clean-up, page artwork, exports that fail or stop
/// cleanly, and imports that survive odd names and deleted boards.
@MainActor
final class ReviewFixesTests: XCTestCase {
    /// Progress an import reported, kept on the test so a task can add to it.
    private var recorded: [Int] = []
    private func film(_ name: String = "Arrival", poster: String? = nil) -> DetailsDto {
        DetailsDto(provider: "P", providerId: "P-id", url: "https://p.invalid/\(name)", name: name, type: "Movie",
                   posterUrl: poster, backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: 2016, durationMinutes: 116,
                   score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ReviewFixes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func addStill(_ store: LibraryStore, _ name: String = "Arrival", at seconds: Double = 61) async throws -> GalleryStillSummary {
        let id = UUID().uuidString
        try store.galleryFiles.prepareFolder(storeName: store.galleryStoreName)
        try GalleryFixture.png(width: 240, height: 100).write(to: store.stillImageURL(id: id))
        return try await store.addGalleryStill(id: id, capture: GalleryCapture(details: film(name), episode: nil, positionSeconds: seconds),
                                               owner: store.captureProfileOperation(), storeName: store.galleryStoreName)
    }

    // MARK: M-1: artwork goes through the engine's proxy

    func testArtworkSessionsUseOnlyTheEnginesLoopbackProxy() throws {
        let settings = WebContentEgressDto(host: "127.0.0.1", port: 50_123, username: "u", password: "p")
        let configuration = try XCTUnwrap(ArtworkEgress.configuration(settings))
        XCTAssertEqual(configuration.proxyConfigurations.count, 1, "every connection goes through the proxy")
        XCTAssertNil(configuration.urlCache)
        XCTAssertEqual(configuration.httpMaximumConnectionsPerHost, BoundedHTTPResource.baseConfiguration().httpMaximumConnectionsPerHost)
        XCTAssertNil(ArtworkEgress.configuration(WebContentEgressDto(host: "10.0.0.1", port: 50_123, username: "u", password: "p")),
                     "a proxy that isn't on this Mac's loopback is refused")
        XCTAssertNil(ArtworkEgress.configuration(WebContentEgressDto(host: "127.0.0.1", port: 0, username: "u", password: "p")))
        XCTAssertNil(ArtworkEgress.configuration(WebContentEgressDto(host: "127.0.0.1", port: 70_000, username: "u", password: "p")))
    }

    func testWithoutTheProxyNothingIsFetchedDirectly() async throws {
        let previous = LocalDestination.testingAllowsLoopback.load(ordering: .relaxed)
        LocalDestination.testingAllowsLoopback.store(false, ordering: .relaxed)
        defer { LocalDestination.testingAllowsLoopback.store(previous, ordering: .relaxed) }
        let egress = ArtworkEgress()
        egress.waitLimit = .milliseconds(30)
        egress.retryInterval = .milliseconds(10)
        var asked = 0
        egress.egressSource = { asked += 1; throw URLError(.cannotConnectToHost) }
        do {
            _ = try await egress.session()
            XCTFail("no proxy, no session")
        } catch {
            XCTAssertEqual(error as? BoundedHTTPResource.Failure, .egressUnavailable)
        }
        XCTAssertGreaterThan(asked, 1, "the engine may still be starting: it asks again before giving up")

        asked = 0
        egress.egressSource = { asked += 1; return WebContentEgressDto(host: "127.0.0.1", port: 50_123, username: "u", password: "p") }
        let first = try await egress.session()
        let second = try await egress.session()
        XCTAssertTrue(first === second, "one session per engine")
        XCTAssertEqual(asked, 1)
        egress.reset()
        let third = try await egress.session()
        XCTAssertFalse(third === first, "a new engine has a new proxy and password")
        XCTAssertEqual(asked, 2)
    }

    func testLocalSpellingsAreStillRefusedBeforeAnyRequest() async {
        let previous = LocalDestination.testingAllowsLoopback.load(ordering: .relaxed)
        LocalDestination.testingAllowsLoopback.store(false, ordering: .relaxed)
        defer { LocalDestination.testingAllowsLoopback.store(previous, ordering: .relaxed) }
        for address in ["http://192.168.1.2/a.jpg", "http://[::1]/a.jpg", "http://printer.local/a.jpg", "http://intranet/a.jpg"] {
            do {
                _ = try await BoundedHTTPResource.load(URLRequest(url: URL(string: address)!), maxBytes: 10)
                XCTFail("\(address) was fetched")
            } catch {
                XCTAssertEqual(error as? BoundedHTTPResource.Failure, .invalidURL, address)
            }
        }
    }

    // MARK: M-2: stills the gallery no longer has are cleaned up

    func testGalleryImagesNoStillPointsToAreRemovedAfterAGracePeriod() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let kept = try await addStill(store)
        let files = store.galleryFiles
        let storeName = store.galleryStoreName
        let orphan = UUID().uuidString
        let fresh = UUID().uuidString
        let png = GalleryFixture.png(width: 10, height: 10)
        try png.write(to: files.imageURL(stillID: orphan, storeName: storeName))
        try png.write(to: files.thumbnailURL(stillID: orphan, storeName: storeName))
        try png.write(to: files.imageURL(stillID: fresh, storeName: storeName))
        let notes = files.folder(storeName: storeName).appendingPathComponent("notes.txt")
        try Data("mine".utf8).write(to: notes)
        let old = Date().addingTimeInterval(-3600)
        for url in [files.imageURL(stillID: orphan, storeName: storeName), files.thumbnailURL(stillID: orphan, storeName: storeName), notes] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }

        let removed = files.prune(storeName: storeName, keeping: [kept.id])
        XCTAssertEqual(removed, 2, "the old orphan's image and card copy")
        let manager = FileManager.default
        XCTAssertFalse(manager.fileExists(atPath: files.imageURL(stillID: orphan, storeName: storeName).path))
        XCTAssertFalse(manager.fileExists(atPath: files.thumbnailURL(stillID: orphan, storeName: storeName).path))
        XCTAssertTrue(manager.fileExists(atPath: files.imageURL(stillID: fresh, storeName: storeName).path),
                      "a frame written moments ago may be about to be filed")
        XCTAssertTrue(manager.fileExists(atPath: files.imageURL(stillID: kept.id, storeName: storeName).path))
        XCTAssertTrue(manager.fileExists(atPath: notes.path), "files that aren't a still's image are left alone")
        XCTAssertEqual(GalleryFiles.stillID(ofFile: "\(orphan).thumb.jpg"), orphan)
        XCTAssertNil(GalleryFiles.stillID(ofFile: "../\(orphan).png"))
        XCTAssertNil(GalleryFiles.stillID(ofFile: "cover.png"))
    }

    // MARK: M-3 and L-10: posters found later reach page cards

    func testAPosterFoundLaterFillsTheTitlesPageCards() throws {
        let store = LibraryStore(inMemory: true)
        let blank = film()
        try store.upsertLibraryEntry(details: blank, watchType: .planToWatch)
        let page = try store.createPage(named: "Film School")
        try store.setPageMembership(pageID: page, details: blank, isMember: true)
        XCTAssertNil(try store.pageEntries(pageID: page).first?.posterURL)

        try store.absorbMetadata(details: film(poster: "https://p.invalid/late.jpg"), itemID: blank.id)
        let entry = try XCTUnwrap(store.pageEntries(pageID: page).first)
        XCTAssertEqual(entry.posterURL, "https://p.invalid/late.jpg", "the page card shows the poster the library card shows")
        XCTAssertEqual(store.displayPosterURL(for: entry), "https://p.invalid/late.jpg")

        let other = film("Solaris")
        try store.upsertLibraryEntry(details: other, watchType: .planToWatch)
        try store.setPageMembership(pageID: page, details: other, isMember: true)
        try store.absorbTMDb(TMDbFacts(tmdbID: 593, releaseDate: nil, runtimeMinutes: nil, imdbID: nil, posterPath: "/s.jpg"),
                             itemID: other.id)
        XCTAssertEqual(try store.pageEntries(pageID: page).first { $0.itemID == other.id }?.posterURL,
                       "https://image.tmdb.org/t/p/w780/s.jpg")
    }

    func testAnEmptyPosterAddressIsCheckedAgainLikeAMissingOne() throws {
        let store = LibraryStore(inMemory: true)
        let empty = film("Stalker", poster: "")
        let weekAgo = Date().addingTimeInterval(-8 * 24 * 60 * 60)
        store.mutationClock = { weekAgo }
        try store.upsertLibraryEntry(details: empty, watchType: .planToWatch)
        try store.absorbMetadata(details: empty, itemID: empty.id)
        store.mutationClock = Date.init
        let candidate = try XCTUnwrap(store.titlesNeedingMetadata(includeTMDb: false).first { $0.id == empty.id })
        XCTAssertTrue(candidate.needsProvider, "an empty poster address is asked for again after a week")
    }

    // MARK: M-4: names full of digits

    func testANameFullOfDigitsIsATitleNotACrash() {
        typealias Name = GalleryTransfer.ScreenshotName
        XCTAssertEqual(GalleryTransfer.parseScreenshotName("Clip 99999999999999999.12.34"), Name(title: "Clip 99999999999999999.12.34"))
        XCTAssertEqual(GalleryTransfer.parseScreenshotName("Clip 9223372036854775807.12.34"), Name(title: "Clip 9223372036854775807.12.34"))
        // A season too long to be one stays in the title, and the time
        // after it still reads as a time.
        XCTAssertEqual(GalleryTransfer.parseScreenshotName("Show S99999999999999999999, E1 1.00"),
                       Name(title: "Show S99999999999999999999, E1", positionSeconds: 60))
        XCTAssertEqual(GalleryTransfer.parseScreenshotName("Long Night 123.04.05"), Name(title: "Long Night", positionSeconds: 443_045))
    }

    // MARK: L-1 and L-5: exports finish whole, or leave nothing

    func testNamesTheFileSystemSeesAsOneGetNumbered() {
        var taken = Set<String>()
        let composed = "Am\u{E9}lie"
        let decomposed = "Ame\u{301}lie"
        XCTAssertEqual(GalleryTransfer.unique(composed, extension: "png", taken: &taken), "Amélie.png")
        XCTAssertEqual(GalleryTransfer.unique(decomposed, extension: "png", taken: &taken), "Ame\u{301}lie 2.png",
                       "é typed two ways is one name on the Mac, and to Swift's strings")
        XCTAssertEqual(GalleryTransfer.unique("AMÉLIE", extension: "png", taken: &taken), "AMÉLIE 3.png")
    }

    func testAFailedOrStoppedExportLeavesNothingBehind() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let first = try await addStill(store)
        let second = try await addStill(store, "Dune")
        let plan = try store.galleryExportPlan(stillIDs: [first.id, second.id])
        let destination = try temporaryFolder()
        let files = store.galleryFiles
        let storeName = store.galleryStoreName

        var reported: [Int] = []
        var checks = 0
        XCTAssertThrowsError(try GalleryTransfer.write(plan, to: destination, imageURL: { files.imageURL(stillID: $0, storeName: storeName) },
                                                       isCancelled: { checks += 1; return checks > 1 },
                                                       progress: { reported.append($0) })) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertEqual(reported, [1], "the first still was handled before the stop")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [], "a stopped export leaves no folder")

        // A copy that fails part-way: the second image can't be read.
        let unreadable = try temporaryFolder().appendingPathComponent("locked.png")
        try GalleryFixture.png(width: 10, height: 10).write(to: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path) }
        XCTAssertThrowsError(try GalleryTransfer.write(plan, to: destination, imageURL: { id in
            id == second.id ? unreadable : files.imageURL(stillID: id, storeName: storeName)
        }))
        let afterFailure = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        XCTAssertTrue(afterFailure.allSatisfy { !$0.hasPrefix(".CloudStream export") }, "the hidden working folder is removed")

        reported = []
        let result = try GalleryTransfer.write(plan, to: destination, imageURL: { files.imageURL(stillID: $0, storeName: storeName) },
                                               progress: { reported.append($0) })
        XCTAssertEqual(reported, [1, 2])
        XCTAssertEqual(result.folder.lastPathComponent, "CloudStream Stills")
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.folder.appendingPathComponent(GalleryTransfer.manifestName).path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: destination.path).contains { $0.hasPrefix(".") })
    }

    func testCancellingAnExportTaskStopsItAndCleansUp() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        var ids: [String] = []
        for index in 0..<3 { ids.append(try await addStill(store, "Film \(index)").id) }
        let destination = try temporaryFolder()
        let chosen = ids
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.exportGalleryStills(chosen, to: destination)
        }
        do {
            _ = try await task.value
            XCTFail("a cancelled export finished")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    // MARK: L-2 and L-5: imports stop cleanly and survive a deleted board

    func testAnImportStoppedPartWayKeepsWhatItAdded() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let source = try temporaryFolder()
        for index in 0..<3 {
            try GalleryFixture.png(width: 120, height: 50).write(to: source.appendingPathComponent("Shot \(index).png"))
        }
        recorded = []
        let task = Task { @MainActor in
            try await store.importGalleryImages([source], onto: nil, owner: store.captureProfileOperation()) { done, _ in
                self.recorded.append(done)
                if done == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let report = try await task.value
        XCTAssertTrue(report.stopped)
        XCTAssertEqual(report.added, 1)
        XCTAssertEqual(report.summary, "Import stopped. Added 1 still.")
        XCTAssertEqual(try store.galleryStills(in: .all).count, 1)
        XCTAssertEqual(recorded, [0, 1])
    }

    func testABoardDeletedDuringAnImportSendsTheRestToUnsorted() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let source = try temporaryFolder()
        for index in 0..<2 {
            try GalleryFixture.png(width: 120, height: 50).write(to: source.appendingPathComponent("Shot \(index).png"))
        }
        let board = try store.createGalleryBoard(named: "Old Screenshots", parentID: nil)
        let report = try await store.importGalleryImages([source], onto: board, owner: store.captureProfileOperation()) { done, _ in
            if done == 1 { try? store.deleteGalleryBoard(id: board) }
        }
        XCTAssertEqual(report.added, 2, "both images are in the gallery")
        XCTAssertTrue(report.boardGone)
        XCTAssertTrue(report.summary.contains("Unsorted"))
        XCTAssertEqual(try store.galleryStills(in: .unsorted).count, 2)
    }

    // MARK: L-6: the manifest is bounded

    func testAnOversizedManifestIsRefused() throws {
        let folder = try temporaryFolder()
        let url = folder.appendingPathComponent(GalleryTransfer.manifestName)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(GalleryTransfer.maxManifestBytes + 1))
        try handle.close()
        XCTAssertThrowsError(try GalleryTransfer.readManifest(in: folder)) {
            XCTAssertEqual($0 as? GalleryTransfer.TransferError, .manifestTooLarge)
        }
        XCTAssertNil(try GalleryTransfer.readManifest(in: try temporaryFolder()), "a folder without one is plain images")
    }

    // MARK: L-7: one pass builds an export plan

    func testTheWholeGalleryPlanMatchesTheScreens() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let a = try await addStill(store, "A")
        let b = try await addStill(store, "B")
        let loose = try await addStill(store, "Loose")
        let lighting = try store.createGalleryBoard(named: "Lighting", parentID: nil)
        let night = try store.createGalleryBoard(named: "Night", parentID: lighting)
        try store.setGalleryMembership(stillID: a.id, boardID: lighting, isMember: true)
        try store.setGalleryMembership(stillID: b.id, boardID: night, isMember: true)
        try store.setGalleryMembership(stillID: a.id, boardID: night, isMember: true)

        let plan = try store.galleryExportPlan(.all)
        XCTAssertEqual(plan.boards.map(\.name), ["Lighting", "Night"])
        XCTAssertEqual(plan.boards.last?.parentID, lighting)
        XCTAssertEqual(plan.folders.map(\.path), [["Lighting"], ["Lighting", "Night"], ["Unsorted"]])
        XCTAssertEqual(plan.folders[1].stills.map(\.id), try store.galleryStills(in: .board(night)).map(\.id),
                       "a board's stills in the order its page shows them")
        XCTAssertEqual(plan.folders[2].stills.map(\.id), [loose.id])
        XCTAssertEqual(Set(plan.memberships[a.id] ?? []), [lighting, night])
        XCTAssertEqual(GalleryTransfer.stillCount(of: plan), 3)
        XCTAssertEqual(try store.galleryExportPlan(.unsorted).folders.first?.stills.map(\.id), [loose.id])
        XCTAssertThrowsError(try store.galleryExportPlan(.board(UUID().uuidString)))
    }

    // MARK: L-8: the gallery redraws on gallery changes only

    func testOnlyGalleryChangesMoveTheGalleryVersion() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let start = store.galleryVersion
        try store.upsertLibraryEntry(details: film("Unrelated"), watchType: .watching)
        XCTAssertEqual(store.galleryVersion, start, "a library change leaves the Gallery alone")
        let still = try await addStill(store)
        XCTAssertGreaterThan(store.galleryVersion, start)
        let afterAdd = store.galleryVersion
        try store.setGalleryTags(["noir"], stillID: still.id)
        XCTAssertGreaterThan(store.galleryVersion, afterAdd)
        let afterTags = store.galleryVersion
        let board = try store.createGalleryBoard(named: "Wides", parentID: nil)
        XCTAssertGreaterThan(store.galleryVersion, afterTags)
        let afterBoard = store.galleryVersion
        try store.setGalleryMembership(stillID: still.id, boardID: board, isMember: true)
        XCTAssertGreaterThan(store.galleryVersion, afterBoard)
        let afterFiling = store.galleryVersion
        try store.deleteGalleryStill(id: still.id)
        XCTAssertGreaterThan(store.galleryVersion, afterFiling)
    }

    func testEachKindOfChangeMovesItsOwnCounter() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        var announced = 0
        store.versionChanged = { announced += 1 }
        func counters() -> [UInt64] { [store.version, store.downloadsVersion, store.galleryVersion] }
        let start = counters()
        try store.upsertDownloadRecord(id: UUID(), title: "Episode", episodeLabel: "S1 E1", provider: "P", episodeData: "d",
                                       destinationPath: "/tmp/episode.mp4", statusRaw: 1)
        XCTAssertEqual(counters(), [start[0], start[1] + 1, start[2]], "a download's step reads no library again")
        XCTAssertEqual(announced, 0)
        try store.createGalleryBoard(named: "Wides", parentID: nil)
        XCTAssertEqual(counters(), [start[0], start[1] + 1, start[2] + 1])
        try store.upsertLibraryEntry(details: film("Unrelated"), watchType: .watching)
        XCTAssertEqual(counters(), [start[0] + 1, start[1] + 1, start[2] + 1])
        XCTAssertEqual(announced, 1, "work without a window hears of it")
    }

    // MARK: L-3: a picked poster's real size

    func testAPickedImageReportsItsRealSize() throws {
        let large = GalleryFixture.png(width: 3000, height: 2000)
        XCTAssertEqual(CustomPosterFiles.pixelSize(of: large), CGSize(width: 3000, height: 2000),
                       "not the 1024-pixel preview's size")
        XCTAssertNil(CustomPosterFiles.pixelSize(of: Data("not an image".utf8)))
        // An upright portrait stored on its side (EXIF orientation 6).
        let context = CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyOrientation: 6] as CFDictionary)
        CGImageDestinationFinalize(destination)
        XCTAssertEqual(CustomPosterFiles.pixelSize(of: data as Data), CGSize(width: 200, height: 300))
    }

    // MARK: L-9: links don't start playback

    func testAContinueLinkOpensTheTitleInsteadOfPlaying() throws {
        XCTAssertEqual(DeepLinkRouter.route(URL(string: "cloudstreamapp://continue")!), .continueWatching)
        let store = LibraryStore.shared
        let details = film("Link Test \(UUID().uuidString.prefix(8))")
        try store.recordProgress(details: details, episode: nil, progressSeconds: 120, totalDurationSeconds: 1000)
        // Finished, it leaves Continue Watching for the other tests.
        defer { try? store.recordProgress(details: details, episode: nil, progressSeconds: 1000, totalDurationSeconds: 1000) }
        let playing = AppState.shared.player.isActive
        let session = WindowSession()
        session.perform(.continueWatching, fromLink: true)
        XCTAssertEqual(session.detailPath.last, .libraryItem(id: details.id, provider: details.provider, providerID: details.providerId,
                                                             url: details.url), "the title's page opens")
        XCTAssertEqual(AppState.shared.player.isActive, playing, "a link never starts playback by itself")
    }
}
