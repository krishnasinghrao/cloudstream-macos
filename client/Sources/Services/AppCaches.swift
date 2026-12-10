import Foundation

/// Everything Settings ▸ Storage ▸ Clear All removes: regenerable data only. Video is
/// never cached on disk (mpv buffers in memory per session); downloads,
/// installed extensions and the library are user data and are not touched.
@MainActor
enum AppCaches {
    static func clearAll() {
        clearArtwork()
        clearSavedPages()
        // Responses cached by URLSession.shared (e.g. search suggestions).
        if !AppEnvironment.isIsolated() { URLCache.shared.removeAllCachedResponses() }
    }

    // Settings ▸ Storage (PERF-05): each cache on its own.

    static func artworkBytes() async -> Int64 { await ImageCache.shared.diskUsageBytes() }

    static func clearArtwork() { ImageCache.shared.clearAll() }

    /// Saved Home pages (PERF-02) and info pages (PERF-03).
    static func savedPagesBytes() async -> Int64 {
        let home = await DiscoverStore.shared.savedBytes()
        let details = await AppState.shared.savedDetailsBytes()
        return home + details
    }

    /// What Home and open info pages show stays until they reload.
    static func clearSavedPages() {
        DiscoverStore.shared.clearSaved()
        AppState.shared.clearSavedDetails()
    }

    /// Downloaded videos with their partial files and subtitles; read-only.
    static func downloadsBytes() async -> Int64 {
        let destinations = LibraryStore.shared.readForDisplay(or: [], { try LibraryStore.shared.downloadRecords() }).map(\.destinationURL)
        return await Task.detached(priority: .utility) { downloadFilesBytes(for: destinations) }.value
    }

    nonisolated static func downloadFilesBytes(for destinations: [URL]) -> Int64 {
        DownloadedFiles.files(for: destinations).reduce(0) { $0 + fileBytes($1) }
    }

    /// The library, history and settings stores of every profile; read-only.
    static func libraryBytes() async -> Int64 {
        guard !AppEnvironment.isIsolated(),
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return 0 }
        return await Task.detached(priority: .utility) { libraryStoreBytes(in: support) }.value
    }

    nonisolated static func libraryStoreBytes(in directory: URL) -> Int64 {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var total: Int64 = 0
        for name in names where UninstallFootprint.isLibraryStoreName(name) {
            let url = directory.appendingPathComponent(name)
            total += fileBytes(url)
            // Store support folders (`_SUPPORT`) hold external blobs.
            let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [], errorHandler: nil)
            while let child = walker?.nextObject() as? URL { total += fileBytes(child) }
        }
        return total
    }

    nonisolated private static func fileBytes(_ url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true else { return 0 }
        return Int64(values.fileSize ?? 0)
    }
}
