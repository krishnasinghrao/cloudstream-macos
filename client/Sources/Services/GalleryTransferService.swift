import AppKit
import Foundation
import UniformTypeIdentifiers

/// The gallery's Export and Import panels (ADR-0024, Part 3). One transfer
/// runs at a time; the menus are off while it does.
@MainActor
@Observable
final class GalleryTransferService {
    static let shared = GalleryTransferService()

    private(set) var isBusy = false

    /// The transfer under way, for the Gallery's progress bar (review
    /// 2026-12, L-5).
    struct Progress: Equatable {
        /// "Exporting" or "Importing".
        var verb: String
        var done: Int
        var total: Int
        var cancelling = false

        /// "Exporting 12 of 340 stills…"
        var label: String {
            guard !cancelling else { return "Stopping…" }
            guard total > 0 else { return "\(verb)…" }
            return "\(verb) \(min(done, total)) of \(total) \(total == 1 ? "still" : "stills")…"
        }

        var fraction: Double { total > 0 ? Double(min(done, total)) / Double(total) : 0 }
    }

    private(set) var progress: Progress?
    @ObservationIgnored private var transfer: Task<Void, Never>?

    /// Stops the transfer under way: an export leaves nothing behind, an
    /// import keeps what it already added.
    func cancel() {
        guard transfer != nil, progress?.cancelling == false else { return }
        progress?.cancelling = true
        transfer?.cancel()
    }

    /// Stops the transfer for a quit. The caller waits for its task: until that
    /// ended, a part of the export lies in the folder the user chose.
    func stopForQuit() -> Task<Void, Never>? {
        transfer?.cancel()
        return transfer
    }

    /// Progress reported from any thread; a late report never moves it back.
    nonisolated private func report(_ done: Int, _ total: Int) {
        Task { @MainActor in
            guard var current = self.progress else { return }
            current.done = max(current.done, done)
            current.total = total
            self.progress = current
        }
    }

    /// "Export Board…", "Export Stills Not on a Board…" or "Export Gallery…".
    static func exportTitle(_ scope: GalleryScope) -> String {
        switch scope {
        case .all: return "Export Gallery…"
        case .unsorted: return "Export Stills Not on a Board…"
        case .board: return "Export Board…"
        }
    }

    /// "Export Still…" or "Export 3 Stills…".
    static func exportTitle(stillCount: Int) -> String {
        stillCount == 1 ? "Export Still…" : "Export \(stillCount) Stills…"
    }

    /// Asks where to put the folder, then writes `scope` there as PNGs with
    /// a gallery file another Mac can import.
    func exportInteractively(_ scope: GalleryScope, appState: AppState) {
        export(title: Self.exportTitle(scope), appState: appState) { destination, progress in
            try await LibraryStore.shared.exportGallery(scope, to: destination, progress: progress)
        }
    }

    /// Writes the chosen stills as one folder, in the order given.
    func exportInteractively(stillIDs: [String], appState: AppState) {
        guard !stillIDs.isEmpty else { return }
        export(title: Self.exportTitle(stillCount: stillIDs.count), appState: appState) { destination, progress in
            try await LibraryStore.shared.exportGalleryStills(stillIDs, to: destination, progress: progress)
        }
    }

