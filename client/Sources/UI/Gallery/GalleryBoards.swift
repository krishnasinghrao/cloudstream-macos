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

/// Drag payload for a still: a plain string, so it never reads as a file.
enum GalleryDrag {
    static let prefix = "cloudstream-still:"

    static func payload(_ stillID: String) -> String { prefix + stillID }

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
    /// The board sheet, the still view and the delete confirmations for one window.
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
            .sheet(item: $windowSession.openStill) { still in
                StillDetailSheet(stillID: still.id)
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
                    guard store.perform({ try store.deleteGalleryBoard(id: board.id) }) else { return }
                    // The board on screen may have been inside the one deleted.
                    if case .board(let shown) = windowSession.selection,
                       store.readForDisplay(or: nil, { try store.galleryBoard(id: shown) }) == nil {
                        windowSession.navigateTo(.gallery)
                    }
                }
            } message: { board in
                Text(board.boardCount > 0
                    ? "The boards inside it go too. Its stills stay in All Stills."
                    : "Its stills stay in All Stills.")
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
    /// Nil where no board sheet can open (the player window, the still view).
    var onNewBoard: (() -> Void)? = nil

    var body: some View {
        Menu {
            let store = LibraryStore.shared
            let boards = store.readForDisplay(or: [], { try store.galleryBoardTree() })
            let member = store.readForDisplay(or: [], { try store.galleryBoardIDs(containingStill: stillID) })
            ForEach(boards) { board in
                Toggle(String(repeating: "    ", count: board.depth) + board.name, isOn: Binding(
                    get: { member.contains(board.id) },
                    set: { isMember in
                        store.perform { try store.setGalleryMembership(stillID: stillID, boardID: board.id, isMember: isMember) }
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

/// All Stills, Unsorted and the top-level boards. Boards inside boards open
/// from their parent's screen.
struct GallerySidebarRows: View {
    @Environment(WindowSession.self) private var windowSession

    var body: some View {
        let _ = LibraryStore.shared.version
        let store = LibraryStore.shared
        let counts = store.readForDisplay(or: (all: 0, unsorted: 0), { try store.galleryCounts() })
        let boards = store.readForDisplay(or: [], { try store.galleryBoards(parentID: nil) })
        Label("All Stills", systemImage: "photo.on.rectangle").badge(counts.all).tag(AppDestination.gallery)
        Label("Unsorted", systemImage: "tray").badge(counts.unsorted).tag(AppDestination.unsortedStills)
        ForEach(boards) { board in
            Label(board.name, systemImage: board.boardCount > 0 ? "square.stack" : "square.grid.2x2")
                .badge(board.stillCount)
                .tag(AppDestination.board(board.id))
                .contextMenu { BoardActions(board: board) }
                .dropDestination(for: String.self) { items, _ in GalleryDrag.drop(items, on: board) }
        }
        .onMove { source, destination in
            store.perform { try store.moveGalleryBoards(parentID: nil, fromOffsets: source, toOffset: destination) }
        }
    }
}

/// "Gallery" with its New Board button.
struct GallerySectionHeader: View {
    @Environment(WindowSession.self) private var windowSession

    var body: some View {
        HStack {
            Text("Gallery")
            Spacer(minLength: 0)
            Button("New Board", systemImage: "plus") {
                windowSession.boardEditor = BoardEditorRequest(mode: .create(parentID: nil, adding: nil))
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .disabled(AppLock.shared.isLocked)
            .help("Create a new board")
        }
        // Keeps the button off the sidebar's edge, over the rows' badges.
        .padding(.trailing, 8)
    }
}
