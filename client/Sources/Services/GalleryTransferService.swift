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
        export(title: Self.exportTitle(scope), appState: appState) { destination in
            try await LibraryStore.shared.exportGallery(scope, to: destination)
        }
    }

    /// Writes the chosen stills as one folder, in the order given.
    func exportInteractively(stillIDs: [String], appState: AppState) {
        guard !stillIDs.isEmpty else { return }
        export(title: Self.exportTitle(stillCount: stillIDs.count), appState: appState) { destination in
            try await LibraryStore.shared.exportGalleryStills(stillIDs, to: destination)
        }
    }

    private func export(title: String, appState: AppState,
                        write: @escaping @MainActor (URL) async throws -> GalleryTransfer.ExportResult) {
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
        Task {
            defer { isBusy = false }
            do {
                let result = try await write(destination)
                var message = result.stills == 1 ? "Exported 1 still" : "Exported \(result.stills) stills"
                message += " to “\(result.folder.lastPathComponent)”."
                if result.missing > 0 {
                    message += result.missing == 1 ? " 1 image was missing." : " \(result.missing) images were missing."
                }
                appState.presentNotice(message)
                NSWorkspace.shared.activateFileViewerSelecting([result.folder])
            } catch {
                appState.presentError("Couldn’t export: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Posters

    /// Posters being saved, by address, so a second click waits for the first.
    private(set) var savingPosters: Set<String> = []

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
        guard !AppLock.shared.isLocked, let address = Self.posterKey(of: details),
              !savingPosters.contains(address) else { return }
        guard let owner = try? LibraryStore.shared.captureProfileOperation() else {
            appState.presentError("Couldn’t save the poster: the library isn’t available.")
            return
        }
        savingPosters.insert(address)
        let headers = details.posterHeaders
        Task {
            defer { savingPosters.remove(address) }
            do {
                let data: Data
                let imageURL: String
                if let chosen = try await LibraryStore.shared.chosenPosterForGallery(details) {
                    data = chosen.data
                    imageURL = chosen.imageURL
                } else {
                    data = try await Self.fetchPoster(GalleryPolicy.posterCandidates(address), headers: headers)
                    imageURL = address
                }
                _ = try await LibraryStore.shared.addGalleryPoster(data, capture: GalleryCapture(poster: details, imageURL: imageURL),
                                                                   owner: owner)
                appState.presentNotice("Poster of \(details.name) saved to the Gallery")
            } catch is CancellationError {
                return
            } catch {
                appState.presentError("Couldn’t save the poster of \(details.name). Check your connection and try again.")
            }
        }
    }

    /// The first candidate that answers with a readable image. Addresses are
    /// checked like any artwork: never this Mac or the local network.
    nonisolated static func fetchPoster(_ candidates: [String], headers: [String: String]?,
                                        session: URLSession = BoundedHTTPResource.session) async throws -> Data {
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
        Task {
            defer { isBusy = false }
            let store = LibraryStore.shared
            do {
                let report: GalleryTransfer.ImportReport
                if urls.count == 1, let manifest = try GalleryTransfer.readManifest(in: urls[0]) {
                    report = try await store.importGallery(manifest, from: urls[0], into: boardID, owner: owner)
                } else {
                    report = try await store.importGalleryImages(urls, onto: boardID, owner: owner)
                }
                if report.added == 0, report.alreadyHere == 0, report.unreadable == 0, report.boardsCreated == 0 {
                    appState.presentNotice("No images were found there.")
                } else {
                    appState.presentNotice(report.summary)
                }
            } catch is CancellationError {
                appState.presentError("The import stopped because the profile changed.")
            } catch is DecodingError {
                appState.presentError(LibraryStore.GalleryError.notAnExport.localizedDescription)
            } catch {
                appState.presentError("Couldn’t import: \(error.localizedDescription)")
            }
        }
    }
}
