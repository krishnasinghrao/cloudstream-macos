import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CloudStream

/// Small PNGs standing in for frames the engine writes.
enum GalleryFixture {
    static func png(width: Int, height: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// A white bar across the middle half of a see-through ground, as title
    /// logos are drawn.
    static func logo(width: Int, height: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: height / 4, width: width, height: height / 2))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// A frame inside black bars: `top`/`bottom`/`side` pixels of black, and
    /// the picture between them orange on the left, teal on the right.
    static func letterboxed(width: Int, height: Int, top: Int, bottom: Int, side: Int = 0) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Core Graphics counts rows from the bottom.
        let picture = CGRect(x: side, y: bottom, width: width - 2 * side, height: height - top - bottom)
        let (left, right) = picture.divided(atDistance: picture.width / 2, from: .minXEdge)
        context.setFillColor(CGColor(red: 1, green: 0.5, blue: 0, alpha: 1))
        context.fill(left)
        context.setFillColor(CGColor(red: 0, green: 0.6, blue: 0.8, alpha: 1))
        context.fill(right)
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// A luma buffer: black, with `picture` filled at `level`.
    static func luma(width: Int, height: Int, picture: StillAnalysis.Crop?, level: UInt8 = 120) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height)
        if let picture {
            for y in picture.y..<(picture.y + picture.height) {
                for x in picture.x..<(picture.x + picture.width) { pixels[y * width + x] = level }
            }
        }
        return pixels
    }
}

/// ADR-0024: stills saved from the player, filed on boards inside boards.
@MainActor
final class GalleryTests: XCTestCase {
    private func film(_ name: String = "Arrival", type: String = "Movie", poster: String? = nil) -> DetailsDto {
        DetailsDto(provider: "P", providerId: "P-id", url: "https://p.invalid/\(name)", name: name, type: type,
                   posterUrl: poster, backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: 2016, durationMinutes: 116,
                   score: nil, tags: [], actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil)
    }

    /// Writes a frame where the player would and files it.
    private func addStill(_ store: LibraryStore, width: Int = 239, height: Int = 100,
                          capture: GalleryCapture? = nil) async throws -> GalleryStillSummary {
        let id = UUID().uuidString
        try store.galleryFiles.prepareFolder(storeName: store.galleryStoreName)
        try GalleryFixture.png(width: width, height: height).write(to: store.stillImageURL(id: id))
        return try await store.addGalleryStill(id: id, capture: capture ?? GalleryCapture(details: film(), episode: nil, positionSeconds: 3735),
                                               owner: store.captureProfileOperation(), storeName: store.galleryStoreName)
    }

    func testBoardsNestRenameAndKeepNamesUniqueBesideEachOther() throws {
        let store = LibraryStore(inMemory: true)
        let lighting = try store.createGalleryBoard(named: "  Lighting \n", parentID: nil)
        let composition = try store.createGalleryBoard(named: "Composition", parentID: nil)
        let night = try store.createGalleryBoard(named: "Night", parentID: lighting)
        let neon = try store.createGalleryBoard(named: "Neon", parentID: night)
        XCTAssertEqual(try store.galleryBoards(parentID: nil).map(\.name), ["Lighting", "Composition"])
        XCTAssertEqual(try store.galleryBoardTree().map { "\($0.depth)\($0.name)" }, ["0Lighting", "1Night", "2Neon", "0Composition"])
        XCTAssertEqual(try store.galleryBoardPath(id: neon).map(\.name), ["Lighting", "Night", "Neon"])
        XCTAssertEqual(try store.galleryBoard(id: lighting)?.boardCount, 1)

        XCTAssertThrowsError(try store.createGalleryBoard(named: "lighting", parentID: nil), "unique ignoring case beside each other")
        XCTAssertNoThrow(try store.createGalleryBoard(named: "Night", parentID: composition), "the same name may sit in another board")
        XCTAssertThrowsError(try store.createGalleryBoard(named: "  ", parentID: nil))
        XCTAssertThrowsError(try store.createGalleryBoard(named: "Lost", parentID: UUID().uuidString))

        try store.renameGalleryBoard(id: night, to: "After Dark")
        XCTAssertEqual(try store.galleryBoard(id: night)?.name, "After Dark")
        try store.moveGalleryBoards(parentID: nil, fromOffsets: [1], toOffset: 0)
        XCTAssertEqual(try store.galleryBoards(parentID: nil).first?.id, composition)
    }

    func testMovingABoardRefusesItselfAndKeepsTheDepthBounded() throws {
        let store = LibraryStore(inMemory: true)
        let top = try store.createGalleryBoard(named: "Top", parentID: nil)
        let child = try store.createGalleryBoard(named: "Child", parentID: top)
        let other = try store.createGalleryBoard(named: "Other", parentID: nil)
        XCTAssertThrowsError(try store.moveGalleryBoard(id: top, toParent: child)) {
            XCTAssertEqual(($0 as? LibraryStore.GalleryError)?.errorDescription, LibraryStore.GalleryError.invalidMove.errorDescription)
        }
        XCTAssertThrowsError(try store.moveGalleryBoard(id: top, toParent: top))
        try store.moveGalleryBoard(id: top, toParent: other)
        XCTAssertEqual(try store.galleryBoardPath(id: child).map(\.name), ["Other", "Top", "Child"], "a board moves with what is inside it")
        try store.moveGalleryBoard(id: top, toParent: nil)
        XCTAssertNil(try store.galleryBoard(id: top)?.parentID)

        var parent: String? = nil
        for level in 1...GalleryPolicy.maxDepth {
            parent = try store.createGalleryBoard(named: "Level \(level)", parentID: parent)
        }
        XCTAssertThrowsError(try store.createGalleryBoard(named: "Too deep", parentID: parent))
        XCTAssertThrowsError(try store.moveGalleryBoard(id: top, toParent: parent), "Top and Child would go past the bound")

        let tree = try store.galleryBoardTree()
        let targets = MoveBoardMenu.targets(in: tree, moving: top).map(\.id)
        XCTAssertFalse(targets.contains(top))
        XCTAssertFalse(targets.contains(child), "a board can't go into one of its own boards")
        XCTAssertTrue(targets.contains(other))
    }