    private func export(title: String, appState: AppState,
                        write: @escaping @MainActor (URL, @escaping @Sendable (Int, Int) -> Void) async throws
                            -> GalleryTransfer.ExportResult) {
        guard !isBusy, !AppLock.shared.isLocked else { return }
        let panel = NSOpenPanel()
        panel.title = title.replacing("…", with: "")
        panel.message = "Choose where to put the folder of stills. Import it on another Mac to bring back its boards and tags."
        panel.prompt = "Export Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        let owner = try? LibraryStore.shared.captureProfileOperation()
        let lock = AppLock.shared.generation
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        guard AppLock.shared.generation == lock, let owner, LibraryStore.shared.owns(owner) else {
            appState.presentError("The gallery changed while you chose a folder, so nothing was exported.")
            return
        }
        isBusy = true
        progress = Progress(verb: "Exporting", done: 0, total: 0)
        transfer = Task {
            defer { finishTransfer() }
            do {
                let result = try await write(destination) { [weak self] done, total in self?.report(done, total) }
                var message = result.stills == 1 ? "Exported 1 still" : "Exported \(result.stills) stills"
                message += " to “\(result.folder.lastPathComponent)”."
                if result.missing > 0 {
                    message += result.missing == 1 ? " 1 image was missing." : " \(result.missing) images were missing."
                }
                appState.presentNotice(message)
                NSWorkspace.shared.activateFileViewerSelecting([result.folder])
            } catch is CancellationError {
                appState.presentNotice("Export stopped. Nothing was saved.")
            } catch {
                appState.presentError("Couldn’t export: \(error.localizedDescription)")
            }
        }
    }

    private func finishTransfer() {
        isBusy = false
        progress = nil
        transfer = nil
    }

    // MARK: - Posters, backdrops and title logos

    /// Pictures being saved, so a second click waits for the first. By kind
    /// as well as address: a provider can give one address for two of them.
    private var saving: Set<String> = []

    private static func savingKey(_ artwork: TitleArtwork, _ address: String) -> String { artwork.rawValue + "|" + address }

    func isSaving(_ artwork: TitleArtwork, address: String) -> Bool { saving.contains(Self.savingKey(artwork, address)) }

    /// The poster Save Poster to Gallery saves: the one the user chose
    /// (ADR-0025), else the provider's. nil when the title has neither.
    static func posterKey(of details: DetailsDto) -> String? {
        if let chosen = LibraryStore.shared.customPoster(for: details) { return chosen }
        guard let address = details.posterUrl, !address.isEmpty else { return nil }
        return address
    }

    /// Saves a title's poster to the gallery at the largest size its host
    /// offers: the poster the user chose, when there is one.
    func savePoster(of details: DetailsDto, appState: AppState) {
        guard let address = Self.posterKey(of: details) else { return }
        save(.poster, address: address, of: details, appState: appState) { owner in
            let data: Data
            let imageURL: String
            if let chosen = try await LibraryStore.shared.chosenPosterForGallery(details) {
                data = chosen.data
                imageURL = chosen.imageURL
            } else {
                data = try await Self.fetchPoster(GalleryPolicy.posterCandidates(address), headers: details.posterHeaders)
                imageURL = address
            }
            _ = try await LibraryStore.shared.addGalleryPoster(data, capture: GalleryCapture(poster: details, imageURL: imageURL),
                                                               owner: owner)
        }
    }

    /// Saves a title's backdrop or logo, as a title page shows it, at the
    /// largest size its host offers.
    func save(_ artwork: TitleArtwork, from request: ArtworkRequest, of details: DetailsDto, appState: AppState) {
        save(artwork, address: request.url, of: details, appState: appState) { owner in
            _ = try await Self.file(artwork, from: request, of: details, in: .shared, owner: owner)
        }
    }

    /// Fetches the picture `request` shows and adds it to the gallery.
    static func file(_ artwork: TitleArtwork, from request: ArtworkRequest, of details: DetailsDto,
                     in store: LibraryStore, owner: LibraryStore.ProfileOperationContext,
                     fetch: @Sendable ([String], [String: String]) async throws -> Data = {
                         try await GalleryTransferService.fetchPoster($0, headers: $1)
                     }) async throws -> GalleryStillSummary {
        let data = try await fetch(GalleryPolicy.posterCandidates(request.url), request.headers)
        return try await store.addGalleryPoster(data, capture: GalleryCapture(artwork: artwork, of: details), owner: owner)
    }

