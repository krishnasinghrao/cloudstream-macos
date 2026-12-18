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
    private func film(_ name: String = "Arrival", type: String = "Movie") -> DetailsDto {
        DetailsDto(provider: "P", providerId: "P-id", url: "https://p.invalid/\(name)", name: name, type: type,
                   posterUrl: nil, backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: 2016, durationMinutes: 116,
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
    }
}
