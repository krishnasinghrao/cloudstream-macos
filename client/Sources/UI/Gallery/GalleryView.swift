import AppKit
import SwiftUI

/// A gallery screen (ADR-0024): All Stills, Unsorted or one board with the
/// boards inside it. Stills sit in justified rows that keep each frame's
/// own shape, filtered by the window's search field.
struct GalleryView: View {
    let scope: GalleryScope

    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState
    @State private var cache = Cache()
    @State private var width: CGFloat = 0
    /// Only stills with this ratio label ("2.39:1"); nil for any.
    @State private var ratioFilter: String?
    /// Only stills with this tag; nil for any.
    @State private var tagFilter: String?

    /// The screen as last read, reused until the gallery, the profile or
    /// the filter changes: hovering re-renders the body.
    @MainActor
    final class Cache {
        struct Key: Equatable {
            var profileID: UUID
            var version: UInt64
            var scope: GalleryScope
            var query: String
            var ratio: String?
            var tag: String?

            var isFiltered: Bool { ratio != nil || tag != nil }
        }

        private var key: Key?
        private(set) var board: GalleryBoardSummary?
        private(set) var path: [GalleryBoardSummary] = []
        private(set) var boards: [GalleryBoardSummary] = []
        private(set) var stills: [GalleryStillSummary] = []
        /// Ratio labels and tags among the screen's stills, for the filters.
        private(set) var ratios: [String] = []
        private(set) var tags: [String] = []
        private var rowsKey: (ids: [String], width: CGFloat)?
        private var rows: [LibraryGalleryLayout.Row] = []

        func update(_ key: Key) {
            guard key != self.key else { return }
            let store = LibraryStore.shared
            board = nil
            path = []
            boards = []
            if case .board(let id) = key.scope {
                board = store.readForDisplay(or: nil, { try store.galleryBoard(id: id) })
                path = store.readForDisplay(or: [], { try store.galleryBoardPath(id: id) })
                boards = store.readForDisplay(or: [], { try store.galleryBoards(parentID: id) })
                    .filter { key.query.isEmpty || $0.name.localizedCaseInsensitiveContains(key.query.trimmingCharacters(in: .whitespaces)) }
            }
            let all = store.readForDisplay(or: [], { try store.galleryStills(in: key.scope) })
            ratios = Set(all.compactMap(\.ratioLabel)).sorted { Self.ratioValue($0) < Self.ratioValue($1) }
            var seenTags = Set<String>()
            tags = all.flatMap(\.tags).filter { seenTags.insert($0.lowercased()).inserted }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            stills = all.filter { Self.shows($0, key) }
            rowsKey = nil
            self.key = key
        }

        /// The still passes the filter field and the Ratio and Tag pickers.
        static func shows(_ still: GalleryStillSummary, _ key: Key) -> Bool {
            guard still.matches(key.query) else { return false }
            if let ratio = key.ratio, still.ratioLabel != ratio { return false }
            if let tag = key.tag, !still.tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                return false
            }
            return true
        }

        /// 2.39 for "2.39:1".
        static func ratioValue(_ label: String) -> Double {
            Double(label.split(separator: ":").first ?? "") ?? 0
        }

