import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Where the posters a user chose live (ADR-0025): one folder per profile
/// store, `<root>/<store name>/`, holding `<id>.jpg` (the poster shown) and,
/// for a poster with no public address, `<id>.backup.jpg` (the smaller copy
/// a backup carries). The folder is the app's own: the artwork cache never
/// prunes it.
struct CustomPosterFiles: Sendable {
    let root: URL

    /// Application Support/CloudStream/Posters, or under the isolated test
    /// root; `storeDirectory` keeps fixtures beside their stores.
    static func defaultRoot(storeDirectory: URL?) -> URL {
        if let storeDirectory { return storeDirectory.appendingPathComponent("Posters", isDirectory: true) }
        if let isolated = AppEnvironment.directory("Posters") { return isolated }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("CloudStream", isDirectory: true)
            .appendingPathComponent("Posters", isDirectory: true)
    }

    func folder(storeName: String) -> URL {
        root.appendingPathComponent(storeName, isDirectory: true)
    }

    func imageURL(id: String, storeName: String) -> URL {
        folder(storeName: storeName).appendingPathComponent(id).appendingPathExtension("jpg")
    }

    func backupURL(id: String, storeName: String) -> URL {
        folder(storeName: storeName).appendingPathComponent(id + ".backup").appendingPathExtension("jpg")
    }

    func prepareFolder(storeName: String) throws {
        try FileManager.default.createDirectory(at: folder(storeName: storeName), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// Crops `data` to `crop` (fractions of the image, nil = whole), and
    /// writes the poster and, when asked, its backup copy. Returns false
    /// when `data` is not a readable image or a file can't be written.
    func write(_ data: Data, crop: CGRect?, id: String, storeName: String, backupCopy: Bool) -> Bool {
        guard UUID(uuidString: id) != nil,
              let poster = Self.render(data, crop: crop, maxDimension: CustomPosterPolicy.storedDimension,
                                       quality: CustomPosterPolicy.storedQuality) else { return false }
        guard (try? poster.write(to: imageURL(id: id, storeName: storeName), options: .atomic)) != nil else { return false }
        if backupCopy {
            // The backup copy is made from the kept poster, so both show the same crop.
            if let copy = Self.render(poster, crop: nil, maxDimension: CustomPosterPolicy.backupDimension,
                                      quality: CustomPosterPolicy.backupQuality) {
                try? copy.write(to: backupURL(id: id, storeName: storeName), options: .atomic)
            }
        }
        return true
    }

    /// Writes a poster restored from a backup copy as it is, once checked to
    /// be a readable image.
    func writeRestored(_ data: Data, id: String, storeName: String) -> Bool {
        guard UUID(uuidString: id) != nil, data.count <= CustomPosterPolicy.maxBackupImageBytes,
              let pixels = BoundedImageDecoder.sourcePixels(of: data), pixels > 0 else { return false }
        guard (try? data.write(to: imageURL(id: id, storeName: storeName), options: .atomic)) != nil else { return false }
        try? data.write(to: backupURL(id: id, storeName: storeName), options: .atomic)
        return true
    }

    /// The bytes a backup carries for a poster: its backup copy, else the
    /// poster itself when small enough.
    func backupData(id: String, storeName: String) -> Data? {
        for url in [backupURL(id: id, storeName: storeName), imageURL(id: id, storeName: storeName)] {
            if let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= CustomPosterPolicy.maxBackupImageBytes {
                return data
            }
        }
        return nil
    }

    func exists(id: String, storeName: String) -> Bool {
        FileManager.default.fileExists(atPath: imageURL(id: id, storeName: storeName).path)
    }

    /// Removes a poster and its backup copy.
    func remove(id: String, storeName: String) {
        guard UUID(uuidString: id) != nil else { return }
        try? FileManager.default.removeItem(at: imageURL(id: id, storeName: storeName))
        try? FileManager.default.removeItem(at: backupURL(id: id, storeName: storeName))
    }

    /// Removes a deleted profile's whole poster folder.
    func removeFolder(storeName: String) {
        guard !storeName.isEmpty, storeName != ".", storeName != "..", !storeName.contains("/") else { return }
        try? FileManager.default.removeItem(at: folder(storeName: storeName))
    }

    /// Removes files no title points to any more. Files written in the last
    /// `grace` seconds are kept: a poster is written before its title is
    /// saved.
    func prune(storeName: String, keeping ids: Set<String>, grace: TimeInterval = 600, now: Date = Date()) {
        let folder = folder(storeName: storeName)
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
                                                                         options: [.skipsHiddenFiles]) else { return }
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            let id = name.hasSuffix(".backup") ? String(name.dropLast(".backup".count)) : name
            guard !ids.contains(id) else { continue }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            guard now.timeIntervalSince(modified) > grace else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Decodes a kept poster for display, at most `maxDimension` on its
    /// longest side. Runs off the main thread.
    static func load(_ url: URL, maxDimension: Int) async -> NSImage? {
        await Task.detached(priority: .userInitiated) { () -> NSImage? in
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return BoundedImageDecoder.decode(data, maxDimension: maxDimension)?.image
        }.value
    }

    /// An image file's size in pixels, orientation applied, read from its
    /// header (review 2026-12, L-3: a small decode reported 1024 px for any
    /// large picture). nil when it isn't an image the Mac can read within
    /// the decoder's pixel budget.
    static func pixelSize(of data: Data) -> CGSize? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard BoundedImageDecoder.sourcePixels(of: data) != nil,
              let source = CGImageSourceCreateWithData(data as CFData, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        // EXIF orientations 5 to 8 turn the picture a quarter: width and
        // height swap once it is shown upright.
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    /// The image cropped and scaled to fit `maxDimension`, as an opaque JPEG.
    /// nil when it can't be read or written.
    static func render(_ data: Data, crop: CGRect?, maxDimension: Int, quality: CGFloat) -> Data? {
        guard let rendition = BoundedImageDecoder.decode(data, maxDimension: BoundedImageDecoder.maxRenditionDimension),
              let image = rendition.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var source = full
        if let crop {
            let unit = crop.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !unit.isNull, unit.width > 0, unit.height > 0 else { return nil }
            source = CGRect(x: unit.minX * full.width, y: unit.minY * full.height,
                            width: unit.width * full.width, height: unit.height * full.height).integral.intersection(full)
        }
        guard source.width >= 1, source.height >= 1, let cropped = image.cropping(to: source) else { return nil }
        let scale = min(1, CGFloat(maxDimension) / max(source.width, source.height))
        let width = max(1, Int((source.width * scale).rounded()))
        let height = max(1, Int((source.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        // Transparent parts become black, as on a dark card.
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let output = context.makeImage() else { return nil }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, output, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return encoded as Data
    }
}
