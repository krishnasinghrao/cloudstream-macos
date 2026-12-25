import AppKit
import SwiftUI

/// The Gallery tab and each board's page (ADR-0024). The tab switches
/// between every still and the boards; a board's page shows the boards
/// inside it and then its stills. Stills take the layout, grouping, sort
/// and filters remembered for the screen, as library pages do.
struct GalleryView: View {
    /// `.all` for the Gallery tab, `.board(id)` for a board's page.
    let scope: GalleryScope

    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState
    @State private var cache = Cache()
    @State private var width: CGFloat = 0

    /// Space between stills, and between rows of them.
    static let spacing: CGFloat = 10

    /// The screen as last read, reused until the gallery, the profile, the
    /// filter field or the arrangement changes: hovering re-renders cards.
    @MainActor
    final class Cache {
        struct Key: Equatable {
            var profileID: UUID
            var version: UInt64
            var scope: GalleryScope
            var query: String
            var options: GalleryViewOptions
            var showsStills: Bool
        }

        private var key: Key?
        private(set) var board: GalleryBoardSummary?
        private(set) var path: [GalleryBoardSummary] = []
        private(set) var boards: [GalleryBoardSummary] = []
        private(set) var groups: [GalleryGroup] = []
        /// Every still shown once, in screen order, for the arrow keys.
        private(set) var sequence: [String] = []
        /// Stills on the screen before the filters.
        private(set) var total = 0
        /// Ratio labels, tags and kinds among the screen's stills, for the filters.
        private(set) var ratios: [String] = []
        private(set) var tags: [String] = []
        private(set) var kinds: [GalleryKind] = []
        private var ratioByID: [String: CGFloat] = [:]
        private var rowCache: [String: (ids: [String], width: CGFloat, height: CGFloat, rows: [LibraryGalleryLayout.Row])] = [:]
        private var columnCache: [String: (ids: [String], count: Int, columns: [[String]])] = [:]

        func update(_ key: Key) {
            guard key != self.key else { return }
            let store = LibraryStore.shared
            let trimmed = key.query.trimmingCharacters(in: .whitespacesAndNewlines)
            board = nil
            path = []
            var parentID: String?
            if case .board(let id) = key.scope {
                board = store.readForDisplay(or: nil, { try store.galleryBoard(id: id) })
                path = store.readForDisplay(or: [], { try store.galleryBoardPath(id: id) })
                parentID = id
            }
            if key.scope == .all, key.showsStills {
                boards = []
            } else {
                boards = store.readForDisplay(or: [], { try store.galleryBoards(parentID: parentID) })
                    .filter { trimmed.isEmpty || $0.name.localizedCaseInsensitiveContains(trimmed) }
            }
            groups = []
            sequence = []
            total = 0
            ratios = []
            tags = []
            kinds = []
            ratioByID = [:]
            if key.showsStills {
                let all = store.readForDisplay(or: [], { try store.galleryStills(in: key.scope) })
                total = all.count
                ratios = Set(all.compactMap(\.ratioLabel)).sorted { Self.ratioValue($0) > Self.ratioValue($1) }
                var seenTags = Set<String>()
                tags = all.flatMap(\.tags).filter { seenTags.insert($0.lowercased()).inserted }
                    .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                let present = Set(all.map { GalleryKind.of($0) })
                kinds = GalleryKind.allCases.filter { present.contains($0) }
                var options = key.options
                if key.scope != .all { options.boardFilter = nil }
                let filed: Set<String> = options.boardFilter == nil
                    ? [] : store.readForDisplay(or: [], { try store.galleryFiledStillIDs() })
                let shown = GalleryArrangement.arranged(all, query: key.query, options: options, filed: filed)
                groups = GalleryArrangement.groups(shown, by: options.grouping,
                                                   oldestMonthFirst: options.sort == .added && options.reversed)
                sequence = GalleryArrangement.sequence(groups)
                ratioByID = Dictionary(shown.compactMap { still in still.aspectRatio.map { (still.id, CGFloat($0)) } },
                                       uniquingKeysWith: { first, _ in first })
            }
            rowCache = [:]
            columnCache = [:]
            self.key = key
        }

        /// 2.39 for "2.39:1".
        static func ratioValue(_ label: String) -> Double {
            Double(label.split(separator: ":").first ?? "") ?? 0
        }

