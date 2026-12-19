import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The shot gallery's folders on disk (ADR-0024, Part 3): exporting a board,
/// Unsorted or the whole gallery as a folder of PNGs with a manifest, and
/// reading images and exports back in. Plain files, so an export is useful
/// in Finder and another Mac can import it.
enum GalleryTransfer {
    static let manifestName = "CloudStream Gallery.json"
    static let format = "cloudstream-gallery"
    static let version = 1
    /// Most images one import takes.
    static let maxImportFiles = 2000
    /// Most boards one export may bring back.
    static let maxImportBoards = 2000
    /// Images the Mac reads that an import takes.
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "webp", "gif", "bmp"]

    // MARK: - Manifest

    /// Everything an export knows beyond its images, so another Mac can
    /// rebuild the boards, tags, palettes and credits.
    struct Manifest: Codable, Sendable, Equatable {
        var format: String
        var version: Int
        var exportedAt: Date
        var boards: [Board]
        var stills: [Still]

        struct Board: Codable, Sendable, Equatable {
            var id: String
            var name: String
            /// nil for a board at the top of the export.
            var parentID: String?
        }

        struct Still: Codable, Sendable, Equatable {
            var id: String
            /// Where its image sits inside the export folder.
            var file: String
            var capturedAt: Date
            var title: String
            var year: Int?
            var mediaType: String
            var posterURL: String?
            var providerName: String
            var providerID: String?
            var providerURL: String
            var episodeData: String?
            var season: Int?
            var episode: Int?
            var episodeName: String?
            var audio: String?
            var positionSeconds: Double
            var tags: [String]
            var palette: [String]
            var barsTrimmed: Bool
            var director: String
            var cinematographer: String
            /// Boards of this export the still is on.
            var boardIDs: [String]
        }
    }

    /// What an export writes: one folder per board (by path of names inside
    /// the export) with that board's stills, and the boards themselves.
    struct Plan: Sendable {
        struct Folder: Sendable {
            var path: [String]
            var stills: [GalleryStillSummary]
        }

        /// The export folder's name.
        var name: String
        var folders: [Folder]
        var boards: [Manifest.Board]
        /// Still ID to the boards of this export it is on.
        var memberships: [String: [String]]
    }

    struct ExportResult: Sendable {
        var folder: URL
        var stills: Int
        /// Stills whose image was missing.
        var missing: Int
    }

    struct ImportReport: Equatable, Sendable {
        var added = 0
        /// Already in the gallery.
        var alreadyHere = 0
        var unreadable = 0
        var boardsCreated = 0

        /// "Added 12 stills and 3 boards. 2 were already here."
        var summary: String {
            var sentences: [String] = []
            var counts = [added == 1 ? "1 still" : "\(added) stills"]
            if boardsCreated > 0 { counts.append(boardsCreated == 1 ? "1 board" : "\(boardsCreated) boards") }
            sentences.append("Added " + counts.joined(separator: " and ") + ".")
            if alreadyHere > 0 { sentences.append(alreadyHere == 1 ? "1 was already here." : "\(alreadyHere) were already here.") }
            if unreadable > 0 {
                sentences.append(unreadable == 1 ? "1 file couldn’t be read as an image." : "\(unreadable) files couldn’t be read as images.")
            }
            return sentences.joined(separator: " ")
        }
    }

    static func manifest(for plan: Plan, files: [String: String], exportedAt: Date) -> Manifest {
        var seen = Set<String>()
        let stills = plan.folders.flatMap(\.stills).filter { seen.insert($0.id).inserted }.compactMap { still -> Manifest.Still? in
            guard let file = files[still.id] else { return nil }
            return Manifest.Still(
                id: still.id, file: file, capturedAt: still.capturedAt, title: still.title, year: still.year,
                mediaType: still.mediaType, posterURL: still.posterURL, providerName: still.providerName,
                providerID: still.providerID, providerURL: still.providerURL, episodeData: still.episodeData,
                season: still.season, episode: still.episode, episodeName: still.episodeName, audio: still.audio,
                positionSeconds: still.positionSeconds, tags: still.tags, palette: still.palette,
                barsTrimmed: still.barsTrimmed, director: still.director, cinematographer: still.cinematographer,
                boardIDs: plan.memberships[still.id] ?? []
            )
        }
        return Manifest(format: format, version: version, exportedAt: exportedAt, boards: plan.boards, stills: stills)
    }

    static func encode(_ manifest: Manifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(manifest)
    }

    static func decode(_ data: Data) throws -> Manifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Manifest.self, from: data)
    }

    /// The manifest of an export folder; nil when the folder has none.
    static func readManifest(in folder: URL) throws -> Manifest? {
        let url = folder.appendingPathComponent(manifestName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try decode(Data(contentsOf: url))
    }

    /// A manifest's image path inside `folder`; nil when it would lead out of
    /// the folder.
    static func resolve(_ file: String, in folder: URL) -> URL? {
        let parts = file.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !file.hasPrefix("/"),
              !parts.contains(where: { $0 == ".." || $0 == "." || $0.isEmpty }) else { return nil }
        let url = parts.reduce(folder) { $0.appendingPathComponent($1) }
        let root = folder.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return path.hasPrefix(root.hasSuffix("/") ? root : root + "/") ? url : nil
    }

    // MARK: - Names

    /// "Arrival (2016) 1.02.15" ("Arrival (2016) Poster"), safe as a file name.
    static func fileBaseName(for still: GalleryStillSummary) -> String {
        let stamp = still.momentLabel.replacing(":", with: ".")
        return DownloadPolicy.sanitizedFileName("\(still.caption.replacing(" · ", with: " ")) \(stamp)")
    }

    /// `base` or "base 2", "base 3"… whichever `taken` doesn't hold (ignoring
    /// case); the answer is added to `taken`.
    static func unique(_ base: String, extension ext: String = "", taken: inout Set<String>) -> String {
        func name(_ counter: Int) -> String {
            let stem = counter == 1 ? base : "\(base) \(counter)"
            return ext.isEmpty ? stem : "\(stem).\(ext)"
        }
        var counter = 1
        while taken.contains(name(counter).lowercased()) { counter += 1 }
        taken.insert(name(counter).lowercased())
        return name(counter)
    }

    /// What an old CloudStream screenshot's name says: "Dark S1, E4 12.34"
    /// or "Arrival 1.02.15 2". Any other name is the title as it stands.
    struct ScreenshotName: Equatable, Sendable {
        var title: String
        var season: Int?
        var episode: Int?
        var positionSeconds: Double?
    }

    static func parseScreenshotName(_ base: String) -> ScreenshotName {
        let trimmed = base.trimmingCharacters(in: .whitespaces)
        let pattern = #"^(.+?)\s+(?:S(\d+), E(\d+)\s+|Episode (\d+)\s+)?(?:(\d+)\.)?(\d{1,2})\.(\d{2})(?: \d+)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) else {
            return ScreenshotName(title: trimmed.isEmpty ? "Image" : trimmed)
        }
        func group(_ index: Int) -> String? {
            guard let range = Range(match.range(at: index), in: trimmed) else { return nil }
            return String(trimmed[range])
        }
        let hours = group(5).flatMap(Int.init) ?? 0
        guard let title = group(1)?.trimmingCharacters(in: .whitespaces), !title.isEmpty,
              let minutes = group(6).flatMap(Int.init), let seconds = group(7).flatMap(Int.init),
              minutes < 60, seconds < 60 else {
            return ScreenshotName(title: trimmed.isEmpty ? "Image" : trimmed)
        }
        return ScreenshotName(title: title, season: group(2).flatMap(Int.init),
                              episode: group(3).flatMap(Int.init) ?? group(4).flatMap(Int.init),
                              positionSeconds: Double(hours * 3600 + minutes * 60 + seconds))
    }

    // MARK: - Files

    /// Copies the plan's images into a new folder inside `destination`,
    /// named after the plan ("Lighting 2" when "Lighting" is there), and
    /// writes the manifest beside them.
    static func write(_ plan: Plan, to destination: URL, imageURL: (String) -> URL,
                      exportedAt: Date = Date()) throws -> ExportResult {
        let manager = FileManager.default
        let existing = Set(((try? manager.contentsOfDirectory(atPath: destination.path)) ?? []).map { $0.lowercased() })
        var taken = existing
        let root = destination.appendingPathComponent(unique(DownloadPolicy.sanitizedFileName(plan.name), taken: &taken),
                                                      isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        // Folder path (by board names) to its place on disk and its relative path.
        var folders: [[String]: (url: URL, relative: [String])] = [[]: (root, [])]
        var namesTaken: [[String]: Set<String>] = [[]: [manifestName.lowercased()]]
        var files: [String: String] = [:]
        var missing = 0
        for folder in plan.folders.sorted(by: { $0.path.count < $1.path.count }) {
            var path: [String] = []
            for component in folder.path {
                let parent = path
                path.append(component)
                guard folders[path] == nil, let above = folders[parent] else { continue }
                var siblings = namesTaken[parent] ?? []
                let name = unique(DownloadPolicy.sanitizedFileName(component), taken: &siblings)
                namesTaken[parent] = siblings
                let url = above.url.appendingPathComponent(name, isDirectory: true)
                try manager.createDirectory(at: url, withIntermediateDirectories: false)
                folders[path] = (url, above.relative + [name])
                namesTaken[path] = []
            }
            guard let target = folders[folder.path] else { continue }
            var names = namesTaken[folder.path] ?? []
            for still in folder.stills {
                let source = imageURL(still.id)
                guard manager.fileExists(atPath: source.path) else {
                    if files[still.id] == nil { missing += 1 }
                    continue
                }
                let name = unique(fileBaseName(for: still), extension: "png", taken: &names)
                try manager.copyItem(at: source, to: target.url.appendingPathComponent(name))
                if files[still.id] == nil { files[still.id] = (target.relative + [name]).joined(separator: "/") }
            }
            namesTaken[folder.path] = names
        }
        let document = manifest(for: plan, files: files, exportedAt: exportedAt)
        try encode(document).write(to: root.appendingPathComponent(manifestName), options: .atomic)
        return ExportResult(folder: root, stills: document.stills.count, missing: missing)
    }

    /// The image files among `urls`, looking inside folders (not hidden
    /// files or packages), in name order, at most `maxImportFiles`.
    static func imageFiles(in urls: [URL]) -> [URL] {
        let manager = FileManager.default
        var found: [URL] = []
        func isImage(_ url: URL) -> Bool { imageExtensions.contains(url.pathExtension.lowercased()) }
        for url in urls {
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if !isDirectory.boolValue {
                if isImage(url) { found.append(url) }
                continue
            }
            guard let walker = manager.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            var inFolder: [URL] = []
            for case let file as URL in walker where isImage(file) {
                inFolder.append(file)
                if inFolder.count >= maxImportFiles { break }
            }
            found += inFolder.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            if found.count >= maxImportFiles { break }
        }
        return Array(found.prefix(maxImportFiles))
    }

    /// Writes the image at `source` as a PNG at `destination`, upright and at
    /// full size. false when it isn't an image the Mac can read, or is too
    /// large.
    static func copyAsPNG(from source: URL, to destination: URL) -> Bool {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, options) else { return false }
        return writePNG(from: imageSource, to: destination)
    }

    /// Image bytes from the network (a poster) written as a PNG, upright.
    static func writePNG(_ data: Data, to destination: URL) -> Bool {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let imageSource = CGImageSourceCreateWithData(data as CFData, options) else { return false }
        return writePNG(from: imageSource, to: destination)
    }

    private static func writePNG(from imageSource: CGImageSource, to destination: URL) -> Bool {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, options) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= BoundedImageDecoder.maxSourcePixels / height else { return false }
        let rendition = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, rendition),
              let data = StillAnalysis.png(image) else { return false }
        return (try? data.write(to: destination, options: .atomic)) != nil
    }

    /// When a file was made, for an imported still's date.
    static func creationDate(of url: URL) -> Date? {
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate
    }
}

extension GalleryCapture {
    /// A still as an export describes it. Downloads stay on the Mac they
    /// were made on, so it plays from its provider.
    init(manifest still: GalleryTransfer.Manifest.Still) {
        self.init(importedTitle: still.title, season: still.season, episode: still.episode,
                  positionSeconds: still.positionSeconds)
        year = still.year
        mediaType = still.mediaType
        posterURL = still.posterURL
        providerName = still.providerName
        providerID = still.providerID
        providerURL = still.providerURL
        episodeData = still.episodeData
        episodeName = still.episodeName
        audio = still.audio
    }
}
