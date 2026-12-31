import AppKit
import Foundation

/// Where the shot gallery's images live (ADR-0024): one folder per profile
/// store, `<root>/<store name>/`, holding `<still id>.png` (the frame at its
/// full size) and `<still id>.thumb.jpg` (the card's smaller copy). The
/// folder is the app's own; nothing else writes there.
struct GalleryFiles: ProfileImageFolder {
    static let folderName = "Gallery"
    let root: URL

    /// Longest side of a card's copy, in pixels.
    static let thumbnailDimension = 960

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
        let size = BoundedImageDecoder.pixelSize(of: data) ?? CGSize(width: rendition.pixelWidth, height: rendition.pixelHeight)
        // The card can always fall back to the full image.
        if let thumbnail = BoundedImageDecoder.encode(rendition.image) {
            try? thumbnail.write(to: thumbnailURL, options: .atomic)
        }
        let palette = rendition.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            .map { StillAnalysis.palette(of: $0) } ?? []
        return Capture(width: Int(size.width), height: Int(size.height), palette: palette, barsTrimmed: barsTrimmed)
    }

    /// Removes a still's image and its card copy.
    func removeFiles(stillID: String, storeName: String) {
        guard Self.isValidStillID(stillID) else { return }
        try? FileManager.default.removeItem(at: imageURL(stillID: stillID, storeName: storeName))
        try? FileManager.default.removeItem(at: thumbnailURL(stillID: stillID, storeName: storeName))
    }

    /// The still a gallery file belongs to: `<id>.png` or `<id>.thumb.jpg`;
    /// nil for any other name.
    static func id(ofFile name: String) -> String? {
        let id: Substring
        if name.hasSuffix(".thumb.jpg") { id = name.dropLast(".thumb.jpg".count) }
        else if name.hasSuffix(".png") { id = name.dropLast(".png".count) }
        else { return nil }
        return isValidStillID(String(id)) ? String(id) : nil
    }
}