    func testStillsSitOnManyBoardsAndDeletingABoardKeepsThem() async throws {
        let store = LibraryStore(inMemory: true)
        let still = try await addStill(store)
        XCTAssertEqual(still.pixelWidth, 239)
        XCTAssertEqual(still.caption, "Arrival (2016)")
        XCTAssertEqual(still.timestamp, "1:02:15")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.stillThumbnailURL(id: still.id).path))
        XCTAssertEqual(try store.galleryCounts().unsorted, 1, "a new still is Unsorted")

        let wides = try store.createGalleryBoard(named: "Wides", parentID: nil)
        let blue = try store.createGalleryBoard(named: "Blue", parentID: wides)
        try store.setGalleryMembership(stillID: still.id, boardID: wides, isMember: true)
        try store.setGalleryMembership(stillID: still.id, boardID: blue, isMember: true)
        try store.setGalleryMembership(stillID: still.id, boardID: blue, isMember: true)
        XCTAssertEqual(try store.galleryBoardIDs(containingStill: still.id), [wides, blue])
        XCTAssertEqual(try store.galleryBoard(id: blue)?.stillCount, 1, "adding twice keeps one")
        XCTAssertEqual(try store.galleryBoard(id: blue)?.coverStillID, still.id)
        XCTAssertEqual(try store.galleryCounts().unsorted, 0)
        XCTAssertTrue(try store.galleryStills(in: .unsorted).isEmpty)

        try store.deleteGalleryBoard(id: wides)
        XCTAssertNil(try store.galleryBoard(id: blue), "the boards inside go too")
        XCTAssertEqual(try store.galleryStills(in: .all).map(\.id), [still.id], "the still stays")
        XCTAssertEqual(try store.galleryStills(in: .unsorted).map(\.id), [still.id], "and is Unsorted again")
    }

    func testDeletingAStillRemovesItsImagesAndEntries() async throws {
        let store = LibraryStore(inMemory: true)
        let still = try await addStill(store)
        let board = try store.createGalleryBoard(named: "Keep", parentID: nil)
        try store.setGalleryMembership(stillID: still.id, boardID: board, isMember: true)
        try store.deleteGalleryStill(id: still.id)
        XCTAssertNil(try store.galleryStill(id: still.id))
        XCTAssertEqual(try store.galleryBoard(id: board)?.stillCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.stillImageURL(id: still.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.stillThumbnailURL(id: still.id).path))
    }

    func testAnUnreadableFrameIsNotFiled() async throws {
        let store = LibraryStore(inMemory: true)
        let id = UUID().uuidString
        try store.galleryFiles.prepareFolder(storeName: store.galleryStoreName)
        try Data("not an image".utf8).write(to: store.stillImageURL(id: id))
        do {
            _ = try await store.addGalleryStill(id: id, capture: GalleryCapture(details: film(), episode: nil, positionSeconds: 1),
                                                owner: store.captureProfileOperation(), storeName: store.galleryStoreName)
            XCTFail("an unreadable frame must not be filed")
        } catch {}
        XCTAssertTrue(try store.galleryStills(in: .all).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.stillImageURL(id: id).path), "its file is cleaned up")
    }

    func testFilterAndPlayFromHereRules() async throws {
        let store = LibraryStore(inMemory: true)
        let trailer = try await addStill(store, capture: GalleryCapture(details: film("Dune"), episode: nil, positionSeconds: 10, resumable: false))
        XCTAssertFalse(trailer.canPlayFromHere, "a trailer has no moment of the film to go back to")
        let live = try await addStill(store, capture: GalleryCapture(details: film("News", type: "Live"), episode: nil, positionSeconds: 10))
        XCTAssertFalse(live.canPlayFromHere)
        XCTAssertTrue(trailer.matches("dun"))
        XCTAssertTrue(trailer.matches("2016"))
        XCTAssertFalse(trailer.matches("Arrival"))
        XCTAssertTrue(trailer.matches("  "))
    }

    // MARK: Part 2: bars, ratios, palettes and tags

    func testBlackBarsAreFoundInPairs() {
        typealias Crop = StillAnalysis.Crop
        func crop(_ picture: Crop?, width: Int = 200, height: Int = 100) -> Crop? {
            StillAnalysis.letterboxCrop(luma: GalleryFixture.luma(width: width, height: height, picture: picture),
                                        width: width, height: height)
        }
        XCTAssertEqual(crop(Crop(x: 0, y: 20, width: 200, height: 60)), Crop(x: 0, y: 20, width: 200, height: 60), "letterbox")
        XCTAssertEqual(crop(Crop(x: 30, y: 0, width: 140, height: 100)), Crop(x: 30, y: 0, width: 140, height: 100), "pillarbox")
        XCTAssertEqual(crop(Crop(x: 0, y: 20, width: 200, height: 59)), Crop(x: 0, y: 20, width: 200, height: 59),
                       "a pixel's difference between the bars still cuts both whole")
        XCTAssertEqual(crop(Crop(x: 0, y: 30, width: 200, height: 60)), Crop(x: 0, y: 10, width: 200, height: 80),
                       "dark picture above one bar: both bars lose only the thinner one's depth")
        XCTAssertNil(crop(Crop(x: 0, y: 0, width: 200, height: 100)), "no bars")
        XCTAssertNil(crop(nil), "a black frame is never trimmed")
        XCTAssertNil(crop(Crop(x: 0, y: 1, width: 200, height: 98)), "bars too thin to matter")
        XCTAssertNil(crop(Crop(x: 0, y: 40, width: 200, height: 20)), "a small bright patch in a dark frame is not a picture in bars")
        XCTAssertNil(crop(Crop(x: 0, y: 0, width: 200, height: 80)), "a bar on one side only is left alone")

        var noisy = GalleryFixture.luma(width: 200, height: 100, picture: Crop(x: 0, y: 20, width: 200, height: 60))
        for y in [3, 10, 90] { noisy[y * 200 + y] = 255 }
        XCTAssertEqual(StillAnalysis.letterboxCrop(luma: noisy, width: 200, height: 100), Crop(x: 0, y: 20, width: 200, height: 60),
                       "a stray bright pixel doesn't end a bar")
        XCTAssertNil(StillAnalysis.letterboxCrop(luma: [], width: 200, height: 100))
    }

    func testRatiosTakeTheirFilmNames() {
        XCTAssertEqual(StillAnalysis.ratio(width: 3840, height: 1608)?.label, "2.39:1")
        XCTAssertEqual(StillAnalysis.ratio(width: 3840, height: 1608)?.name, "Scope")
        XCTAssertEqual(StillAnalysis.ratio(width: 1920, height: 1080)?.label, "1.78:1")
        XCTAssertEqual(StillAnalysis.ratio(width: 1998, height: 1080)?.name, "Flat")
        XCTAssertEqual(StillAnalysis.ratio(width: 1440, height: 1080)?.label, "1.33:1")
        XCTAssertEqual(StillAnalysis.ratio(width: 1000, height: 800)?.label, "1.25:1")
        XCTAssertNil(StillAnalysis.ratio(width: 1000, height: 800)?.name)
        XCTAssertNil(StillAnalysis.ratio(width: 0, height: 800))
    }

    func testPaletteListsTheMostCommonColourFirst() {
        var rgb: [UInt8] = []
        for index in 0..<100 { rgb += index < 75 ? [255, 0, 0] : [0, 0, 255] }
        let palette = StillAnalysis.palette(rgb: rgb)
        XCTAssertEqual(palette.map(StillAnalysis.hex), ["#FF0000", "#0000FF"])
        XCTAssertEqual(StillAnalysis.palette(rgb: rgb), palette, "the same frame gives the same palette")
        XCTAssertTrue(StillAnalysis.palette(rgb: []).isEmpty)
        XCTAssertEqual(GalleryPolicy.palette(from: GalleryPolicy.paletteData(palette)), ["#FF0000", "#0000FF"])
        XCTAssertEqual(GalleryPolicy.palette(from: "#FF0000,red,#12345G,#ABCDEF"), ["#FF0000", "#ABCDEF"])
    }

    func testTagsAreCleanedAndKeptOnce() {
        XCTAssertEqual(GalleryPolicy.normalizedTag("##  Neon\nNights "), "Neon Nights")
        XCTAssertNil(GalleryPolicy.normalizedTag(" # "))
        XCTAssertEqual(GalleryPolicy.normalizedTag(String(repeating: "a", count: 60))?.count, GalleryPolicy.maxTagLength)
        XCTAssertEqual(GalleryPolicy.cleanTags(["Noir", "noir", " ", "Night  shoot"]), ["Noir", "Night shoot"])
        XCTAssertEqual(GalleryPolicy.cleanTags((1...40).map { "t\($0)" }).count, GalleryPolicy.maxTagsPerStill)
        XCTAssertEqual(GalleryPolicy.tags(from: GalleryPolicy.tagList(["Noir", "Rain"])), ["Noir", "Rain"])
    }

    func testASavedFrameLosesItsBarsAndCanBeTaggedAndFound() async throws {
        let store = LibraryStore(inMemory: true)
        let id = UUID().uuidString
        try store.galleryFiles.prepareFolder(storeName: store.galleryStoreName)
        try GalleryFixture.letterboxed(width: 240, height: 136, top: 18, bottom: 18)
            .write(to: store.stillImageURL(id: id))
        var still = try await store.addGalleryStill(id: id, capture: GalleryCapture(details: film(), episode: nil, positionSeconds: 60),
                                                    owner: store.captureProfileOperation(), storeName: store.galleryStoreName)
        XCTAssertTrue(still.barsTrimmed)
        XCTAssertEqual(still.pixelWidth, 240)
        XCTAssertEqual(still.pixelHeight, 100)
        XCTAssertEqual(still.ratioLabel, "2.39:1")
        XCTAssertEqual(still.ratioName, "Scope")
        let saved = try Data(contentsOf: store.stillImageURL(id: id))
        XCTAssertEqual(BoundedImageDecoder.sourcePixels(of: saved), 240 * 100, "the file on disk is the trimmed picture")

        let colours = still.palette.compactMap { UInt32($0.dropFirst(), radix: 16) }
            .map { (red: Int($0 >> 16 & 0xFF), green: Int($0 >> 8 & 0xFF), blue: Int($0 & 0xFF)) }
        XCTAssertTrue((1...5).contains(colours.count))
        XCTAssertTrue(colours.contains { $0.red > 180 && $0.blue < 80 }, "the orange half: \(still.palette)")
        XCTAssertTrue(colours.contains { $0.blue > 150 && $0.red < 80 }, "the teal half: \(still.palette)")

        let plain = try await addStill(store)
        XCTAssertFalse(plain.barsTrimmed, "a frame without bars keeps its size")
        XCTAssertEqual(plain.pixelHeight, 100)

        try store.setGalleryTags([" #noir ", "Noir", "night  shoot", ""], stillID: id)
        still = try XCTUnwrap(store.galleryStill(id: id))
        XCTAssertEqual(still.tags, ["noir", "night shoot"])
        XCTAssertEqual(try store.galleryTags(), ["night shoot", "noir"])
        XCTAssertTrue(still.matches("#NOIR"))
        XCTAssertTrue(still.matches("night"))
        XCTAssertTrue(still.matches("scope"))
        XCTAssertTrue(still.matches("2.39"))
        XCTAssertFalse(still.matches("#arrival"), "# looks at tags only")
        XCTAssertFalse(plain.matches("#"), "a still without tags")
        XCTAssertThrowsError(try store.setGalleryTags(["x"], stillID: UUID().uuidString))
    }

    func testFilmFramesKeepTheirWideShapeInTheRows() {
        XCTAssertEqual(LibraryGalleryLayout.ratio(2.76, bounds: LibraryGalleryLayout.stillBounds), 2.76, accuracy: 0.001)
        XCTAssertEqual(LibraryGalleryLayout.ratio(2.76), 2.2, accuracy: 0.001, "artwork stays bounded as before")
        let ratios: [String: CGFloat] = ["a": 2.39, "b": 1.78, "c": 1.33, "d": 2.39]
        let membership = LibraryGalleryLayout.rowMembership(ids: ["a", "b", "c", "d"], ratios: ratios, width: 1000,
                                                            targetHeight: 200, bounds: LibraryGalleryLayout.stillBounds)
        let rows = LibraryGalleryLayout.rows(membership: membership, ratios: ratios, width: 1000, targetHeight: 200,
                                             bounds: LibraryGalleryLayout.stillBounds)
        XCTAssertEqual(rows.flatMap(\.slots).map(\.id), ["a", "b", "c", "d"], "order is kept")
        for row in rows.dropLast() {
            let used = row.slots.map(\.width).reduce(0, +) + CGFloat(row.slots.count - 1) * LibraryGalleryLayout.spacing
            XCTAssertEqual(used, 1000, accuracy: 0.5, "full rows fill the width")
        }
        XCTAssertEqual(GalleryPolicy.timestamp(59.9), "0:59")
        XCTAssertEqual(GalleryPolicy.timestamp(.nan), "0:00")
        XCTAssertEqual(GalleryPolicy.timestamp(.infinity), "0:00")
        XCTAssertEqual(GalleryPolicy.timestamp(-5), "0:00")
        XCTAssertFalse(GalleryPolicy.timestamp(1e300).isEmpty, "a damaged moment never stops the Gallery")
    }
    // MARK: Part 3: export, import and credits

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("GalleryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testOldScreenshotNamesGiveTheirTitleAndMoment() {
        typealias Name = GalleryTransfer.ScreenshotName
        XCTAssertEqual(GalleryTransfer.parseScreenshotName("Arrival  1.02.15"), Name(title: "Arrival", positionSeconds: 3735))
        XCTAssertEqual(GalleryTransfer.parseScreenshotName("Dark S1, E4 12.34"),
                       Name(title: "Dark", season: 1, episode: 4, positionSeconds: 754))
        XCTAssertEqual(GalleryTransfer.parseScreenshotName("Dark Episode 7 0.05 2"), Name(title: "Dark", episode: 7, positionSeconds: 5))
        XCTAssertEqual(GalleryTransfer.parseScreenshotName("Blade Runner 2049 1.02.15 3"),
                       Name(title: "Blade Runner 2049", positionSeconds: 3735))
        XCTAssertEqual(GalleryTransfer.parseScreenshotName("Holiday photo"), Name(title: "Holiday photo"))
        XCTAssertEqual(GalleryTransfer.parseScreenshotName("Clip 1.75.00"), Name(title: "Clip 1.75.00"), "not a moment")
        XCTAssertEqual(GalleryTransfer.parseScreenshotName("  "), Name(title: "Image"))
    }

    func testAnExportsFilesStayInsideItsFolder() throws {
        let folder = URL(fileURLWithPath: "/tmp/Export", isDirectory: true)
        XCTAssertEqual(GalleryTransfer.resolve("Lighting/Night/a.png", in: folder)?.path, "/tmp/Export/Lighting/Night/a.png")
        XCTAssertNil(GalleryTransfer.resolve("../a.png", in: folder))
        XCTAssertNil(GalleryTransfer.resolve("Lighting/../../a.png", in: folder))
        XCTAssertNil(GalleryTransfer.resolve("/etc/a.png", in: folder))
        XCTAssertNil(GalleryTransfer.resolve("./a.png", in: folder))
        XCTAssertNil(GalleryTransfer.resolve("", in: folder))
    }

    func testImportedImagesAreFiledWithTheirNamesMoment() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let source = try temporaryFolder()
        try GalleryFixture.letterboxed(width: 240, height: 136, top: 18, bottom: 18)
            .write(to: source.appendingPathComponent("Arrival  1.02.15.png"))
        try Data("not an image".utf8).write(to: source.appendingPathComponent("Broken.png"))
        try Data("notes".utf8).write(to: source.appendingPathComponent("notes.txt"))
        let board = try store.createGalleryBoard(named: "Old Screenshots", parentID: nil)

        let report = try await store.importGalleryImages([source], onto: board, owner: store.captureProfileOperation())
        XCTAssertEqual(report, GalleryTransfer.ImportReport(added: 1, unreadable: 1))
        XCTAssertEqual(report.summary, "Added 1 still. 1 file couldn’t be read as an image.")
        let still = try XCTUnwrap(store.galleryStills(in: .board(board)).first)
        XCTAssertEqual(still.title, "Arrival")
        XCTAssertEqual(still.positionSeconds, 3735)
        XCTAssertEqual(still.mediaType, GalleryPolicy.importedMediaType)
        XCTAssertTrue(still.barsTrimmed, "outside images lose their bars too")
        XCTAssertEqual(still.pixelHeight, 100)
        XCTAssertFalse(still.canPlayFromHere, "an outside image has nothing to play")
        XCTAssertEqual(try store.galleryStills(in: .all).count, 1)
    }

    func testAnExportComesBackOnAnotherMacWithItsBoardsAndTags() async throws {
        let here = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let still = try await addStill(here)
        let loose = try await addStill(here, capture: GalleryCapture(details: film("Dune"), episode: nil, positionSeconds: 5))
        try here.setGalleryTags(["noir"], stillID: still.id)
        let lighting = try here.createGalleryBoard(named: "Lighting", parentID: nil)
        let night = try here.createGalleryBoard(named: "Night", parentID: lighting)
        try here.setGalleryMembership(stillID: still.id, boardID: night, isMember: true)
        let original = try XCTUnwrap(here.galleryStill(id: still.id))

        let out = try temporaryFolder()
        let result = try await here.exportGallery(.all, to: out)
        XCTAssertEqual(result.stills, 2)
        XCTAssertEqual(result.missing, 0)
        XCTAssertEqual(result.folder.lastPathComponent, "CloudStream Gallery")
        let manager = FileManager.default
        XCTAssertTrue(manager.fileExists(atPath: result.folder.appendingPathComponent("Lighting/Night/Arrival (2016) 1.02.15.png").path))
        XCTAssertTrue(manager.fileExists(atPath: result.folder.appendingPathComponent("Unsorted/Dune (2016) 0.05.png").path))
        let again = try await here.exportGallery(.board(night), to: out)
        XCTAssertEqual(again.folder.lastPathComponent, "Night", "a board exports on its own")
        XCTAssertTrue(manager.fileExists(atPath: again.folder.appendingPathComponent("Arrival (2016) 1.02.15.png").path))

        let there = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let manifest = try XCTUnwrap(GalleryTransfer.readManifest(in: result.folder))
        var report = try await there.importGallery(manifest, from: result.folder, into: nil, owner: there.captureProfileOperation())
        XCTAssertEqual(report, GalleryTransfer.ImportReport(added: 2, boardsCreated: 2))
        let lightingThere = try XCTUnwrap(there.galleryBoards(parentID: nil).first)
        XCTAssertEqual(lightingThere.name, "Lighting")
        let nightThere = try XCTUnwrap(there.galleryBoards(parentID: lightingThere.id).first)
        XCTAssertEqual(nightThere.name, "Night")
        XCTAssertEqual(try there.galleryStills(in: .board(nightThere.id)).map(\.id), [still.id])
        XCTAssertEqual(try there.galleryStills(in: .unsorted).map(\.id), [loose.id])
        let copy = try XCTUnwrap(there.galleryStill(id: still.id))
        XCTAssertEqual(copy.tags, ["noir"])
        XCTAssertEqual(copy.palette, original.palette)
        XCTAssertEqual(copy.positionSeconds, 3735)
        XCTAssertEqual(copy.caption, "Arrival (2016)")
        XCTAssertEqual(copy.capturedAt.timeIntervalSince1970, original.capturedAt.timeIntervalSince1970, accuracy: 1)
        XCTAssertTrue(copy.canPlayFromHere, "it plays from its provider on the other Mac")

        report = try await there.importGallery(manifest, from: result.folder, into: nil, owner: there.captureProfileOperation())
        XCTAssertEqual(report, GalleryTransfer.ImportReport(alreadyHere: 2), "importing twice adds nothing")
        XCTAssertEqual(try there.galleryBoards(parentID: nil).count, 1)

        var outside = manifest
        outside.stills[0].id = UUID().uuidString
        outside.stills[0].file = "../escape.png"
        outside.stills = [outside.stills[0]]
        report = try await there.importGallery(outside, from: result.folder, into: nil, owner: there.captureProfileOperation())
        XCTAssertEqual(report.unreadable, 1, "a file outside the export is never read")

        var newer = manifest
        newer.version = GalleryTransfer.version + 1
        do {
            _ = try await there.importGallery(newer, from: result.folder, into: nil, owner: there.captureProfileOperation())
            XCTFail("a newer export is refused")
        } catch {}
    }

    func testNotesTravelInExports() async throws {
        let here = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let noted = try await addStill(here)
        let plain = try await addStill(here, capture: GalleryCapture(details: film("Dune"), episode: nil, positionSeconds: 5))
        try here.setGalleryNote("Window light, 40mm", stillID: noted.id)
        let result = try await here.exportGallery(.all, to: try temporaryFolder())

        var manifest = try XCTUnwrap(GalleryTransfer.readManifest(in: result.folder))
        XCTAssertEqual(manifest.version, 1, "older apps still read it")
        XCTAssertEqual(manifest.stills.first { $0.id == noted.id }?.note, "Window light, 40mm")
        XCTAssertNil(manifest.stills.first { $0.id == plain.id }?.note)
        let there = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        _ = try await there.importGallery(manifest, from: result.folder, into: nil, owner: there.captureProfileOperation())
        XCTAssertEqual(try there.galleryStill(id: noted.id)?.note, "Window light, 40mm")
        XCTAssertEqual(try there.galleryStill(id: plain.id)?.note, "")

        // An export without notes, as before 1.6, has no such field.
        manifest.stills.removeAll { $0.id == noted.id }
        let older = try GalleryTransfer.encode(manifest)
        XCTAssertFalse(String(decoding: older, as: UTF8.self).contains(#""note""#))
        XCTAssertNil(try GalleryTransfer.decode(older).stills.first?.note)

        // A note from elsewhere is held to the app's own length.
        manifest.stills[0].id = UUID().uuidString
        manifest.stills[0].note = " " + String(repeating: "x", count: GalleryPolicy.maxNoteLength + 10)
        _ = try await there.importGallery(manifest, from: result.folder, into: nil, owner: there.captureProfileOperation())
        XCTAssertEqual(try there.galleryStill(id: manifest.stills[0].id)?.note.count, GalleryPolicy.maxNoteLength)
    }

    func testADamagedMomentInAnExportIsImportedAsTheStart() async throws {
        let here = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        _ = try await addStill(here)
        let result = try await here.exportGallery(.all, to: try temporaryFolder())
        var manifest = try XCTUnwrap(GalleryTransfer.readManifest(in: result.folder))
        manifest.stills[0].positionSeconds = 1e300
        let there = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        _ = try await there.importGallery(manifest, from: result.folder, into: nil, owner: there.captureProfileOperation())
        let still = try XCTUnwrap(there.galleryStills(in: .all).first)
        XCTAssertEqual(still.positionSeconds, 0)
        XCTAssertEqual(still.timestamp, "0:00")
    }

    func testAnImportCutShortByItsLimitSaysSo() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let source = try temporaryFolder()
        for name in ["a", "b", "c"] {
            try GalleryFixture.png(width: 60, height: 40).write(to: source.appendingPathComponent(name + ".png"))
        }
        let cut = try await store.importGalleryImages([source], onto: nil, owner: store.captureProfileOperation(), limit: 2)
        XCTAssertEqual(cut, GalleryTransfer.ImportReport(added: 2, limitReached: 2))
        XCTAssertEqual(cut.summary, "Added 2 stills. Only the first 2 images were imported.")
        let whole = try await store.importGalleryImages([source], onto: nil, owner: store.captureProfileOperation(), limit: 3)
        XCTAssertEqual(whole.summary, "Added 3 stills.")
        XCTAssertEqual(GalleryTransfer.ImportReport(added: 2_000, limitReached: 2_000).summary,
                       "Added 2000 stills. Only the first 2,000 images were imported.")
    }

    func testAnExportOfAnySizeIsImportedWhole() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let still = GalleryTransfer.Manifest.Still(
            id: "", file: "", capturedAt: Date(), title: "T", mediaType: "Movie", providerName: "P", providerURL: "",
            positionSeconds: 0, tags: [], palette: [], barsTrimmed: false, director: "", cinematographer: "", boardIDs: [])
        let count = GalleryTransfer.maxImportFiles + 1
        let stills = (0..<count).map { _ in
            var copy = still
            copy.id = UUID().uuidString
            return copy
        }
        let manifest = GalleryTransfer.Manifest(format: GalleryTransfer.format, version: GalleryTransfer.version, exportedAt: Date(),
                                                boards: [], stills: stills)
        let report = try await store.importGallery(manifest, from: try temporaryFolder(), into: nil, owner: store.captureProfileOperation())
        XCTAssertEqual(report.unreadable, count, "every still was tried")
    }

    func testCreditsComeFromTMDbOnceAndAFailureIsAskedAgain() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let still = try await addStill(store)
        XCTAssertFalse(still.creditsChecked, "tests never ask TMDB on their own")

        let failing = TMDbMetadataClient(apiKey: "test") { _ in (Data(), 500) }
        await store.lookUpGalleryCredits(stillID: still.id, client: failing)
        XCTAssertEqual(try store.galleryStill(id: still.id)?.creditsChecked, false, "asked again next time")

        let tmdb = TMDbMetadataClient(apiKey: "test") { url in
            let body: String
            switch url.path {
            case "/3/search/movie": body = #"{"results":[{"id":329865,"title":"Arrival","release_date":"2016-11-10"}]}"#
            case "/3/movie/329865": body = #"{"release_date":"2016-11-10","runtime":116,"imdb_id":"tt2543164"}"#
            case "/3/movie/329865/credits":
                body = #"{"crew":[{"job":"Director","name":"Denis Villeneuve"},{"job":"Director of Photography","name":"Bradford Young"},{"job":"Director","name":"Denis Villeneuve"},{"job":"Editor","name":"Joe Walker"}]}"#
            default: return (Data(), 404)
            }
            return (Data(body.utf8), 200)
        }
        await store.lookUpGalleryCredits(stillID: still.id, client: tmdb)
        let credited = try XCTUnwrap(store.galleryStill(id: still.id))
        XCTAssertEqual(credited.director, "Denis Villeneuve")
        XCTAssertEqual(credited.cinematographer, "Bradford Young")
        XCTAssertEqual(credited.creditsLine, "Directed by Denis Villeneuve · Shot by Bradford Young")
        XCTAssertTrue(credited.matches("villeneuve"))
        XCTAssertTrue(credited.matches("bradford"))

        let never = TMDbMetadataClient(apiKey: "test") { _ in
            XCTFail("a still is asked about once")
            return (Data(), 500)
        }
        await store.lookUpGalleryCredits(stillID: still.id, client: never)

        let crew = TMDbMetadataClient.crew(fromCredits: ["crew": [["job": "Cinematography", "name": " Roger Deakins "]]])
        XCTAssertEqual(crew, TMDbCrew(directors: [], cinematographers: ["Roger Deakins"]))
    }

    // MARK: - Redesign: collages, arranging, options

    func testTheCollageLeadsWithTheChosenCoverThenTheNewest() async throws {
        XCTAssertEqual(GalleryPolicy.collage(pinned: nil, newest: ["a", "b", "c", "d"]), ["a", "b", "c"])
        XCTAssertEqual(GalleryPolicy.collage(pinned: "c", newest: ["a", "b", "c", "d"]), ["c", "a", "b"], "no repeats")
        XCTAssertEqual(GalleryPolicy.collage(pinned: "z", newest: []), ["z"])

        let store = LibraryStore(inMemory: true)
        let lighting = try store.createGalleryBoard(named: "Lighting", parentID: nil)
        let night = try store.createGalleryBoard(named: "Night", parentID: lighting)
        var stills: [GalleryStillSummary] = []
        for _ in 0..<4 { stills.append(try await addStill(store)) }
        for still in stills { try store.setGalleryMembership(stillID: still.id, boardID: night, isMember: true) }
        let newestFirst = stills.reversed().map(\.id)

        var board = try XCTUnwrap(store.galleryBoard(id: night))
        XCTAssertEqual(board.collageStillIDs, Array(newestFirst.prefix(3)), "the newest three")
        XCTAssertNil(board.pinnedCoverID)
        let parent = try XCTUnwrap(store.galleryBoard(id: lighting))
        XCTAssertEqual(parent.collageStillIDs, Array(newestFirst.prefix(3)), "an empty board shows the boards inside it")
        XCTAssertEqual(parent.stillCount, 0)

        let oldest = stills[0].id
        try store.setGalleryBoardCover(boardID: night, stillID: oldest)
        board = try XCTUnwrap(store.galleryBoard(id: night))
        XCTAssertEqual(board.pinnedCoverID, oldest)
        XCTAssertEqual(board.collageStillIDs, [oldest] + newestFirst.prefix(2))
        XCTAssertEqual(board.coverStillID, oldest)

        let outsider = try await addStill(store)
        XCTAssertThrowsError(try store.setGalleryBoardCover(boardID: night, stillID: outsider.id), "only a still on the board")
        XCTAssertThrowsError(try store.setGalleryBoardCover(boardID: UUID().uuidString, stillID: nil))
        XCTAssertEqual(try store.galleryFiledStillIDs(), Set(stills.map(\.id)))

        try store.setGalleryMembership(stillID: oldest, boardID: night, isMember: false)
        board = try XCTUnwrap(store.galleryBoard(id: night))
        XCTAssertNil(board.pinnedCoverID, "a cover taken off the board stops leading")
        XCTAssertEqual(board.collageStillIDs, newestFirst.prefix(3).map { $0 })

        try store.setGalleryBoardCover(boardID: night, stillID: stills[1].id)
        try store.setGalleryBoardCover(boardID: night, stillID: nil)
        XCTAssertNil(try store.galleryBoard(id: night)?.pinnedCoverID, "back to the newest")
    }

    func testStillsSortFilterAndGroupLikeLibraryPages() async throws {
        let store = LibraryStore(inMemory: true)
        var wide = GalleryCapture(details: film("Arrival"), episode: nil, positionSeconds: 100)
        wide.year = 2016
        let arrivalLate = try await addStill(store, width: 239, height: 100, capture: wide)
        var blade = GalleryCapture(details: film("Blade Runner"), episode: nil, positionSeconds: 50)
        blade.year = 1982
        let bladeRunner = try await addStill(store, width: 185, height: 100, capture: blade)
        let arrivalEarly = try await addStill(store, width: 178, height: 100,
                                              capture: GalleryCapture(details: film("Arrival"), episode: nil, positionSeconds: 30))
        let zebra = try await addStill(store, width: 133, height: 100, capture: GalleryCapture(importedTitle: "Zebra"))
        try store.setGalleryTags(["noir"], stillID: bladeRunner.id)
        try store.setGalleryTags(["Noir", "wide"], stillID: arrivalLate.id)
        let all = try store.galleryStills(in: .all)
        XCTAssertEqual(Set(all.map(\.id)), [arrivalLate.id, bladeRunner.id, arrivalEarly.id, zebra.id])

        func ids(_ sort: GallerySort, reversed: Bool = false, configure: (inout GalleryViewOptions) -> Void = { _ in },
                 query: String = "", filed: Set<String> = []) -> [String] {
            var options = GalleryViewOptions()
            options.sort = sort
            options.reversed = reversed
            configure(&options)
            return GalleryArrangement.arranged(all, query: query, options: options, filed: filed).map(\.id)
        }

        XCTAssertEqual(ids(.added), all.map(\.id), "date added keeps the store's newest-first order")
        XCTAssertEqual(ids(.added, reversed: true), all.reversed().map(\.id))
        XCTAssertEqual(GalleryArrangement.arranged(all, query: "", options: {
            var options = GalleryViewOptions(); options.sort = .filmName; return options
        }(), filed: []).map(\.title), ["Arrival", "Arrival", "Blade Runner", "Zebra"])
        XCTAssertEqual(ids(.moment), [arrivalEarly.id, arrivalLate.id, bladeRunner.id, zebra.id], "the film, then the moment")
        XCTAssertEqual(ids(.moment, reversed: true), [zebra.id, bladeRunner.id, arrivalLate.id, arrivalEarly.id])
        XCTAssertEqual(ids(.filmYear).suffix(2), [bladeRunner.id, zebra.id], "newest films first, no year last")
        XCTAssertEqual(ids(.ratio), [arrivalLate.id, bladeRunner.id, arrivalEarly.id, zebra.id], "widest first")
        XCTAssertEqual(ids(.ratio, reversed: true), [zebra.id, arrivalEarly.id, bladeRunner.id, arrivalLate.id])

        XCTAssertEqual(ids(.added) { $0.ratio = "2.39:1" }, [arrivalLate.id])
        XCTAssertEqual(Set(ids(.added) { $0.tag = "NOIR" }), [bladeRunner.id, arrivalLate.id], "tags ignore case")
        XCTAssertEqual(ids(.added) { $0.kind = .image }, [zebra.id])
        XCTAssertEqual(Set(ids(.added) { $0.kind = .film }), [arrivalLate.id, bladeRunner.id, arrivalEarly.id])
        XCTAssertEqual(ids(.added, configure: { $0.boardFilter = .onBoard }, filed: [zebra.id]), [zebra.id])
        XCTAssertEqual(Set(ids(.added, configure: { $0.boardFilter = .notOnBoard }, filed: [zebra.id])),
                       [arrivalLate.id, bladeRunner.id, arrivalEarly.id])
        XCTAssertEqual(ids(.added, query: "blade"), [bladeRunner.id], "the filter field still works")

        let sorted = GalleryArrangement.sorted(all, by: .moment, reversed: false)
        let byFilm = GalleryArrangement.groups(sorted, by: .film)
        XCTAssertEqual(byFilm.map(\.title), ["Arrival (2016)", "Blade Runner (1982)", "Imported Images"])
        XCTAssertEqual(byFilm.first?.stills.map(\.id), [arrivalEarly.id, arrivalLate.id])
        XCTAssertEqual(GalleryArrangement.groups(sorted, by: .ratio).map(\.id), ["2.39:1", "1.85:1", "1.78:1", "1.33:1"])
        let byTag = GalleryArrangement.groups(sorted, by: .tag)
        XCTAssertEqual(byTag.map(\.title).last, "No Tags", "untagged stills come last")
        XCTAssertEqual(byTag.first?.stills.map(\.id), [arrivalLate.id, bladeRunner.id], "noir, in either case")
        XCTAssertEqual(byTag.map(\.title).dropLast(), ["Noir", "wide"], "a tag group takes the first spelling shown")
        let sequence = GalleryArrangement.sequence(byTag)
        XCTAssertEqual(sequence.count, 4, "a still under two tags is stepped through once")
        XCTAssertEqual(GalleryArrangement.groups(sorted, by: .flat).map(\.stills.count), [4])
        XCTAssertEqual(GalleryArrangement.groups([], by: .film), [])
        XCTAssertEqual(GalleryArrangement.groups(sorted, by: .month).map(\.stills.count), [4])

        XCTAssertEqual(GalleryKind.of(zebra), .image)
        XCTAssertEqual(GalleryKind.of(bladeRunner), .film)
    }

    func testColourSortRunsRedToVioletThenGreys() throws {
        XCTAssertEqual(GalleryArrangement.colourKey(["#FF0000"]), 0, accuracy: 0.001)
        XCTAssertEqual(GalleryArrangement.colourKey(["#00FF00"]), 1.0 / 3, accuracy: 0.001)
        XCTAssertEqual(GalleryArrangement.colourKey(["#0000FF"]), 2.0 / 3, accuracy: 0.001)
        XCTAssertEqual(GalleryArrangement.colourKey(["#808080", "#00FF00"]), 1.0 / 3, accuracy: 0.001,
                       "the first clearly coloured swatch decides")
        XCTAssertEqual(GalleryArrangement.colourKey(["#FFFFFF"]), 2, accuracy: 0.001, "greys after colours, light first")
        XCTAssertEqual(GalleryArrangement.colourKey(["#000000"]), 3, accuracy: 0.001)
        XCTAssertEqual(GalleryArrangement.colourKey([]), 4)
        XCTAssertEqual(GalleryArrangement.colourKey(["nonsense"]), 4)
        let orange = try XCTUnwrap(GalleryArrangement.hsv("#FF8000"))
        XCTAssertEqual(orange.hue, 30.0 / 360, accuracy: 0.003)
        XCTAssertEqual(orange.saturation, 1, accuracy: 0.001)
        XCTAssertNil(GalleryArrangement.hsv("FF8000"))
    }

    func testColumnsFillTheShortestFirst() {
        let ratios = ["a": 1.0, "b": 2.0, "c": 2.0, "d": 1.0]
        XCTAssertEqual(GalleryArrangement.columns(ids: ["a", "b", "c", "d"], ratios: ratios, count: 2), [["a", "d"], ["b", "c"]])
        XCTAssertEqual(GalleryArrangement.columns(ids: ["a"], ratios: [:], count: 3), [["a"], [], []])
        XCTAssertEqual(GalleryArrangement.columns(ids: ["a"], ratios: [:], count: 0), [])
        XCTAssertEqual(GalleryArrangement.columnCount(width: 1000, target: 240, spacing: 10), 4)
        XCTAssertEqual(GalleryArrangement.columnCount(width: 0, target: 240, spacing: 10), 1)
        XCTAssertEqual(GalleryArrangement.columnCount(width: 100, target: 240, spacing: 10), 1)
    }

    func testViewOptionsAreKeptPerScreenAndTolerateUnknownValues() throws {
        let suite = AppEnvironment.scratchDefaults(UUID().uuidString)!
        let preferences = UserPreferences(defaults: suite)
        XCTAssertTrue(preferences.galleryViewOptions.isEmpty)
        var tab = GalleryViewOptions()
        tab.section = .boards
        tab.layout = .columns
        tab.grouping = .film
        tab.sort = .colour
        tab.reversed = true
        tab.boardFilter = .notOnBoard
        tab.cardSize = 1.3
        var board = GalleryViewOptions()
        board.layout = .grid
        board.tag = "noir"
        preferences.galleryViewOptions[GalleryViewOptions.key(boardID: nil)] = tab
        preferences.galleryViewOptions[GalleryViewOptions.key(boardID: "B1")] = board

        let reloaded = UserPreferences(defaults: suite)
        XCTAssertEqual(reloaded.galleryViewOptions["all"], tab)
        XCTAssertEqual(reloaded.galleryViewOptions["board:B1"], board, "each board keeps its own view")
        XCTAssertTrue(board.isFiltered)
        board.clearFilters()
        XCTAssertFalse(board.isFiltered)

        var resized = tab
        resized.layout = .grid
        resized.cardSize = 0.7
        XCTAssertEqual(resized.arrangement, tab.arrangement, "layout and size don't change which stills show")
        resized.cardSize = 9
        XCTAssertEqual(resized.scale, GalleryViewOptions.cardSizeRange.upperBound)

        suite.set(Data(#"{"all":{"grouping":"future","sort":"film-stock","reversed":true,"tag":"noir","layout":"grid"}}"#.utf8),
                  forKey: "galleryViewOptions")
        let tolerant = try XCTUnwrap(UserPreferences(defaults: suite).galleryViewOptions["all"])
        XCTAssertEqual(tolerant.grouping, .flat)
        XCTAssertEqual(tolerant.sort, .added)
        XCTAssertEqual(tolerant.reversed, true)
        XCTAssertEqual(tolerant.tag, "noir")
        XCTAssertEqual(tolerant.layout, .grid)
    }

    // MARK: - Fixes: collage tiles, posters, chosen stills

    func testCollageTilesNeverOverlapWhateverTheStillsShape() throws {
        let size = CGSize(width: 301, height: 200)
        XCTAssertEqual(GalleryCollageLayout.tiles(count: 0, in: size), [])
        XCTAssertEqual(GalleryCollageLayout.tiles(count: 1, in: size), [CGRect(x: 0, y: 0, width: 301, height: 200)])
        XCTAssertEqual(GalleryCollageLayout.tiles(count: 3, in: .zero), [])
        for count in 2...5 {
            let tiles = GalleryCollageLayout.tiles(count: count, in: size)
            XCTAssertEqual(tiles.count, min(count, 3))
            for tile in tiles {
                XCTAssertTrue(CGRect(origin: .zero, size: size).contains(tile), "\(tile) stays inside the card")
            }
            for (index, tile) in tiles.enumerated() {
                for other in tiles[(index + 1)...] {
                    XCTAssertFalse(tile.intersects(other), "\(tile) and \(other) overlap")
                }
            }
            XCTAssertGreaterThan(tiles[0].width, tiles[1].width, "the first still is the large one")
        }
        let three = GalleryCollageLayout.tiles(count: 3, in: size)
        XCTAssertEqual(three[1].maxY + GalleryCollageLayout.gap, three[2].minY, accuracy: 0.001)
        XCTAssertEqual(three[2].maxY, 200, accuracy: 0.001, "the small tiles fill the height")
        XCTAssertEqual(three[1].maxX, 301, accuracy: 0.001, "and the width")
    }

    func testPostersAreFetchedAtTheLargestSizeTheHostOffers() async throws {
        XCTAssertEqual(GalleryPolicy.posterCandidates("https://image.tmdb.org/t/p/w500/abc.jpg"),
                       ["https://image.tmdb.org/t/p/original/abc.jpg", "https://image.tmdb.org/t/p/w500/abc.jpg"])
        XCTAssertEqual(GalleryPolicy.posterCandidates("https://image.tmdb.org/t/p/original/abc.jpg"),
                       ["https://image.tmdb.org/t/p/original/abc.jpg"])
        XCTAssertEqual(GalleryPolicy.posterCandidates("https://m.media-amazon.com/images/M/MV5Bx._V1_QL75_UX190_CR0,0,190,281_.jpg"),
                       ["https://m.media-amazon.com/images/M/MV5Bx._V1_.jpg",
                        "https://m.media-amazon.com/images/M/MV5Bx._V1_QL75_UX190_CR0,0,190,281_.jpg"])
        XCTAssertEqual(GalleryPolicy.posterCandidates("https://p.invalid/poster.jpg"), ["https://p.invalid/poster.jpg"])
        XCTAssertEqual(GalleryPolicy.posterCandidates("not a url"), ["not a url"])

        do {
            _ = try await GalleryTransferService.fetchPoster(["http://127.0.0.1/poster.jpg", "http://192.168.1.2/poster.jpg"],
                                                             headers: nil)
            XCTFail("this Mac and the local network are never asked for artwork")
        } catch {}
    }

    func testASavedPosterKeepsItsBordersAndHasNoMoment() async throws {
        let store = LibraryStore(inMemory: true)
        let details = film("Dune")
        let poster = try await store.addGalleryPoster(GalleryFixture.letterboxed(width: 200, height: 300, top: 20, bottom: 20),
                                                      capture: GalleryCapture(poster: details, imageURL: "https://p.invalid/dune.jpg"),
                                                      owner: store.captureProfileOperation())
        XCTAssertEqual(poster.artwork, .poster)
        XCTAssertFalse(poster.barsTrimmed, "a poster's borders are part of it")
        XCTAssertEqual(poster.pixelWidth, 200)
        XCTAssertEqual(poster.pixelHeight, 300)
        XCTAssertEqual(poster.momentLabel, "Poster")
        XCTAssertFalse(poster.canPlayFromHere)
        XCTAssertEqual(poster.caption, "Dune (2016)")
        XCTAssertEqual(GalleryKind.of(poster), .poster)
        XCTAssertEqual(GalleryTransfer.fileBaseName(for: poster), "Dune (2016) Poster")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.stillThumbnailURL(id: poster.id).path))

        let frame = try await addStill(store)
        let groups = GalleryArrangement.groups(try store.galleryStills(in: .all), by: .film)
        XCTAssertEqual(groups.count, 2, "a poster sits with its film's frames: Dune and Arrival")
        XCTAssertEqual(GalleryKind.of(frame), .film)

        do {
            _ = try await store.addGalleryPoster(Data("not an image".utf8), capture: GalleryCapture(poster: details, imageURL: "x"),
                                                 owner: store.captureProfileOperation())
            XCTFail("an unreadable answer isn't filed")
        } catch {}
        XCTAssertEqual(try store.galleryStills(in: .all).count, 2)
    }

    /// Right-clicking a title page's backdrop or logo saved the poster.
    func testEachPictureOfATitleIsSavedAsItself() async throws {
        let store = LibraryStore(inMemory: true)
        let details = film("Dune", poster: "https://image.tmdb.org/t/p/w500/poster.jpg")
        let backdrop = try XCTUnwrap(ArtworkRequest(url: "https://image.tmdb.org/t/p/w1280/wide.jpg", headers: ["Referer": "https://p.invalid/"]))
        let logo = try XCTUnwrap(ArtworkRequest(url: "https://image.tmdb.org/t/p/w500/logo.png"))
        let owner = try store.captureProfileOperation()

        let wide = try await GalleryTransferService.file(.backdrop, from: backdrop, of: details, in: store, owner: owner) { candidates, headers in
            XCTAssertEqual(candidates, ["https://image.tmdb.org/t/p/original/wide.jpg", "https://image.tmdb.org/t/p/w1280/wide.jpg"],
                           "the backdrop at its largest size, never the poster")
            XCTAssertEqual(headers["Referer"], "https://p.invalid/")
            return GalleryFixture.letterboxed(width: 320, height: 180, top: 20, bottom: 20)
        }
        let mark = try await GalleryTransferService.file(.logo, from: logo, of: details, in: store, owner: owner) { candidates, _ in
            XCTAssertEqual(candidates.first, "https://image.tmdb.org/t/p/original/logo.png")
            return GalleryFixture.logo(width: 400, height: 100)
        }
        let poster = try await store.addGalleryPoster(GalleryFixture.png(width: 200, height: 300),
                                                      capture: GalleryCapture(poster: details, imageURL: "https://p.invalid/dune.jpg"),
                                                      owner: owner)

        let saved = try store.galleryStills(in: .all)
        XCTAssertEqual(Set(saved.map(\.id)), [wide.id, mark.id, poster.id], "none replaces another")
        XCTAssertEqual([wide, mark, poster].map(GalleryKind.of), [.backdrop, .logo, .poster])
        XCTAssertEqual([wide, mark, poster].map(\.momentLabel), ["Backdrop", "Title Logo", "Poster"])
        XCTAssertEqual(GalleryTransfer.fileBaseName(for: wide), "Dune (2016) Backdrop")
        XCTAssertEqual(GalleryTransfer.fileBaseName(for: mark), "Dune (2016) Title Logo")
        XCTAssertEqual([wide.pixelWidth, wide.pixelHeight], [320, 180], "a backdrop keeps its edges")
        XCTAssertFalse(wide.barsTrimmed)
        XCTAssertEqual([mark.pixelWidth, mark.pixelHeight], [400, 100])
        XCTAssertEqual(wide.posterURL, details.posterUrl, "the film's own poster stands for it in the details")
        XCTAssertFalse(wide.canPlayFromHere)
        XCTAssertEqual(GalleryArrangement.groups(saved, by: .film).count, 1, "all sit with their film")

        // The logo stays see-through, in the gallery's card copy too.
        for url in [store.stillImageURL(id: mark.id), store.stillThumbnailURL(id: mark.id)] {
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
            XCTAssertEqual(try XCTUnwrap(image.colorAt(x: 2, y: 2)).alphaComponent, 0, accuracy: 0.01, url.lastPathComponent)
            XCTAssertEqual(try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)).alphaComponent, 1, accuracy: 0.01)
        }
        XCTAssertFalse(mark.palette.isEmpty)
        XCTAssertTrue(mark.palette.allSatisfy { $0.hasPrefix("#F") }, "\(mark.palette): the see-through ground is no colour")
    }

    func testChosenStillsExportAsOneFolderAndCoversFollowTheirStills() async throws {
        let store = LibraryStore(inMemory: true, storeDirectory: try temporaryFolder())
        let first = try await addStill(store)
        let second = try await addStill(store, capture: GalleryCapture(details: film("Dune"), episode: nil, positionSeconds: 61))
        let one = try store.galleryExportPlan(stillIDs: [first.id])
        XCTAssertEqual(one.name, "Arrival (2016) 1.02.15", "one still names the folder")
        let plan = try store.galleryExportPlan(stillIDs: [second.id, first.id, second.id, UUID().uuidString])
        XCTAssertEqual(plan.name, "CloudStream Stills")
        XCTAssertEqual(plan.folders.map { $0.stills.map(\.id) }, [[second.id, first.id]], "in the order chosen, once each")
        XCTAssertTrue(plan.boards.isEmpty)
        XCTAssertThrowsError(try store.galleryExportPlan(stillIDs: [UUID().uuidString]))

        let destination = try temporaryFolder()
        let result = try await store.exportGalleryStills([first.id, second.id], to: destination)
        XCTAssertEqual(result.stills, 2)
        XCTAssertEqual(result.missing, 0)
        XCTAssertEqual(result.folder.lastPathComponent, "CloudStream Stills")

        let board = try store.createGalleryBoard(named: "Wides", parentID: nil)
        try store.setGalleryMembership(stillID: first.id, boardID: board, isMember: true)
        try store.setGalleryMembership(stillID: second.id, boardID: board, isMember: true)
        try store.setGalleryBoardCover(boardID: board, stillID: first.id)
        try store.setGalleryMembership(stillID: first.id, boardID: board, isMember: false)
        try store.setGalleryMembership(stillID: first.id, boardID: board, isMember: true)
        XCTAssertNil(try store.galleryBoard(id: board)?.pinnedCoverID, "taken off and put back, it is no longer the cover")
        try store.setGalleryBoardCover(boardID: board, stillID: second.id)
        try store.deleteGalleryStill(id: second.id)
        XCTAssertNil(try store.galleryBoard(id: board)?.pinnedCoverID)
        XCTAssertEqual(try store.galleryBoard(id: board)?.collageStillIDs, [first.id])
    }

    func testPickingStillsWithCommandAndShiftClicks() {
        let session = WindowSession()
        let sequence = ["a", "b", "c", "d", "e"]
        session.toggleStillSelection("b")
        XCTAssertEqual(session.selectedStills, ["b"])
        session.extendStillSelection(to: "d", in: sequence)
        XCTAssertEqual(session.selectedStills, ["b", "c", "d"])
        session.toggleStillSelection("c")
        XCTAssertEqual(session.selectedStills, ["b", "d"])
        session.extendStillSelection(to: "a", in: sequence)
        XCTAssertEqual(session.selectedStills, ["a", "b", "c", "d"], "from the last still clicked")
        session.navigateTo(.home)
        XCTAssertTrue(session.selectedStills.isEmpty, "another screen starts with nothing picked")
        session.extendStillSelection(to: "e", in: sequence)
        XCTAssertEqual(session.selectedStills, ["e"], "with no start, ⇧-click picks one")
    }

    func testOnlyTheViewsOfDeletedBoardsAreForgotten() {
        let suite = AppEnvironment.scratchDefaults(UUID().uuidString)!
        let preferences = UserPreferences(defaults: suite)
        // "other" is a board of another profile: this one's library can't tell it exists.
        preferences.galleryViewOptions = ["all": GalleryViewOptions(), "board:A": GalleryViewOptions(), "board:B": GalleryViewOptions(),
                                          "board:other": GalleryViewOptions()]
        preferences.forgetGalleryViewOptions(ofBoards: ["B", "never arranged"])
        XCTAssertEqual(Set(preferences.galleryViewOptions.keys), ["all", "board:A", "board:other"])
        XCTAssertEqual(Set(UserPreferences(defaults: suite).galleryViewOptions.keys), ["all", "board:A", "board:other"])
    }

    // MARK: - Viewer zoom

    func testZoomRunsFromTheFitToEightHundredPercent() {
        // A 4K frame in a 1600 × 900 view on a Retina screen.
        let wide = StillZoomMath.limits(image: CGSize(width: 3840, height: 1600), view: CGSize(width: 1600, height: 900),
                                        backingScale: 2)
        XCTAssertEqual(wide.fit, 1600.0 / 3840, accuracy: 0.0001, "the width decides a wide frame's fit")
        XCTAssertEqual(wide.actual, 0.5, "one still pixel per screen pixel")
        XCTAssertEqual(wide.minimum, wide.fit, accuracy: 0.0001, "zooming out stops at the fit")
        XCTAssertEqual(wide.maximum, 4, "800% on a 2× screen")
        XCTAssertEqual(StillZoomMath.detail(wide), 0.5, "a double-click shows actual pixels")
        XCTAssertEqual(StillZoomMath.percent(magnification: wide.actual, backingScale: 2), 100)
        XCTAssertEqual(StillZoomMath.percent(magnification: wide.maximum, backingScale: 2), 800)
        XCTAssertEqual(StillZoomMath.clamp(100, wide), wide.maximum)
        XCTAssertEqual(StillZoomMath.clamp(0, wide), wide.minimum)

        // A small poster shown larger than its pixels.
        let small = StillZoomMath.limits(image: CGSize(width: 300, height: 450), view: CGSize(width: 1200, height: 900),
                                         backingScale: 2)
        XCTAssertEqual(small.fit, 2, accuracy: 0.0001)
        XCTAssertEqual(small.minimum, 0.5, "it can go down to actual size")
        XCTAssertEqual(small.maximum, 4)
        XCTAssertEqual(StillZoomMath.detail(small), 4, "already past actual size, a double-click doubles the fit")

        let empty = StillZoomMath.limits(image: .zero, view: CGSize(width: 100, height: 100), backingScale: 0)
        XCTAssertEqual(empty.fit, 1)
        XCTAssertGreaterThanOrEqual(empty.maximum, empty.minimum)
        XCTAssertTrue(StillZoomMath.isClose(0.41666, 1600.0 / 3840))
        XCTAssertFalse(StillZoomMath.isClose(0.5, 0.41666))
    }

    func testGoingToAnotherScreenClosesAnOpenStill() async throws {
        let store = LibraryStore(inMemory: true)
        let still = try await addStill(store)
        let session = WindowSession()
        session.navigateTo(.gallery)
        session.open(still, in: [still.id], boardID: nil)
        XCTAssertEqual(session.openStill?.id, still.id)
        session.navigateTo(.home)
        XCTAssertNil(session.openStill, "⌘1 doesn't leave the still over Home")
    }
}
