import CryptoKit
import Foundation

/// The subtitles a user picked for what they stream, one folder per film or
/// episode, so that the same file is never fetched twice:
/// `<root>/<title>/<file ID>/<release>.<language>.srt`. Each profile has a root
/// of its own, since a file's name says what was watched. For a downloaded video
/// a copy goes beside the video, where it belongs to it like the ones that
/// came with it.
struct SubtitleFiles: Sendable {
    let root: URL
    /// Films and episodes kept; the ones used longest ago go first.
    var limit = 500

    /// Application Support/CloudStream/Subtitles, or under the isolated test root.
    static var defaultRoot: URL {
        if let isolated = AppEnvironment.directory("Subtitles") { return isolated }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("CloudStream", isDirectory: true).appendingPathComponent("Subtitles", isDirectory: true)
    }

    /// A profile's files, in a folder with its library's name.
    static func forProfile(storeName: String) -> SubtitleFiles {
        _ = adopted
        return SubtitleFiles(root: defaultRoot.appendingPathComponent(storeName, isDirectory: true))
    }

    /// For a deleted profile, and one whose whole history is cleared.
    static func removeFolder(storeName: String) {
        guard !storeName.isEmpty, storeName != ".", storeName != "..", !storeName.contains("/") else { return }
        try? FileManager.default.removeItem(at: forProfile(storeName: storeName).root)
    }

    /// Once a launch, before the first use.
    private static let adopted: Void = adoptShared(in: defaultRoot)

    /// Up to 1.7.2 all profiles shared one folder. Nothing says whose a file
    /// was, so all go to the main profile: fetching them again would use up
    /// the day's downloads.
    static func adoptShared(in root: URL) {
        let manager = FileManager.default
        let shared = ((try? manager.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.count == 32 && $0.allSatisfy(\.isHexDigit) }
        guard !shared.isEmpty else { return }
        let main = root.appendingPathComponent(LibraryStore.defaultStoreName, isDirectory: true)
        try? manager.createDirectory(at: main, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for name in shared { try? manager.moveItem(at: root.appendingPathComponent(name), to: main.appendingPathComponent(name)) }
    }

    private func folder(_ key: String) -> URL {
        root.appendingPathComponent(String(SHA256.hash(data: Data(key.utf8)).hexString.prefix(32)), isDirectory: true)
    }

    /// The files saved for a title, the newest last.
    func saved(for key: String) -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: folder(key), includingPropertiesForKeys: [.creationDateKey],
                                                                    options: [.skipsHiddenFiles])) ?? []
        return folders.compactMap { folder -> (date: Date, file: URL)? in
            guard let fileID = Int(folder.lastPathComponent), let file = saved(fileID: fileID, for: key) else { return nil }
            return ((try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast, file)
        }.sorted { ($0.date, $0.file.path) < ($1.date, $1.file.path) }.map(\.file)
    }

    func saved(fileID: Int, for key: String) -> URL? {
        let folder = folder(key).appendingPathComponent(String(fileID), isDirectory: true)
        // By name: a listing spells the path its own way (/private/var for
        // /var), and the player tells files apart by their paths.
        return (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.filter { !$0.hasPrefix(".") }.min()
            .map { folder.appendingPathComponent($0) }
    }

    func save(_ checked: SubtitleText.Checked, of subtitle: FoundSubtitle, for key: String) throws -> URL {
        let folder = folder(key).appendingPathComponent(String(subtitle.fileID), isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent(DownloadPolicy.sanitizedFileName(subtitle.release))
            .appendingPathExtension(SubtitleLanguage.fileTag(subtitle.language)).appendingPathExtension(checked.fileExtension)
        try checked.data.write(to: file, options: .atomic)
        prune(keeping: self.folder(key))
        return file
    }

    // MARK: The last pick

    private func chosenNote(_ key: String) -> URL { folder(key).appendingPathComponent(".chosen") }

    /// The name of the file the user last turned on for this title.
    func chosen(for key: String) -> String? { try? String(contentsOf: chosenNote(key), encoding: .utf8) }

    /// nil: they turned on something else. Nothing is made for a title without files.
    func setChosen(_ name: String?, for key: String) {
        guard let name else {
            try? FileManager.default.removeItem(at: chosenNote(key))
            return
        }
        guard FileManager.default.fileExists(atPath: folder(key).path) else { return }
        try? Data(name.utf8).write(to: chosenNote(key), options: .atomic)
    }

    private func prune(keeping current: URL) {
        let titles = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                                                   options: [.skipsHiddenFiles])) ?? []
        guard titles.count > limit else { return }
        func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        let oldest = titles.filter { $0.lastPathComponent != current.lastPathComponent }.map { ($0, date($0)) }.sorted { $0.1 < $1.1 }
        for (title, _) in oldest.prefix(titles.count - limit) { try? FileManager.default.removeItem(at: title) }
    }

    /// Copies a subtitle beside a downloaded video as `<video>.<language>.srt`,
    /// numbered when another one has that name. The same text is not copied
    /// twice, and nothing is left beside a video that is gone.
    static func place(_ file: URL, beside video: URL) throws -> URL {
        let manager = FileManager.default
        guard manager.fileExists(atPath: video.path) else { throw CocoaError(.fileNoSuchFile) }
        let data = try Data(contentsOf: file)
        let language = file.deletingPathExtension().pathExtension
        let base = video.deletingPathExtension()
        for number in 1...99 {
            let name = number == 1 ? language : "\(language)_\(number)"
            let target = base.appendingPathExtension(name).appendingPathExtension(file.pathExtension)
            if manager.fileExists(atPath: target.path) {
                if (try? Data(contentsOf: target)) == data { return target }
                continue
            }
            try data.write(to: target, options: .atomic)
            guard manager.fileExists(atPath: video.path) else {
                try? manager.removeItem(at: target)
                throw CocoaError(.fileNoSuchFile)
            }
            return target
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

/// A fetched file comes from a stranger: it is kept only when it is text with
/// at least one timed line.
enum SubtitleText {
    struct Checked: Equatable, Sendable {
        let data: Data
        let fileExtension: String
    }

    static func check(_ data: Data) throws -> Checked {
        guard !data.isEmpty, data.count <= BoundedHTTPResource.subtitleBytes else { throw OpenSubtitlesError.notASubtitle }
        let text: String
        var kept = data
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let decoded = String(data: data, encoding: .utf16) {
            text = decoded
            kept = Data(decoded.utf8)
        } else if let decoded = String(data: data, encoding: .utf8) {
            text = decoded
        } else {
            // An old single-byte encoding, which the player works out itself.
            text = String(data: data, encoding: .isoLatin1) ?? ""
        }
        guard !text.contains("\0"),
              text.range(of: #"(\d{1,3}:)?\d{1,2}:\d{2}[,.]\d{1,3}[ \t]*-->[ \t]*(\d{1,3}:)?\d{1,2}:\d{2}[,.]\d{1,3}"#, options: .regularExpression) != nil else {
            throw OpenSubtitlesError.notASubtitle
        }
        let isWebVTT = text.drop { $0 == "\u{FEFF}" }.hasPrefix("WEBVTT")
        return Checked(data: kept, fileExtension: isWebVTT ? "vtt" : "srt")
    }
}
