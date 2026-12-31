import AppKit
import Foundation

/// Pictures the app keeps per profile: `<root>/<store name>/`. The shot
/// gallery's stills and the posters a user chose are kept this way.
protocol ProfileImageFolder: Sendable {
    static var folderName: String { get }
    var root: URL { get }
    /// What a file in the folder belongs to; nil for one that isn't ours.
    static func id(ofFile name: String) -> String?
}

extension ProfileImageFolder {
    /// Application Support/CloudStream/`folderName`, or under the isolated
    /// test root; `storeDirectory` keeps fixtures beside their stores.
    static func defaultRoot(storeDirectory: URL?) -> URL {
        storeDirectory?.appendingPathComponent(folderName, isDirectory: true) ?? AppEnvironment.supportDirectory(folderName)
    }

    func folder(storeName: String) -> URL {
        root.appendingPathComponent(storeName, isDirectory: true)
    }

    func prepareFolder(storeName: String) throws {
        try FileManager.default.createDirectory(at: folder(storeName: storeName), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// Removes a deleted profile's whole folder.
    func removeFolder(storeName: String) {
        guard !storeName.isEmpty, storeName != ".", storeName != "..", !storeName.contains("/") else { return }
        try? FileManager.default.removeItem(at: folder(storeName: storeName))
    }

    /// Removes the files of pictures the library no longer has: a frame
    /// written as the player closed, or an import cut short by a quit.
    /// Files written in the last `grace` seconds are kept, because a picture
    /// is written before its row is saved; files that aren't ours are left alone.
    /// - Returns: how many files were removed.
    @discardableResult
    func prune(storeName: String, keeping ids: Set<String>, grace: TimeInterval = 600, now: Date = Date()) -> Int {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder(storeName: storeName),
                                                                       includingPropertiesForKeys: keys,
                                                                       options: [.skipsHiddenFiles]) else { return 0 }
        var removed = 0
        for file in files {
            guard let id = Self.id(ofFile: file.lastPathComponent), !ids.contains(id) else { continue }
            let values = try? file.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { continue }
            let modified = values?.contentModificationDate ?? .distantPast
            guard now.timeIntervalSince(modified) > grace else { continue }
            if (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
        }
        return removed
    }

    /// Decodes a kept picture for display, at most `maxDimension` on its
    /// longest side. Runs off the main thread.
    static func load(_ url: URL, maxDimension: Int) async -> NSImage? {
        await Task.detached(priority: .userInitiated) { () -> NSImage? in
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return BoundedImageDecoder.decode(data, maxDimension: maxDimension)?.image
        }.value
    }
}