        /// Rows for the current stills at `width`, kept while neither changes.
        func rows(width: CGFloat) -> [LibraryGalleryLayout.Row] {
            let ids = stills.map(\.id)
            let width = width.rounded(.down)
            if let rowsKey, rowsKey.ids == ids, rowsKey.width == width { return rows }
            let ratios = Dictionary(stills.compactMap { still in still.aspectRatio.map { (still.id, CGFloat($0)) } },
                                    uniquingKeysWith: { first, _ in first })
            let target = GalleryView.targetHeight(width: width)
            let membership = LibraryGalleryLayout.rowMembership(ids: ids, ratios: ratios, width: width, targetHeight: target,
                                                                bounds: LibraryGalleryLayout.stillBounds)
            rows = LibraryGalleryLayout.rows(membership: membership, ratios: ratios, width: width, targetHeight: target,
                                             bounds: LibraryGalleryLayout.stillBounds)
            rowsKey = (ids, width)
            return rows
        }
    }

    /// Frames are wide, so rows run a little lower than poster rows.
    static func targetHeight(width: CGFloat) -> CGFloat {
        guard width.isFinite, width > 0 else { return 200 }
        return min(280, max(160, width / 5))
    }

    private var title: String {
        switch scope {
        case .all: return "All Stills"
        case .unsorted: return "Unsorted"
        case .board: return cache.board?.name ?? "Board"
        }
    }

    var body: some View {
        let query = windowSession.libraryFilter
        let key = Cache.Key(profileID: ProfileStore.shared.activeID, version: LibraryStore.shared.version,
                            scope: scope, query: query, ratio: ratioFilter, tag: tagFilter)
        let _ = cache.update(key)

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                if case .board = scope, cache.board == nil {
                    ContentUnavailableView("Board Not Found", systemImage: "square.grid.2x2",
                                           description: Text("This board was deleted."))
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    if let board = cache.board { header(board) }
                    if !cache.boards.isEmpty { boardGrid }
                    if !cache.ratios.isEmpty || key.isFiltered { filterBar }
                    if cache.stills.isEmpty {
                        if cache.boards.isEmpty || key.isFiltered { emptyState(query: query, filtered: key.isFiltered) }
                    } else {
                        if !cache.boards.isEmpty { Text("Stills").font(.title3.weight(.semibold)) }
                        stillRows
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 16)
            .padding(.bottom, 48)
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) { transferMenu }
        }
        .onChange(of: scope) {
            ratioFilter = nil
            tagFilter = nil
        }
    }

    // MARK: - Export and import

    /// Import into this screen (Unsorted, or this board) and export it as a
    /// folder.
    private var transferMenu: some View {
        let transfer = GalleryTransferService.shared
        return Menu {
            Button(boardID == nil ? "Import Stills…" : "Import Stills to This Board…") {
                transfer.importInteractively(onto: boardID, appState: appState)
            }
            Button(GalleryTransferService.exportTitle(scope)) {
                transfer.exportInteractively(scope, appState: appState)
            }
        } label: {
            Label("Import and Export", systemImage: "square.and.arrow.up.on.square")
        }
        .disabled(transfer.isBusy || AppLock.shared.isLocked || (boardID != nil && cache.board == nil))
        .help("Import images or an exported gallery, or export these stills as a folder")
    }

    // MARK: - Header

    private func header(_ board: GalleryBoardSummary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            // The boards it sits in, each one click away.
            ForEach(cache.path.dropLast()) { parent in
                Button(parent.name) { windowSession.navigateTo(.board(parent.id)) }
                    .buttonStyle(.link)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            if cache.path.count > 1 {
                Text(board.name).foregroundStyle(.secondary)
            }
            Spacer()
            Button("New Board Inside", systemImage: "plus.square.on.square") {
                windowSession.boardEditor = BoardEditorRequest(mode: .create(parentID: board.id, adding: nil))
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .imageScale(.large)
            .disabled(AppLock.shared.isLocked)
            .help("Make a board inside this one")
            Menu {
                BoardActions(board: board)
            } label: {
                Image(systemName: "ellipsis.circle").imageScale(.large)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Board Actions")
            .help("Rename, move or delete this board")
        }
    }

    // MARK: - Filters

    /// Ratio and Tag pickers over the stills on screen.
    private var filterBar: some View {
        HStack(spacing: 16) {
            Picker("Ratio", selection: $ratioFilter) {
                Text("Any").tag(String?.none)
                ForEach(Self.options(cache.ratios, keeping: ratioFilter), id: \.self) { label in
                    Text(Self.ratioTitle(label)).tag(String?.some(label))
                }
            }
            .fixedSize()
            .help("Show only stills of one aspect ratio")
            if !cache.tags.isEmpty || tagFilter != nil {
                Picker("Tag", selection: $tagFilter) {
                    Text("Any").tag(String?.none)
                    ForEach(Self.options(cache.tags, keeping: tagFilter), id: \.self) { tag in
                        Text(tag).tag(String?.some(tag))
                    }
                }
                .fixedSize()
                .help("Show only stills with one of your tags")
            }
            if ratioFilter != nil || tagFilter != nil {
                Button("Clear Filters") {
                    ratioFilter = nil
                    tagFilter = nil
                }
                .buttonStyle(.link)
            }
            Spacer()
        }
        .pickerStyle(.menu)
    }

    /// The choices, keeping the one in use even when no still has it now.
    private static func options(_ values: [String], keeping selected: String?) -> [String] {
        guard let selected, !values.contains(selected) else { return values }
        return values + [selected]
    }

    /// "2.39:1 · Scope".
    private static func ratioTitle(_ label: String) -> String {
        guard let name = StillAnalysis.standardRatios.first(where: { $0.label == label })?.name else { return label }
        return "\(label) · \(name)"
    }

    // MARK: - Boards inside a board

    private var boardGrid: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Boards").font(.title3.weight(.semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 280), spacing: 20)], spacing: 20) {
                ForEach(cache.boards) { board in
                    BoardCard(board: board)
                }
            }
        }
    }

    // MARK: - Stills

    private var stillRows: some View {
        let rows = cache.rows(width: width)
        let byID = Dictionary(cache.stills.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return LazyVStack(alignment: .leading, spacing: LibraryGalleryLayout.rowSpacing) {
            ForEach(rows) { row in
                HStack(alignment: .top, spacing: LibraryGalleryLayout.spacing) {
                    ForEach(row.slots) { slot in
                        if let still = byID[slot.id] {
                            StillCard(still: still, height: row.height, boardID: boardID)
                                .frame(width: slot.width)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private var boardID: String? {
        if case .board(let id) = scope { return id }
        return nil
    }

    private func emptyState(query: String, filtered: Bool) -> some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let (heading, symbol, text): (String, String, String) = {
            if filtered {
                return ("No stills match these filters", "line.3.horizontal.decrease.circle",
                        "Choose Any, or clear the filters.")
            }
            if !trimmed.isEmpty {
                return ("No matches for “\(trimmed)”", "magnifyingglass", "Check your spelling or clear the filter.")
            }
            switch scope {
            case .all:
                return ("No stills yet", "photo.on.rectangle",
                        "While something plays, press G to save the frame. It goes to Unsorted, ready for a board.")
            case .unsorted:
                return ("Nothing unsorted", "tray",
                        "Stills you save with G wait here until you put them on a board.")
            case .board:
                return ("Nothing on \(cache.board?.name ?? "this board") yet", "square.grid.2x2",
                        "Drag stills here, or right-click a still and choose Add to Board.")
            }
        }()
        return ContentUnavailableView(heading, systemImage: symbol, description: Text(text))
            .frame(maxWidth: .infinity, minHeight: 300)
    }
}

/// A still in the rows: the frame at its own shape with its source below.
/// Click to open it large; drag it onto a board.
struct StillCard: View {
    let still: GalleryStillSummary
    let height: CGFloat
    /// The board on screen, for Remove from This Board.
    let boardID: String?
    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            StillImage(stillID: still.id, thumbnail: true)
                .frame(height: height)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            VStack(alignment: .leading, spacing: 1) {
                Text(still.caption).font(.callout).lineLimit(1)
                Text([still.timestamp, still.ratioLabel].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { windowSession.openStill = still }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(still.caption), \(still.timestamp)")
        .accessibilityAction { windowSession.openStill = still }
        .draggable(GalleryDrag.payload(still.id)) {
            StillImage(stillID: still.id, thumbnail: true)
                .frame(width: 160, height: 160 / CGFloat(max(0.5, still.aspectRatio ?? 16 / 9)))
                .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .help("Open this still")
        .contextMenu {
            Button("Open") { windowSession.openStill = still }
            if still.canPlayFromHere {
                Button("Play from Here") { LibraryStore.shared.playGalleryStill(still, appState: appState) }
            }
            AddToBoardMenu(stillID: still.id) {
                windowSession.boardEditor = BoardEditorRequest(mode: .create(parentID: nil, adding: still.id))
            }
            StillTagsMenu(still: still) { windowSession.openStill = still }
            if let boardID {
                Button("Remove from This Board") {
                    LibraryStore.shared.perform {
                        try LibraryStore.shared.setGalleryMembership(stillID: still.id, boardID: boardID, isMember: false)
                    }
                }
            }
            Divider()
            Button("Delete Still…", role: .destructive) { windowSession.stillToDelete = still }
        }
    }
}

/// A board inside a board: its newest still as a cover, its name and counts.
/// Stills dropped on it go onto it.
struct BoardCard: View {
    let board: GalleryBoardSummary
    @Environment(WindowSession.self) private var windowSession
    @State private var isTargeted = false

    var body: some View {
        Button {
            windowSession.navigateTo(.board(board.id))
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    Rectangle().fill(.quaternary)
                    if let cover = board.coverStillID {
                        StillImage(stillID: cover, thumbnail: true)
                    } else {
                        Image(systemName: board.boardCount > 0 ? "square.stack" : "square.grid.2x2")
                            .font(.largeTitle).foregroundStyle(.secondary)
                    }
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(isTargeted ? Color.accentColor : Color.clear, lineWidth: 3))
                Text(board.name).font(.callout.weight(.medium)).lineLimit(1)
                Text(Self.counts(board)).font(.caption).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open \(board.name)")
        .contextMenu { BoardActions(board: board) }
        .dropDestination(for: String.self) { items, _ in
            GalleryDrag.drop(items, on: board)
        } isTargeted: { isTargeted = $0 }
    }

    /// "12 stills · 2 boards".
    static func counts(_ board: GalleryBoardSummary) -> String {
        var parts = [board.stillCount == 1 ? "1 still" : "\(board.stillCount) stills"]
        if board.boardCount > 0 { parts.append(board.boardCount == 1 ? "1 board" : "\(board.boardCount) boards") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Still view

/// A still shown large, with where it came from and what to do with it.
struct StillDetailSheet: View {
    let stillID: String
    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    /// Asked here: the window can't show its own dialog over this sheet.
    @State private var confirmDelete = false

    var body: some View {
        let _ = LibraryStore.shared.version
        let store = LibraryStore.shared
        if let still = store.readForDisplay(or: nil, { try store.galleryStill(id: stillID) }) {
            VStack(alignment: .leading, spacing: 14) {
                StillImage(stillID: still.id, thumbnail: false)
                    .aspectRatio(CGFloat(still.aspectRatio ?? 16 / 9), contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(still.caption).font(.headline)
                        Text(details(still)).font(.callout).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        if let credits = still.creditsLine {
                            Text(credits).font(.callout).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    Spacer()
                    AddToBoardMenu(stillID: still.id)
                        .fixedSize()
                    if still.canPlayFromHere {
                        Button("Play from Here", systemImage: "play.fill") {
                            dismiss()
                            store.playGalleryStill(still, appState: appState)
                        }
                    }
                    Button("Delete…", role: .destructive) { confirmDelete = true }
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
                HStack(alignment: .top, spacing: 20) {
                    StillTagEditor(still: still)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !still.palette.isEmpty {
                        StillPalette(colours: still.palette)
                    }
                }
            }
            .padding(20)
            .frame(minWidth: 640, idealWidth: 960, maxWidth: 1400)
            .confirmationDialog("Delete this still from \(still.title)?", isPresented: $confirmDelete) {
                Button("Delete Still", role: .destructive) {
                    guard store.perform({ try store.deleteGalleryStill(id: still.id) }) else { return }
                    dismiss()
                }
            } message: {
                Text("The image is removed from the gallery and every board.")
            }
            .onChange(of: ProfileStore.shared.activeID) { dismiss() }
            .onChange(of: AppLock.shared.isLocked) { _, locked in if locked { dismiss() } }
            // Asked once per still, in builds with a TMDB key.
            .task(id: still.id) { await store.lookUpGalleryCredits(stillID: still.id) }
        } else {
            ContentUnavailableView("Still Not Found", systemImage: "photo", description: Text("This still was deleted."))
                .padding(20)
                .frame(width: 420)
                .onAppear { dismiss() }
        }
    }

    /// "1:02:15 · 3840 × 1608 · 2.39:1 (Scope) · Bars trimmed · Saved 3 Dec 2026".
    private func details(_ still: GalleryStillSummary) -> String {
        var parts = [still.timestamp]
        if let name = still.episodeName, !name.isEmpty { parts.insert(name, at: 0) }
        if still.pixelWidth > 0, still.pixelHeight > 0 {
            parts.append("\(still.pixelWidth) × \(still.pixelHeight)")
            if let label = still.ratioLabel {
                parts.append(still.ratioName.map { "\(label) (\($0))" } ?? label)
            }
            if still.barsTrimmed { parts.append("Bars trimmed") }
        }
        parts.append("Saved \(still.capturedAt.formatted(date: .abbreviated, time: .omitted))")
        return parts.joined(separator: " · ")
    }
}

// MARK: - Images

/// A still's image, filled into its frame. Thumbnails for the rows; the
/// full frame, bounded for the screen, in the still view.
struct StillImage: View {
    let stillID: String
    let thumbnail: Bool
    @State private var image: NSImage?

    var body: some View {
        let store = LibraryStore.shared
        let url = thumbnail ? store.stillThumbnailURL(id: stillID) : store.stillImageURL(id: stillID)
        ZStack {
            Rectangle().fill(.quaternary)
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            }
        }
        .clipped()
        .task(id: url) {
            image = await StillImageCache.shared.image(at: url, fallback: thumbnail ? store.stillImageURL(id: stillID) : nil,
                                                       maxDimension: thumbnail ? GalleryFiles.thumbnailDimension : 3200)
        }
    }
}

/// Decoded still images, shared by every gallery view. Small: thumbnails
/// are cheap to decode again.
@MainActor
final class StillImageCache {
    static let shared = StillImageCache()
    private let cache = NSCache<NSURL, NSImage>()

    private init() {
        cache.countLimit = 400
    }

    /// The image at `url`, or at `fallback` when it can't be read (a
    /// thumbnail that was never written).
    func image(at url: URL, fallback: URL?, maxDimension: Int) async -> NSImage? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        var image = await GalleryFiles.load(url, maxDimension: maxDimension)
        if image == nil, let fallback { image = await GalleryFiles.load(fallback, maxDimension: maxDimension) }
        if let image { cache.setObject(image, forKey: url as NSURL) }
        return image
    }
}
