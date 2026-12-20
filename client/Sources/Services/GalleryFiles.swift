import AppKit
import ImageIO
import Foundation

/// Where the shot gallery's images live (ADR-0024): one folder per profile
/// store, `<root>/<store name>/`, holding `<still id>.png` (the frame at its
/// full size) and `<still id>.thumb.jpg` (the card's smaller copy). The
/// folder is the app's own; nothing else writes there.
struct GalleryFiles: Sendable {
    let root: URL

    /// Application Support/CloudStream/Gallery, or under the isolated test
    /// root; `storeDirectory` keeps fixtures beside their stores.
    static func defaultRoot(storeDirectory: URL?) -> URL {
        if let storeDirectory { return storeDirectory.appendingPathComponent("Gallery", isDirectory: true) }
        if let isolated = AppEnvironment.directory("Gallery") { return isolated }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("CloudStream", isDirectory: true)
            .appendingPathComponent("Gallery", isDirectory: true)
    }

    /// Longest side of a card's copy, in pixels.
    static let thumbnailDimension = 960

    func folder(storeName: String) -> URL {
        root.appendingPathComponent(storeName, isDirectory: true)
    }

    func imageURL(stillID: String, storeName: String) -> URL {
        folder(storeName: storeName).appendingPathComponent(stillID).appendingPathExtension("png")
    }

    func thumbnailURL(stillID: String, storeName: String) -> URL {
        folder(storeName: storeName).appendingPathComponent(stillID + ".thumb").appendingPathExtension("jpg")
    }

    /// A still's ID must be a plain UUID: it names files in the folder.
    static func isValidStillID(_ id: String) -> Bool {
        UUID(uuidString: id) != nil
    }

    func prepareFolder(storeName: String) throws {
        try FileManager.default.createDirectory(at: folder(storeName: storeName), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// What a finished capture holds: its size after trimming, its main
    /// colours and whether black bars were cut away.
    struct Capture: Equatable, Sendable {
        var width: Int
        var height: Int
        /// 0xRRGGBB, most common first.
        var palette: [UInt32]
        var barsTrimmed: Bool
    }

    /// Trims a saved frame's black bars in place, writes a card-sized copy
    /// beside it and reads its palette. nil when the file is missing or not
    /// an image.
    /// - Parameter trimBars: false for a frame already trimmed (or kept
    ///   whole) where it was taken.
    static func finishCapture(imageURL: URL, thumbnailURL: URL, trimBars: Bool = true) -> Capture? {
        guard var data = try? Data(contentsOf: imageURL, options: .mappedIfSafe),
              let pixels = BoundedImageDecoder.sourcePixels(of: data), pixels > 0 else { return nil }
        var barsTrimmed = false
        // Untrimmed is still a good still: keep the original if the cut
        // copy can't be written.
        if trimBars, let trimmed = StillAnalysis.trimmedPNG(data), (try? trimmed.write(to: imageURL, options: .atomic)) != nil {
            data = trimmed
            barsTrimmed = true
        }
        guard let rendition = BoundedImageDecoder.decode(data, maxDimension: thumbnailDimension) else { return nil }
        let size = originalSize(of: data) ?? (rendition.pixelWidth, rendition.pixelHeight)
        // The card can always fall back to the full image.
        if let thumbnail = BoundedImageDecoder.encode(rendition.image) {
            try? thumbnail.write(to: thumbnailURL, options: .atomic)
        }
        let palette = rendition.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            .map { StillAnalysis.palette(of: $0) } ?? []
        return Capture(width: size.0, height: size.1, palette: palette, barsTrimmed: barsTrimmed)
    }

    private static func originalSize(of data: Data) -> (Int, Int)? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }

    /// Removes a still's image and its card copy.
    func removeFiles(stillID: String, storeName: String) {
        guard Self.isValidStillID(stillID) else { return }
        try? FileManager.default.removeItem(at: imageURL(stillID: stillID, storeName: storeName))
        try? FileManager.default.removeItem(at: thumbnailURL(stillID: stillID, storeName: storeName))
    }

    /// The still a gallery file belongs to: `<id>.png` or `<id>.thumb.jpg`;
    /// nil for any other name.
    static func stillID(ofFile name: String) -> String? {
        let id: Substring
        if name.hasSuffix(".thumb.jpg") { id = name.dropLast(".thumb.jpg".count) }
        else if name.hasSuffix(".png") { id = name.dropLast(".png".count) }
        else { return nil }
        return isValidStillID(String(id)) ? String(id) : nil
    }

    /// Removes the images of stills the gallery no longer has: a frame
    /// written as the player closed, or an import cut short by a quit
    /// (review 2026-12, M-2). Files written in the last `grace` seconds are
    /// kept, because a still's image is written before its row is saved;
    /// files that aren't a still's image are left alone.
    /// - Returns: how many files were removed.
    @discardableResult
    func prune(storeName: String, keeping ids: Set<String>, grace: TimeInterval = 600, now: Date = Date()) -> Int {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder(storeName: storeName),
                                                                       includingPropertiesForKeys: keys,
                                                                       options: [.skipsHiddenFiles]) else { return 0 }
        var removed = 0
        for file in files {
            guard let id = Self.stillID(ofFile: file.lastPathComponent), !ids.contains(id) else { continue }
            let values = try? file.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { continue }
            let modified = values?.contentModificationDate ?? .distantPast
            guard now.timeIntervalSince(modified) > grace else { continue }
            if (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
        }
        return removed
    }

    /// Removes a deleted profile's whole gallery folder.
    func removeFolder(storeName: String) {
        guard !storeName.isEmpty, storeName != ".", storeName != "..", !storeName.contains("/") else { return }
        try? FileManager.default.removeItem(at: folder(storeName: storeName))
    }

    /// Decodes a saved image for display, at most `maxDimension` on its
    /// longest side. Runs off the main thread.
    static func load(_ url: URL, maxDimension: Int) async -> NSImage? {
        await Task.detached(priority: .userInitiated) { () -> NSImage? in
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return BoundedImageDecoder.decode(data, maxDimension: maxDimension)?.image
        }.value
    }
}