    /// Runs one save at a time per picture, and says how it went.
    private func save(_ artwork: TitleArtwork, address: String, of details: DetailsDto, appState: AppState,
                      write: @escaping @MainActor (LibraryStore.ProfileOperationContext) async throws -> Void) {
        let key = Self.savingKey(artwork, address)
        guard !AppLock.shared.isLocked, !saving.contains(key) else { return }
        let name = artwork.rawValue.lowercased()
        guard let owner = try? LibraryStore.shared.captureProfileOperation() else {
            appState.presentError("Couldn’t save the \(name): the library isn’t available.")
            return
        }
        saving.insert(key)
        Task {
            defer { saving.remove(key) }
            do {
                try await write(owner)
                appState.presentNotice("\(name.prefix(1).uppercased() + name.dropFirst()) of \(details.name) saved to the Gallery")
            } catch is CancellationError {
                return
            } catch {
                appState.presentError("Couldn’t save the \(name) of \(details.name). Check your connection and try again.")
            }
        }
    }

    /// The first candidate that answers with a readable image. Fetched like
    /// any artwork: through the engine's proxy, never this Mac or the local
    /// network (`ArtworkEgress`).
    nonisolated static func fetchPoster(_ candidates: [String], headers: [String: String]?,
                                        session: URLSession? = nil) async throws -> Data {
        var lastError: Error = LibraryStore.GalleryError.imageUnreadable
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            for (field, value) in ImageCache.sanitizedHeaders(headers) {
                request.setValue(value, forHTTPHeaderField: field)
            }
            do {
                let data = try await BoundedHTTPResource.load(request, maxBytes: BoundedHTTPResource.imageBytes,
                                                              acceptsContentType: { ImageCache.acceptsImageType($0) },
                                                              session: session)
                if let pixels = BoundedImageDecoder.sourcePixels(of: data), pixels > 0 { return data }
                lastError = LibraryStore.GalleryError.imageUnreadable
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        throw lastError
    }

    /// Asks for images, folders of images or a gallery export, and files
    /// them in Unsorted or on `boardID`. An export brings its boards back
    /// (inside `boardID` when given).
    func importInteractively(onto boardID: String?, appState: AppState) {
        guard !isBusy, !AppLock.shared.isLocked else { return }
        let panel = NSOpenPanel()
        panel.title = "Import Stills"
        panel.message = "Choose images, a folder of old screenshots, or a gallery folder exported from CloudStream."
        panel.prompt = "Import"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .folder]
        panel.directoryURL = appState.preferences.screenshotDirectory
        let owner = try? LibraryStore.shared.captureProfileOperation()
        let lock = AppLock.shared.generation
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        guard AppLock.shared.generation == lock, let owner, LibraryStore.shared.owns(owner) else {
            appState.presentError("The gallery changed while you chose what to import, so nothing was imported.")
            return
        }
        isBusy = true
        progress = Progress(verb: "Importing", done: 0, total: 0)
        transfer = Task {
            defer { finishTransfer() }
            let store = LibraryStore.shared
            let update: (Int, Int) -> Void = { [weak self] done, total in self?.report(done, total) }
            do {
                let report: GalleryTransfer.ImportReport
                // Read off the main thread, and refused when too large.
                let folder = urls.count == 1 ? urls[0] : nil
                let manifest = try await Task.detached(priority: .userInitiated) { () throws -> GalleryTransfer.Manifest? in
                    guard let folder else { return nil }
                    return try GalleryTransfer.readManifest(in: folder)
                }.value
                if let folder, let manifest {
                    report = try await store.importGallery(manifest, from: folder, into: boardID, owner: owner, progress: update)
                } else {
                    report = try await store.importGalleryImages(urls, onto: boardID, owner: owner, progress: update)
                }
                if !report.stopped, report.added == 0, report.alreadyHere == 0, report.unreadable == 0, report.boardsCreated == 0 {
                    appState.presentNotice("No images were found there.")
                } else {
                    appState.presentNotice(report.summary)
                }
            } catch is CancellationError {
                appState.presentError(Task.isCancelled ? "The import stopped." : "The import stopped because the profile changed.")
            } catch is DecodingError {
                appState.presentError(LibraryStore.GalleryError.notAnExport.localizedDescription)
            } catch {
                appState.presentError("Couldn’t import: \(error.localizedDescription)")
            }
        }
    }
}
