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

    /// Asks where to put the folder, then writes `scope` there as PNGs with
    /// a gallery file another Mac can import.
    func exportInteractively(_ scope: GalleryScope, appState: AppState) {
        guard !isBusy, !AppLock.shared.isLocked else { return }
        let panel = NSOpenPanel()
        panel.title = Self.exportTitle(scope).replacing("…", with: "")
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
                let result = try await LibraryStore.shared.exportGallery(scope, to: destination)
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
