import SwiftUI

// MARK: - Board editing (ADR-0024)

/// What the board name sheet does when confirmed.
struct BoardEditorRequest: Identifiable {
    enum Mode {
        /// A new board inside `parentID` (nil: the top level); the still
        /// `adding` goes on it straight away (Add to Board ▸ New Board…).
        case create(parentID: String?, adding: String?)
        case rename(boardID: String, currentName: String)
    }

    let id = UUID()
    let mode: Mode
}

/// Drag payloads for stills and boards: plain strings, so they never read
/// as files.
enum GalleryDrag {
    static let prefix = "cloudstream-still:"
    static let boardPrefix = "cloudstream-board:"

    static func payload(_ stillID: String) -> String { prefix + stillID }

    static func boardPayload(_ boardID: String) -> String { boardPrefix + boardID }

    static func boardIDs(_ items: [String]) -> [String] {
        items.compactMap { item in
            guard item.hasPrefix(boardPrefix) else { return nil }
            let id = String(item.dropFirst(boardPrefix.count))
            return id.isEmpty || id.count > 64 ? nil : id
        }
    }

    /// A board dropped on a board beside it takes that board's place.
    /// Returns false for a board from elsewhere: Move To files it inside.
    @MainActor
    static func place(_ boardID: String, at target: GalleryBoardSummary) -> Bool {
        guard boardID != target.id, !AppLock.shared.isLocked else { return false }
        let store = LibraryStore.shared
        let siblings = store.readForDisplay(or: [], { try store.galleryBoards(parentID: target.parentID) })
        guard let from = siblings.firstIndex(where: { $0.id == boardID }),
              let to = siblings.firstIndex(where: { $0.id == target.id }) else { return false }
        return store.perform {
            try store.moveGalleryBoards(parentID: target.parentID, fromOffsets: IndexSet(integer: from),
                                        toOffset: to > from ? to + 1 : to)
        }
    }

    static func stillIDs(_ items: [String]) -> [String] {
        items.compactMap { item in
            guard item.hasPrefix(prefix) else { return nil }
            let id = String(item.dropFirst(prefix.count))
            return GalleryFiles.isValidStillID(id) ? id : nil
        }
    }

    /// Puts dropped stills on a board. Returns whether any was a still.
    @MainActor
    static func drop(_ items: [String], on board: GalleryBoardSummary) -> Bool {
        let ids = stillIDs(items)
        guard !ids.isEmpty, !AppLock.shared.isLocked else { return false }
        let store = LibraryStore.shared
        return store.perform {
            for id in ids { try store.setGalleryMembership(stillID: id, boardID: board.id, isMember: true) }
        }
    }
}

/// Names a new board or renames one. Validation errors stay in the sheet.
struct BoardEditorSheet: View {
    let request: BoardEditorRequest
    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var failure: String?
    @FocusState private var nameFocused: Bool

    private var isRename: Bool {
        if case .rename = request.mode { return true }
        return false
    }

    private var parentName: String? {
        guard case .create(let parentID?, _) = request.mode else { return nil }
        return LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.galleryBoard(id: parentID) })?.name
    }

    private var heading: String {
        if isRename { return "Rename Board" }
        return parentName.map { "New Board in “\($0)”" } ?? "New Board"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(heading).font(.headline)
            TextField("Name", text: $name, prompt: Text("Night Interiors"))
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onSubmit(save)
                .onChange(of: name) { failure = nil }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
            } else if !isRename {
                Text("Boards hold the stills you choose, and can hold boards of their own. A still can sit on as many boards as you like.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isRename ? "Rename" : "Create", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(GalleryPolicy.normalizedName(name) == nil)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear {
            if case .rename(_, let currentName) = request.mode { name = currentName }
            nameFocused = true
        }
        .onChange(of: ProfileStore.shared.activeID) { dismiss() }
        .onChange(of: AppLock.shared.isLocked) { _, locked in if locked { dismiss() } }
    }

    private func save() {
        guard let normalized = GalleryPolicy.normalizedName(name) else { return }
        let store = LibraryStore.shared
        do {
            switch request.mode {
            case .rename(let boardID, _):
                try store.renameGalleryBoard(id: boardID, to: name)
            case .create(let parentID, let stillID):
                let boardID = try store.createGalleryBoard(named: name, parentID: parentID)
                if let stillID {
                    try store.setGalleryMembership(stillID: stillID, boardID: boardID, isMember: true)
                    appState.presentNotice("Added to “\(normalized)”")
                } else if parentID == nil {
                    windowSession.navigateTo(.board(boardID))
                }
            }
            dismiss()
        } catch {
            failure = error.localizedDescription
        }
    }
}