        /// Justified rows for one group, kept while its stills and the size stay.
        func rows(_ group: GalleryGroup, width: CGFloat, height: CGFloat) -> [LibraryGalleryLayout.Row] {
            let ids = group.stills.map(\.id)
            let width = width.rounded(.down)
            if let cached = rowCache[group.id], cached.ids == ids, cached.width == width, cached.height == height {
                return cached.rows
            }
            let membership = LibraryGalleryLayout.rowMembership(ids: ids, ratios: ratioByID, width: width, targetHeight: height,
                                                                spacing: GalleryView.spacing, bounds: LibraryGalleryLayout.stillBounds)
            let rows = LibraryGalleryLayout.rows(membership: membership, ratios: ratioByID, width: width, targetHeight: height,
                                                 spacing: GalleryView.spacing, bounds: LibraryGalleryLayout.stillBounds)
            rowCache[group.id] = (ids: ids, width: width, height: height, rows: rows)
            return rows
        }

        /// Columns for one group, kept while its stills and the count stay.
        func columns(_ group: GalleryGroup, count: Int) -> [[String]] {
            let ids = group.stills.map(\.id)
            if let cached = columnCache[group.id], cached.ids == ids, cached.count == count { return cached.columns }
            let ratios = ratioByID.mapValues { Double($0) }
            let columns = GalleryArrangement.columns(ids: ids, ratios: ratios, count: count)
            columnCache[group.id] = (ids: ids, count: count, columns: columns)
            return columns
        }

        /// Width over height, 16:9 when unknown.
        func ratio(_ id: String) -> CGFloat {
            ratioByID[id] ?? 16 / 9
        }
    }

    /// Frames are wide, so rows run a little lower than poster rows.
    static func targetHeight(width: CGFloat) -> CGFloat {
        guard width.isFinite, width > 0 else { return 200 }
        return min(280, max(160, width / 5))
    }

    private var boardID: String? {
        if case .board(let id) = scope { return id }
        return nil
    }

    private var optionsKey: String { GalleryViewOptions.key(boardID: boardID) }

    /// Remembered per screen (`UserPreferences`).
    private var options: GalleryViewOptions {
        appState.preferences.galleryViewOptions[optionsKey] ?? GalleryViewOptions()
    }

    private func option<Value>(_ keyPath: WritableKeyPath<GalleryViewOptions, Value>) -> Binding<Value> {
        let key = optionsKey
        return Binding(
            get: { (appState.preferences.galleryViewOptions[key] ?? GalleryViewOptions())[keyPath: keyPath] },
            set: { value in
                var updated = appState.preferences.galleryViewOptions[key] ?? GalleryViewOptions()
                updated[keyPath: keyPath] = value
                appState.preferences.galleryViewOptions[key] = updated
            },
        )
    }

    private func clearFilters() {
        var updated = options
        updated.clearFilters()
        appState.preferences.galleryViewOptions[optionsKey] = updated
    }

    /// The Gallery tab shows stills or boards; a board's page shows both.
    private var showsStills: Bool { boardID != nil || options.section == .stills }

    private var title: String {
        boardID == nil ? "Gallery" : (cache.board?.name ?? "Board")
    }