extension View {
    /// The board sheet and the delete confirmations for one window.
    func boardEditing(_ windowSession: WindowSession) -> some View {
        modifier(BoardEditing(windowSession: windowSession))
    }
}

private struct BoardEditing: ViewModifier {
    @Bindable var windowSession: WindowSession

    func body(content: Content) -> some View {
        content
            .sheet(item: $windowSession.boardEditor) { request in
                // Applied outside the window's own environment modifier.
                BoardEditorSheet(request: request)
                    .environment(windowSession)
            }
            .confirmationDialog(
                windowSession.boardToDelete.map { "Delete “\($0.name)”?" } ?? "",
                isPresented: Binding(get: { windowSession.boardToDelete != nil },
                                     set: { if !$0 { windowSession.boardToDelete = nil } }),
                presenting: windowSession.boardToDelete,
            ) { board in
                Button("Delete Board", role: .destructive) {
                    let store = LibraryStore.shared
                    let before = try? store.galleryBoardTree().map(\.id)
                    guard store.perform({ try store.deleteGalleryBoard(id: board.id) }) else { return }
                    // The remembered views of this board and of those inside it.
                    var deleted: Set = [board.id]
                    if let before, let after = try? store.galleryBoardTree().map(\.id) {
                        deleted.formUnion(Set(before).subtracting(after))
                    }
                    UserPreferences.shared.forgetGalleryViewOptions(ofBoards: deleted)
                    // The board on screen may have been inside the one deleted.
                    if case .board(let shown) = windowSession.selection,
                       store.readForDisplay(or: nil, { try store.galleryBoard(id: shown) }) == nil {
                        windowSession.navigateTo(.gallery)
                        UserPreferences.shared.galleryViewOptions[GalleryViewOptions.key(boardID: nil), default: GalleryViewOptions()].section = .boards
                    }
                }
            } message: { board in
                Text(board.boardCount > 0
                    ? "The boards inside it go too. Its stills stay in the gallery."
                    : "Its stills stay in the gallery.")
            }
            .confirmationDialog(
                windowSession.stillToDelete.map { "Delete this still from \($0.title)?" } ?? "",
                isPresented: Binding(get: { windowSession.stillToDelete != nil },
                                     set: { if !$0 { windowSession.stillToDelete = nil } }),
                presenting: windowSession.stillToDelete,
            ) { still in
                Button("Delete Still", role: .destructive) {
                    guard LibraryStore.shared.perform({ try LibraryStore.shared.deleteGalleryStill(id: still.id) }) else { return }
                    if windowSession.openStill?.id == still.id { windowSession.openStill = nil }
                    windowSession.selectedStills.remove(still.id)
                }
            } message: { _ in
                Text("The image is removed from the gallery and every board.")
            }
    }
}

// MARK: - Add to Board

/// "Add to Board" submenu for a still: every board, nested ones indented,
/// with a checkmark where the still already is, and New Board… where the
/// window can show the sheet.
struct AddToBoardMenu: View {
    let stillID: String
    /// Nil where no board sheet can open (the player window).
    var onNewBoard: (() -> Void)? = nil
    /// Runs once the still is on a board: the player hides its button then
    /// (review 2026-12, L-11).
    var onFiled: (() -> Void)? = nil

    var body: some View {
        Menu {
            let store = LibraryStore.shared
            let boards = store.readForDisplay(or: [], { try store.galleryBoardTree() })
            let member = store.readForDisplay(or: [], { try store.galleryBoardIDs(containingStill: stillID) })
            ForEach(boards) { board in
                Toggle(String(repeating: "    ", count: board.depth) + board.name, isOn: Binding(
                    get: { member.contains(board.id) },
                    set: { isMember in
                        let saved = store.perform { try store.setGalleryMembership(stillID: stillID, boardID: board.id, isMember: isMember) }
                        if saved, isMember { onFiled?() }
                    },
                ))
            }
            if boards.isEmpty, onNewBoard == nil {
                Text("Make boards in the Gallery")
            }
            if let onNewBoard {
                if !boards.isEmpty { Divider() }
                Button("New Board…", action: onNewBoard)
            }
        } label: {
            Label("Add to Board", systemImage: "square.grid.2x2")
        }
        .disabled(AppLock.shared.isLocked)
    }
}

/// "Move To" submenu for a board: the top level and every board it may go
/// into (not itself or one of its own boards).
struct MoveBoardMenu: View {
    let board: GalleryBoardSummary

    var body: some View {
        Menu("Move To") {
            let store = LibraryStore.shared
            let tree = store.readForDisplay(or: [], { try store.galleryBoardTree() })
            Button("Top Level") {
                store.perform { try store.moveGalleryBoard(id: board.id, toParent: nil) }
            }
            .disabled(board.parentID == nil)
            let targets = Self.targets(in: tree, moving: board.id)
            if !targets.isEmpty { Divider() }
            ForEach(targets) { target in
                Button(String(repeating: "    ", count: target.depth) + target.name) {
                    store.perform { try store.moveGalleryBoard(id: board.id, toParent: target.id) }
                }
                .disabled(target.id == board.parentID)
            }
        }
        .disabled(AppLock.shared.isLocked)
    }

    /// The tree without the board and everything inside it. The tree is
    /// depth-first, so a board's own boards follow it until the depth
    /// returns to its own.
    static func targets(in tree: [GalleryBoardSummary], moving id: String) -> [GalleryBoardSummary] {
        var result: [GalleryBoardSummary] = []
        var skipBelow: Int?
        for board in tree {
            if let depth = skipBelow {
                if board.depth > depth { continue }
                skipBelow = nil
            }
            if board.id == id { skipBelow = board.depth; continue }
            result.append(board)
        }
        return result
    }
}

/// The context menu shared by a board's sidebar row, card and header.
struct BoardActions: View {
    let board: GalleryBoardSummary
    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState

    var body: some View {
        Button("New Board Inside…") {
            windowSession.boardEditor = BoardEditorRequest(mode: .create(parentID: board.id, adding: nil))
        }
        Button("Rename…") {
            windowSession.boardEditor = BoardEditorRequest(mode: .rename(boardID: board.id, currentName: board.name))
        }
        MoveBoardMenu(board: board)
        if board.pinnedCoverID != nil {
            Button("Use Newest Stills as Cover") {
                LibraryStore.shared.perform { try LibraryStore.shared.setGalleryBoardCover(boardID: board.id, stillID: nil) }
            }
        }
        Divider()
        Button("Import Stills to This Board…") {
            GalleryTransferService.shared.importInteractively(onto: board.id, appState: appState)
        }
        .disabled(GalleryTransferService.shared.isBusy)
        Button("Export Board…") {
            GalleryTransferService.shared.exportInteractively(.board(board.id), appState: appState)
        }
        .disabled(GalleryTransferService.shared.isBusy)
        Divider()
        Button("Delete Board…", role: .destructive) { windowSession.boardToDelete = board }
    }
}

// MARK: - Sidebar

/// The one Gallery row: stills and boards are both inside the tab, so the
/// sidebar stays short however many boards there are.
struct GallerySidebarRow: View {
    var body: some View {
        let _ = LibraryStore.shared.galleryVersion
        let store = LibraryStore.shared
        let counts = store.readForDisplay(or: (all: 0, unsorted: 0), { try store.galleryCounts() })
        Label("Gallery", systemImage: "photo.on.rectangle.angled")
            .badge(counts.all)
            .tag(AppDestination.gallery)
    }
}

// MARK: - Save Poster

/// "Save Poster to Gallery" for a title: the poster at its largest size,
/// ready to put on boards like a still.
struct SavePosterToGalleryButton: View {
    let details: DetailsDto
    @Environment(AppState.self) private var appState

    var body: some View {
        if let poster = GalleryTransferService.posterKey(of: details) {
            let transfer = GalleryTransferService.shared
            Button("Save Poster to Gallery") {
                transfer.savePoster(of: details, appState: appState)
            }
            .disabled(AppLock.shared.isLocked || transfer.isSaving(.poster, address: poster))
        }
    }
}

/// "Save Backdrop to Gallery" or "Save Title Logo to Gallery": the picture
/// under the pointer on a title page, at its largest size.
struct SaveArtworkToGalleryButton: View {
    let artwork: TitleArtwork
    /// What the page shows it from.
    let request: ArtworkRequest
    let details: DetailsDto
    @Environment(AppState.self) private var appState

    var body: some View {
        let transfer = GalleryTransferService.shared
        Button("Save \(artwork.rawValue) to Gallery") {
            transfer.save(artwork, from: request, of: details, appState: appState)
        }
        .disabled(AppLock.shared.isLocked || transfer.isSaving(artwork, address: request.url))
    }
}

/// "Add to Board" for several picked stills: puts every one on the board.
struct AddStillsToBoardMenu: View {
    let stillIDs: [String]

    var body: some View {
        Menu("Add to Board") {
            let store = LibraryStore.shared
            let boards = store.readForDisplay(or: [], { try store.galleryBoardTree() })
            if boards.isEmpty {
                Text("No boards yet")
            }
            ForEach(boards) { board in
                Button(String(repeating: "    ", count: board.depth) + board.name) {
                    store.perform {
                        for id in stillIDs { try store.setGalleryMembership(stillID: id, boardID: board.id, isMember: true) }
                    }
                }
            }
        }
        .fixedSize()
        .disabled(stillIDs.isEmpty || AppLock.shared.isLocked)
    }
}