    var body: some View {
        let query = windowSession.libraryFilter
        let options = options
        let _ = cache.update(Cache.Key(profileID: ProfileStore.shared.activeID, version: LibraryStore.shared.galleryVersion,
                                       scope: scope, query: query, options: options.arrangement, showsStills: showsStills))

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                if boardID != nil, cache.board == nil {
                    ContentUnavailableView("Board Not Found", systemImage: "square.grid.2x2",
                                           description: Text("This board was deleted."))
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    controlBar(options)
                    if showsStills {
                        if boardID != nil, !cache.boards.isEmpty {
                            boardGrid(options, heading: "Boards")
                        }
                        stillsSection(options, query: query)
                    } else {
                        boardsSection(options, query: query)
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 16)
            .padding(.bottom, 48)
        }
        .onExitCommand { windowSession.clearStillSelection() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let progress = GalleryTransferService.shared.progress {
                    transferBar(progress)
                }
                let selected = selectedIDs
                if showsStills, !selected.isEmpty {
                    selectionBar(selected)
                }
            }
        }
        .navigationTitle(AppLock.shared.isLocked ? "CloudStream" : title)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                newBoardButton
                transferMenu(options)
            }
        }
    }

    // MARK: - Selection

    /// The picked stills this screen shows, in its order.
    private var selectedIDs: [String] {
        Self.selected(windowSession.selectedStills, in: cache.sequence)
    }

    /// Pure: a picked still that was deleted, filtered out or taken off the
    /// board counts for nothing, also not for what a click does.
    static func selected(_ picked: Set<String>, in sequence: [String]) -> [String] {
        picked.isEmpty ? [] : sequence.filter { picked.contains($0) }
    }

    /// An export or import under way, with a way to stop it (review
    /// 2026-12, L-5).
    private func transferBar(_ progress: GalleryTransferService.Progress) -> some View {
        HStack(spacing: 12) {
            Text(progress.label)
                .font(.callout.weight(.medium))
                .monospacedDigit()
            if progress.total > 0 {
                ProgressView(value: progress.fraction)
                    .frame(maxWidth: 240)
            } else {
                ProgressView().controlSize(.small)
            }
            Spacer(minLength: 12)
            Button("Stop") { GalleryTransferService.shared.cancel() }
                .disabled(progress.cancelling)
        }
        .controlSize(.regular)
        .padding(.horizontal, 28)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func selectionBar(_ ids: [String]) -> some View {
        let transfer = GalleryTransferService.shared
        return HStack(spacing: 12) {
            Text(ids.count == 1 ? "1 still selected" : "\(ids.count) stills selected")
                .font(.callout.weight(.medium))
            Button("Select All") { windowSession.selectedStills.formUnion(cache.sequence) }
                .disabled(ids.count == cache.sequence.count)
            Spacer(minLength: 12)
            AddStillsToBoardMenu(stillIDs: ids)
            Button(GalleryTransferService.exportTitle(stillCount: ids.count)) {
                transfer.exportInteractively(stillIDs: ids, appState: appState)
            }
            .disabled(transfer.isBusy || AppLock.shared.isLocked)
            Button("Done") { windowSession.clearStillSelection() }
                .buttonStyle(.borderedProminent)
        }
        .controlSize(.regular)
        .padding(.horizontal, 28)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    // MARK: - Toolbar

    /// On the tab, a top-level board; on a board's page, one inside it.
    private var newBoardButton: some View {
        Button(boardID == nil ? "New Board" : "New Board Inside", systemImage: "rectangle.stack.badge.plus") {
            windowSession.boardEditor = BoardEditorRequest(mode: .create(parentID: boardID, adding: nil))
        }
        .disabled(AppLock.shared.isLocked || (boardID != nil && cache.board == nil))
        .help(boardID == nil ? "Make a new board" : "Make a board inside this one")
    }

    /// What Export writes: this board, the stills on no board while that
    /// filter is on, or the whole gallery.
    private func exportScope(_ options: GalleryViewOptions) -> GalleryScope {
        if boardID == nil, showsStills, options.boardFilter == .notOnBoard { return .unsorted }
        return scope
    }

    private func transferMenu(_ options: GalleryViewOptions) -> some View {
        let transfer = GalleryTransferService.shared
        let exportScope = exportScope(options)
        return Menu {
            Button(boardID == nil ? "Import Stills…" : "Import Stills to This Board…") {
                transfer.importInteractively(onto: boardID, appState: appState)
            }
            Button(GalleryTransferService.exportTitle(exportScope)) {
                transfer.exportInteractively(exportScope, appState: appState)
            }
            let selected = selectedIDs
            if !selected.isEmpty {
                Button(selected.count == 1 ? "Export Selected Still…" : "Export \(selected.count) Selected Stills…") {
                    transfer.exportInteractively(stillIDs: selected, appState: appState)
                }
            }
        } label: {
            Label("Import and Export", systemImage: "square.and.arrow.up.on.square")
        }
        .disabled(transfer.isBusy || AppLock.shared.isLocked || (boardID != nil && cache.board == nil))
        .help("Import images or an exported gallery, or export these stills as a folder")
    }

    // MARK: - Controls

    /// The Stills and Boards switch or the path to this board, then the
    /// view controls.
    private func controlBar(_ options: GalleryViewOptions) -> some View {
        HStack(alignment: .center, spacing: 12) {
            if let board = cache.board {
                breadcrumbs(board)
            } else {
                Picker("Show", selection: option(\.section)) {
                    ForEach(GallerySection.allCases) { section in
                        Text(section.title).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Show Stills or Boards")
            }
            Spacer(minLength: 12)
            if showsStills {
                layoutMenu(options)
                groupingMenu(options)
                sortAndFilterMenu(options)
            }
            sizeSlider
            if let board = cache.board {
                Menu {
                    BoardActions(board: board)
                } label: {
                    Image(systemName: "ellipsis.circle").imageScale(.large)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Board Actions")
                .help("Rename, move, export or delete this board")
            }
        }
    }

    /// "Gallery › Lighting › Night", each step one click away.
    private func breadcrumbs(_ board: GalleryBoardSummary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Button("Gallery") {
                windowSession.navigateTo(.gallery)
                appState.preferences.galleryViewOptions[GalleryViewOptions.key(boardID: nil), default: GalleryViewOptions()]
                    .section = .boards
            }
            .buttonStyle(.link)
            ForEach(cache.path.dropLast()) { parent in
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                Button(parent.name) { windowSession.navigateTo(.board(parent.id)) }
                    .buttonStyle(.link)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            Text(board.name).font(.headline).lineLimit(1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Path to this board")
    }

    private func layoutMenu(_ options: GalleryViewOptions) -> some View {
        Menu {
            Picker("Layout", selection: option(\.layout)) {
                ForEach(GalleryLayout.allCases) { layout in
                    Label(layout.title, systemImage: layout.symbol).tag(layout)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(options.layout.title, systemImage: options.layout.symbol)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Layout")
        .accessibilityValue(options.layout.title)
        .help("Rows keep each frame's shape, Columns stack them, Grid gives every still one size")
    }

    private func groupingMenu(_ options: GalleryViewOptions) -> some View {
        Menu {
            Picker("Group By", selection: option(\.grouping)) {
                ForEach(GalleryGrouping.allCases) { grouping in
                    Text(grouping.title).tag(grouping)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(options.grouping == .flat ? "Group" : "By \(options.grouping.title)", systemImage: "rectangle.grid.1x2")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Group By")
        .accessibilityValue(options.grouping.title)
        .help("Split the stills by film, aspect ratio, month or tag")
    }

    /// Sort, direction and the filters, as library screens have them.
    private func sortAndFilterMenu(_ options: GalleryViewOptions) -> some View {
        let directions = options.sort.directionTitles
        return Menu {
            Picker("Sort By", selection: option(\.sort)) {
                ForEach(GallerySort.allCases) { sort in
                    Text(sort.title).tag(sort)
                }
            }
            .pickerStyle(.inline)
            Picker("Order", selection: option(\.reversed)) {
                Text(directions.natural).tag(false)
                Text(directions.reversed).tag(true)
            }
            .pickerStyle(.inline)
            Divider()
            Picker("Aspect Ratio", selection: option(\.ratio)) {
                Text("Any Ratio").tag(String?.none)
                ForEach(Self.choices(cache.ratios, keeping: options.ratio), id: \.self) { label in
                    Text(Self.ratioTitle(label)).tag(String?.some(label))
                }
            }
            if !cache.tags.isEmpty || options.tag != nil {
                Picker("Tag", selection: option(\.tag)) {
                    Text("Any Tag").tag(String?.none)
                    ForEach(Self.choices(cache.tags, keeping: options.tag), id: \.self) { tag in
                        Text(tag).tag(String?.some(tag))
                    }
                }
            }
            if cache.kinds.count > 1 || options.kind != nil {
                Picker("Kind", selection: option(\.kind)) {
                    Text("Any Kind").tag(GalleryKind?.none)
                    ForEach(GalleryKind.allCases) { kind in
                        Text(kind.title).tag(GalleryKind?.some(kind))
                    }
                }
            }
            if boardID == nil {
                Picker("Boards", selection: option(\.boardFilter)) {
                    Text("On a Board or Not").tag(GalleryBoardFilter?.none)
                    ForEach(GalleryBoardFilter.allCases) { filter in
                        Text(filter.title).tag(GalleryBoardFilter?.some(filter))
                    }
                }
            }
            if options.isFiltered {
                Divider()
                Button("Clear Filters", action: clearFilters)
            }
        } label: {
            Image(systemName: options.isFiltered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .imageScale(.large)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Sort and Filter")
        .help("Sort and filter the stills")
    }

    private var sizeSlider: some View {
        HStack(spacing: 4) {
            Image(systemName: "photo").font(.caption2).foregroundStyle(.secondary)
            Slider(value: option(\.cardSize), in: GalleryViewOptions.cardSizeRange)
                .controlSize(.small)
                .frame(width: 90)
                .accessibilityLabel("Card Size")
            Image(systemName: "photo").font(.body).foregroundStyle(.secondary)
        }
        .help("Make the cards smaller or larger")
    }

    /// The choices, keeping the one in use even when no still has it now.
    private static func choices(_ values: [String], keeping selected: String?) -> [String] {
        guard let selected, !values.contains(selected) else { return values }
        return values + [selected]
    }

    /// "2.39:1 · Scope".
    static func ratioTitle(_ label: String) -> String {
        guard let name = StillAnalysis.standardRatios.first(where: { $0.label == label })?.name else { return label }
        return "\(label) · \(name)"
    }

    // MARK: - Boards

    @ViewBuilder
    private func boardsSection(_ options: GalleryViewOptions, query: String) -> some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cache.boards.isEmpty {
            boardGrid(options, heading: nil)
        } else if trimmed.isEmpty {
            ContentUnavailableView {
                Label("No boards yet", systemImage: "square.grid.2x2")
            } description: {
                Text("Boards hold the stills you choose, and can hold boards of their own.")
            } actions: {
                Button("New Board") {
                    windowSession.boardEditor = BoardEditorRequest(mode: .create(parentID: nil, adding: nil))
                }
                .disabled(AppLock.shared.isLocked)
            }
            .frame(maxWidth: .infinity, minHeight: 300)
        } else {
            ContentUnavailableView("No boards match “\(trimmed)”", systemImage: "magnifyingglass",
                                   description: Text("Check the spelling or clear the filter."))
                .frame(maxWidth: .infinity, minHeight: 300)
        }
    }

    private func boardGrid(_ options: GalleryViewOptions, heading: String?) -> some View {
        let scale = CGFloat(options.scale)
        return VStack(alignment: .leading, spacing: 12) {
            if let heading { Text(heading).font(.title3.weight(.semibold)) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220 * scale, maximum: 340 * scale), spacing: 20)],
                      alignment: .leading, spacing: 24) {
                ForEach(cache.boards) { board in
                    BoardCard(board: board)
                }
            }
        }
    }

    // MARK: - Stills

    @ViewBuilder
    private func stillsSection(_ options: GalleryViewOptions, query: String) -> some View {
        if cache.sequence.isEmpty {
            if cache.boards.isEmpty || options.isFiltered || !query.isEmpty {
                emptyState(options, query: query)
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                if boardID != nil, !cache.boards.isEmpty {
                    Text("Stills").font(.title3.weight(.semibold))
                }
                LazyVStack(alignment: .leading, spacing: 28) {
                    ForEach(cache.groups) { group in
                        VStack(alignment: .leading, spacing: 10) {
                            if options.grouping != .flat { groupHeader(group, grouping: options.grouping) }
                            groupBody(group, options)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            }
        }
    }

    private func groupHeader(_ group: GalleryGroup, grouping: GalleryGrouping) -> some View {
        HStack(spacing: 10) {
            if grouping == .film, let poster = group.posterURL {
                PosterImage(url: poster)
                    .frame(width: 30, height: 45)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                    .accessibilityHidden(true)
            }
            Text(group.title).font(.title3.weight(.semibold)).lineLimit(1)
            Text(group.stills.count == 1 ? "1 still" : "\(group.stills.count) stills")
                .font(.callout).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func groupBody(_ group: GalleryGroup, _ options: GalleryViewOptions) -> some View {
        let scale = CGFloat(options.scale)
        let sequence = cache.sequence
        let pinned = cache.board?.pinnedCoverID
        let isSelecting = !selectedIDs.isEmpty
        let byID = Dictionary(group.stills.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        switch options.layout {
        case .rows:
            let rows = cache.rows(group, width: width, height: Self.targetHeight(width: width) * scale)
            LazyVStack(alignment: .leading, spacing: Self.spacing) {
                ForEach(rows) { row in
                    HStack(alignment: .top, spacing: Self.spacing) {
                        ForEach(row.slots) { slot in
                            if let still = byID[slot.id] {
                                StillCard(still: still, boardID: boardID, pinnedCoverID: pinned, sequence: sequence, isSelecting: isSelecting)
                                    .frame(width: slot.width, height: row.height)
                            }
                        }
                    }
                }
            }
        case .columns:
            let count = GalleryArrangement.columnCount(width: Double(width), target: Double(260 * scale),
                                                       spacing: Double(Self.spacing))
            let columnWidth = max(1, (width - Self.spacing * CGFloat(count - 1)) / CGFloat(count))
            let columns = cache.columns(group, count: count)
            HStack(alignment: .top, spacing: Self.spacing) {
                ForEach(columns.indices, id: \.self) { index in
                    LazyVStack(spacing: Self.spacing) {
                        ForEach(columns[index], id: \.self) { id in
                            if let still = byID[id] {
                                StillCard(still: still, boardID: boardID, pinnedCoverID: pinned, sequence: sequence, isSelecting: isSelecting)
                                    .frame(width: columnWidth, height: columnWidth / cache.ratio(id))
                            }
                        }
                    }
                    .frame(width: columnWidth)
                }
            }
        case .grid:
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200 * scale, maximum: 320 * scale), spacing: Self.spacing)],
                      alignment: .leading, spacing: Self.spacing) {
                ForEach(group.stills) { still in
                    StillCard(still: still, boardID: boardID, pinnedCoverID: pinned, sequence: sequence, isSelecting: isSelecting)
                        .aspectRatio(16 / 9, contentMode: .fit)
                }
            }
        }
    }

    private func emptyState(_ options: GalleryViewOptions, query: String) -> some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = options.isFiltered && cache.total > 0
        let (heading, symbol, text): (String, String, String) = {
            if filtered {
                return ("No stills match these filters", "line.3.horizontal.decrease.circle",
                        "Clear the filters to see every still here.")
            }
            if !trimmed.isEmpty {
                return ("No matches for “\(trimmed)”", "magnifyingglass", "Check the spelling or clear the filter.")
            }
            if let board = cache.board {
                return ("Nothing on \(board.name) yet", "square.grid.2x2",
                        "Drag stills onto this board's card, or right-click a still and choose Add to Board.")
            }
            return ("No stills yet", "photo.on.rectangle",
                    "While something plays, press G to save the frame. It shows up here, ready for a board.")
        }()
        return ContentUnavailableView {
            Label(heading, systemImage: symbol)
        } description: {
            Text(text)
        } actions: {
            if filtered {
                Button("Clear Filters", action: clearFilters)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }
}

// MARK: - Cards

/// A still at its card's size. The title and moment show on hover; click
/// to open it large; drag it onto a board.
struct StillCard: View {
    let still: GalleryStillSummary
    /// The board on screen, for Remove from This Board and Use as Cover.
    let boardID: String?
    /// The board's chosen cover, if any.
    let pinnedCoverID: String?
    /// The screen's stills in order, for stepping through them.
    let sequence: [String]
    /// Some still on this screen is picked.
    let isSelecting: Bool
    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState
    @State private var isHovered = false

    private var detail: String {
        [still.momentLabel, still.ratioLabel].compactMap { $0 }.joined(separator: " · ")
    }

    private func openStill() {
        windowSession.open(still, in: sequence, boardID: boardID)
    }

    private var isSelected: Bool { windowSession.selectedStills.contains(still.id) }

    /// A click opens the still; ⌘-click picks it, ⇧-click picks a run of
    /// stills, and while any are picked a click adds or removes one.
    private func click() {
        let flags = NSEvent.modifierFlags
        if flags.contains(.shift) {
            windowSession.extendStillSelection(to: still.id, in: sequence)
        } else if flags.contains(.command) || isSelecting {
            windowSession.toggleStillSelection(still.id)
        } else {
            openStill()
        }
    }

    /// What Export from this card writes: the picked stills when this card
    /// is one of them, else this still alone. In screen order.
    private var exportIDs: [String] {
        guard isSelected, windowSession.selectedStills.count > 1 else { return [still.id] }
        return sequence.filter { windowSession.selectedStills.contains($0) }
    }

    var body: some View {
        StillImage(stillID: still.id, thumbnail: true, isLogo: still.artwork == .logo)
            .overlay(alignment: .bottomLeading) {
                if isHovered {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(still.caption).font(.callout.weight(.medium)).lineLimit(1)
                        Text(detail).font(.caption).monospacedDigit().opacity(0.85).lineLimit(1)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.top, 18)
                    .padding(.bottom, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary),
                                  lineWidth: isSelected ? 3 : 1)
            }
            .overlay(alignment: .topTrailing) {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.white, Color.accentColor)
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering }
            }
            .onTapGesture(perform: click)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(isSelected ? AccessibilityTraits([.isButton, .isSelected]) : .isButton)
            .accessibilityLabel("\(still.caption), \(detail)")
            .accessibilityAction(.default, openStill)
            .accessibilityAction(named: isSelected ? "Deselect" : "Select") { windowSession.toggleStillSelection(still.id) }
            .draggable(GalleryDrag.payload(still.id)) {
                StillImage(stillID: still.id, thumbnail: true, isLogo: still.artwork == .logo)
                    .frame(width: 160, height: 160 / CGFloat(max(0.5, still.aspectRatio ?? 16 / 9)))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .help(still.caption)
            .contextMenu {
                Button("Open", action: openStill)
                if still.canPlayFromHere {
                    Button("Play from Here") { LibraryStore.shared.playGalleryStill(still, appState: appState) }
                }
                AddToBoardMenu(stillID: still.id) {
                    windowSession.boardEditor = BoardEditorRequest(mode: .create(parentID: nil, adding: still.id))
                }
                StillTagsMenu(still: still, onNewTag: openStill)
                Divider()
                Button(isSelected ? "Deselect" : "Select") { windowSession.toggleStillSelection(still.id) }
                Button(exportIDs.count == 1 ? "Export Still…" : "Export \(exportIDs.count) Selected Stills…") {
                    GalleryTransferService.shared.exportInteractively(stillIDs: exportIDs, appState: appState)
                }
                .disabled(GalleryTransferService.shared.isBusy || AppLock.shared.isLocked)
                if let boardID {
                    Divider()
                    if pinnedCoverID == still.id {
                        Button("Use Newest Stills as Cover") { setCover(nil, on: boardID) }
                    } else {
                        Button("Use as Board Cover") { setCover(still.id, on: boardID) }
                    }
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

    private func setCover(_ stillID: String?, on boardID: String) {
        LibraryStore.shared.perform { try LibraryStore.shared.setGalleryBoardCover(boardID: boardID, stillID: stillID) }
    }
}

/// A board as a collage of its stills with its name and counts. Click to
/// open its page; drop stills on it to add them; drag it onto a board
/// beside it to take that board's place.
struct BoardCard: View {
    let board: GalleryBoardSummary
    @Environment(WindowSession.self) private var windowSession
    @State private var isTargeted = false

    private func openBoard() {
        windowSession.navigateTo(.board(board.id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            BoardCollage(stillIDs: board.collageStillIDs,
                         placeholder: board.boardCount > 0 ? "square.stack" : "square.grid.2x2")
                .aspectRatio(3 / 2, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isTargeted ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: isTargeted ? 3 : 1))
            VStack(alignment: .leading, spacing: 2) {
                Text(board.name).font(.headline).lineLimit(1)
                Text(Self.counts(board)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: openBoard)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(board.name), \(Self.counts(board))")
        .accessibilityAction(.default, openBoard)
        .help("Open \(board.name)")
        .contextMenu { BoardActions(board: board) }
        .draggable(GalleryDrag.boardPayload(board.id)) {
            Label(board.name, systemImage: "square.grid.2x2")
                .padding(8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        }
        .dropDestination(for: String.self) { items, _ in
            if let moved = GalleryDrag.boardIDs(items).first { return GalleryDrag.place(moved, at: board) }
            return GalleryDrag.drop(items, on: board)
        } isTargeted: { isTargeted = $0 }
    }

    /// "12 stills · 2 boards".
    static func counts(_ board: GalleryBoardSummary) -> String {
        var parts = [board.stillCount == 1 ? "1 still" : "\(board.stillCount) stills"]
        if board.boardCount > 0 { parts.append(board.boardCount == 1 ? "1 board" : "\(board.boardCount) boards") }
        return parts.joined(separator: " · ")
    }
}

/// One large still and up to two small ones beside it.
struct BoardCollage: View {
    let stillIDs: [String]
    let placeholder: String

    var body: some View {
        GeometryReader { proxy in
            let tiles = GalleryCollageLayout.tiles(count: stillIDs.count, in: proxy.size)
            ZStack(alignment: .topLeading) {
                Rectangle().fill(.quaternary)
                if tiles.isEmpty {
                    Image(systemName: placeholder)
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                // Each tile gets a fixed frame at a fixed place, whatever the
                // shape of the still in it.
                ForEach(tiles.indices, id: \.self) { index in
                    StillImage(stillID: stillIDs[index], thumbnail: true, isLogo: isLogo(stillIDs[index]))
                        .frame(width: tiles[index].width, height: tiles[index].height)
                        .offset(x: tiles[index].minX, y: tiles[index].minY)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .clipped()
        }
        .accessibilityHidden(true)
    }

    private func isLogo(_ stillID: String) -> Bool {
        let store = LibraryStore.shared
        return store.readForDisplay(or: nil, { try store.galleryStill(id: stillID) })?.artwork == .logo
    }
}

// MARK: - Images

/// A still's image, filled into its frame. Thumbnails for cards; the full
/// frame, bounded for the screen, in the still view.
struct StillImage: View {
    let stillID: String
    let thumbnail: Bool
    /// A title logo is shown whole, on the dark ground its light lettering
    /// is drawn for.
    var isLogo = false
    @State private var loaded: LoadedImage?

    struct LoadedImage {
        let url: URL
        let image: NSImage
    }

    var body: some View {
        let store = LibraryStore.shared
        let url = thumbnail ? store.stillThumbnailURL(id: stillID) : store.stillImageURL(id: stillID)
        // A cached image shows at once, so stepping through stills never
        // flashes the previous frame or an empty one.
        let image = StillImageCache.shared.cached(at: url) ?? (loaded?.url == url ? loaded?.image : nil)
        // The image sits in an overlay so the frame alone decides the size:
        // a filled image reports more than its frame (a 2.39:1 frame in a
        // square cell is far wider), and as the view itself it pushed past
        // grid cells and collage tiles and covered its neighbours.
        Rectangle()
            .fill(isLogo ? AnyShapeStyle(Color(white: 0.12)) : AnyShapeStyle(.quaternary))
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().interpolation(.high)
                        .aspectRatio(contentMode: isLogo ? .fit : .fill)
                        .padding(isLogo ? 8 : 0)
                }
            }
            .clipped()
            .task(id: url) {
                let image = await StillImageCache.shared.image(at: url, fallback: thumbnail ? store.stillImageURL(id: stillID) : nil,
                                                               maxDimension: thumbnail ? GalleryFiles.thumbnailDimension
                                                                   : StillImageCache.fullDimension)
                if let image { loaded = LoadedImage(url: url, image: image) }
            }
    }
}

/// Decoded still images, shared by every gallery view. Bounded by memory,
/// not only by count: a 4K frame decoded for the still view costs about
/// 33 MB, a thumbnail about 3 MB.
@MainActor
final class StillImageCache {
    static let shared = StillImageCache()
    /// Longest side of a full frame as the still view decodes it: the
    /// still's own size for anything a film or a poster gives, so zooming
    /// shows every pixel.
    static let fullDimension = 8192
    /// Decoded bytes the cache aims to stay under.
    static let byteLimit = 384 * 1024 * 1024
    private let cache = NSCache<NSURL, NSImage>()

    private init() {
        cache.countLimit = 400
        cache.totalCostLimit = Self.byteLimit
    }

    /// Bytes of the decoded pixels.
    static func cost(of image: NSImage) -> Int {
        let pixels = image.representations.map { $0.pixelsWide * $0.pixelsHigh }.max() ?? 0
        let points = Int(image.size.width * image.size.height)
        return max(1, pixels, points) * 4
    }

    func cached(at url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    /// The image at `url`, or at `fallback` when it can't be read (a
    /// thumbnail that was never written).
    func image(at url: URL, fallback: URL?, maxDimension: Int) async -> NSImage? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        var image = await GalleryFiles.load(url, maxDimension: maxDimension)
        if image == nil, let fallback { image = await GalleryFiles.load(fallback, maxDimension: maxDimension) }
        if let image { cache.setObject(image, forKey: url as NSURL, cost: Self.cost(of: image)) }
        return image
    }
}
