import SwiftUI

/// Library view: one collection, filtered by the window's global search field, real sort picker, and
/// an adaptive poster grid whose cards fill their cells.
struct LibraryView: View {
    let collection: LibraryCollection

    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState
    @State private var providerAssignment: ProviderAssignment?
    @State private var showUnresolved = false
    @State private var unresolved = UnresolvedSummary()
    /// Non-nil while bulk-selecting.
    @State private var selection: Set<String>?
    @State private var confirmBulkRemove = false
    /// The card being dragged to a new place.
    @State private var draggedID: String?
    /// The arrangement being tried during a drag; saved once when it ends.
    @State private var dragOrder: [String]?
    /// When the cards last shifted: lets that animation settle before the
    /// card now passing under the pointer can trigger another shift.
    @State private var lastShift = Date.distantPast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrangement = Arrangement()

    typealias SortOrder = LibrarySortOrder

    /// The collection as last read and arranged, reused until the library,
    /// the collection's options or the search change: selecting, dragging
    /// and hovering re-render the body, and reading and sorting 10,000
    /// titles each time froze the window.
    @MainActor
    final class Arrangement {
        private struct StoreKey: Equatable {
            var version: UInt64
            var collection: LibraryCollection
        }

        struct Key: Equatable {
            var version: UInt64
            var collection: LibraryCollection
            var options: LibraryViewOptions
            var query: String
        }

        private var storeKey: StoreKey?
        private var cachedAll: [StoredMediaItem] = []
        private var key: Key?
        private(set) var all: [StoredMediaItem] = []
        /// Read at most once per library change, and only for a selection:
        /// every render of one needs them.
        var allIDs: Set<String> {
            if let readIDs { return readIDs }
            let ids = Set(cachedAll.map(\.id))
            readIDs = ids
            return ids
        }

        private var readIDs: Set<String>?
        private(set) var arranged: [StoredMediaItem] = []
        private(set) var artwork: [LibraryArtworkItem] = []
        private(set) var artworkByID: [String: LibraryArtworkItem] = [:]
        private(set) var itemsByID: [String: StoredMediaItem] = [:]
        /// Release Date sort only: titles shown without a full release date
        /// (asked for first by the background fill), and how many of them
        /// have no year either and are listed last.
        private(set) var undatedIDs: [String] = []
        private(set) var unknownCount = 0
        /// What the Type and Source filters offer, read once per library
        /// change rather than from every title on every render.
        private(set) var categories: Set<MediaCategory> = []
        private(set) var providerNames: Set<String> = []
        private(set) var providers: [String] = []

        func update(_ key: Key, unfiltered: () -> [StoredMediaItem], arranged: ([StoredMediaItem]) -> [StoredMediaItem]) {
            guard key != self.key else { return }
            let currentStoreKey = StoreKey(version: key.version, collection: key.collection)
            if currentStoreKey != self.storeKey {
                cachedAll = unfiltered()
                readIDs = nil
                categories = Set(cachedAll.map { MediaCategory.of($0.mediaType) })
                providerNames = Set(cachedAll.map(\.providerName))
                providers = providerNames.sorted()
                self.storeKey = currentStoreKey
            }
            all = cachedAll
            self.arranged = arranged(all)
            artwork = self.arranged.map { LibraryArtworkItem(id: $0.id, url: LibraryStore.shared.displayPosterURL(for: $0) ?? $0.bannerURL) }
            artworkByID = Dictionary(artwork.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            itemsByID = Dictionary(self.arranged.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if key.options.sort == .releaseYear {
                let undated = self.arranged.filter { $0.releaseDate == nil }
                undatedIDs = undated.map(\.id)
                unknownCount = undated.lazy.filter { $0.releaseYear == nil }.count
            } else {
                undatedIDs = []
                unknownCount = 0
            }
            self.key = key
        }
    }

    /// Sort and filters persist per collection (`UserPreferences`).
    private var options: LibraryViewOptions {
        appState.preferences.libraryViewOptions[collection.rawValue] ?? LibraryViewOptions()
    }

    private func option<Value>(_ keyPath: WritableKeyPath<LibraryViewOptions, Value>) -> Binding<Value> {
        Binding(
            get: { options[keyPath: keyPath] },
            set: { value in
                var updated = options
                updated[keyPath: keyPath] = value
                appState.preferences.libraryViewOptions[collection.rawValue] = updated
            },
        )
    }

    /// A remembered filter only applies while the collection still has
    /// titles it can match; otherwise it would hide everything unseen.
    private func activeFilters() -> (category: MediaCategory?, provider: String?) {
        Self.activeFilters(options: options, categories: arrangement.categories, providers: arrangement.providerNames)
    }

    /// Pure: the remembered filters that still match a title of the collection.
    static func activeFilters(options: LibraryViewOptions, categories: Set<MediaCategory>,
                              providers: Set<String>) -> (category: MediaCategory?, provider: String?) {
        let category = options.category.flatMap(MediaCategory.init(rawValue:)).flatMap { categories.contains($0) ? $0 : nil }
        let provider = options.provider.flatMap { providers.contains($0) ? $0 : nil }
        return (category, provider)
    }

    /// Observation hook — see LibraryStore.version.
    private var storeVersion: UInt64 { LibraryStore.shared.version }

    /// Library titles without a working source, read once per library,
    /// provider or profile change (DATA-04).
    @MainActor
    final class UnresolvedSummary {
        struct Key: Equatable {
            var version: UInt64
            var profileGeneration: UInt64
            var providers: UInt64
            var ready: Bool
        }
        private var key: Key?
        private(set) var groups: [LibraryStore.UnresolvedGroup] = []

        func update(_ key: Key, read: () -> [LibraryStore.UnresolvedGroup]) {
            guard key != self.key else { return }
            groups = read()
            self.key = key
        }
    }

    /// Outside the groups the user kept as they are.
    private func unresolvedCount() -> Int {
        let ready = appState.installedProviderKeys != nil
        unresolved.update(.init(version: storeVersion, profileGeneration: LibraryStore.shared.profileGeneration,
                                providers: appState.extensions.providerGeneration, ready: ready)) {
            guard ready else { return [] }
            let catalog = LibraryIdentityMigration.catalog(plugins: appState.providers)
            return LibraryStore.shared.readForDisplay(or: []) { try LibraryStore.shared.unresolvedGroups(providers: catalog) }
        }
        let kept = appState.preferences.keptGroups(for: ProfileStore.shared.activeID)
        return unresolved.groups.filter { !kept.contains($0.id) }.reduce(0) { $0 + $1.titles.count }
    }

    var body: some View {
        // At most one store read per library change: the menu, the filters
        // and every card's context menu share it.
        let _ = arrangement.update(
            .init(version: storeVersion, collection: collection, options: options.orderingAndFilters, query: windowSession.libraryFilter),
            unfiltered: { unfilteredItems() },
            arranged: { filteredAndSortedItems($0) }
        )
        let rearrangeable = canRearrange
        let items = Self.applying(dragOrder, to: arrangement.arranged)
        let searchQuery = windowSession.libraryFilter
        let needsSource = unresolvedCount()

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Spacer()

                    LibraryLayoutPicker(selection: option(\.displayMode))
                    viewOptionsMenu()

                    Button(selection == nil ? "Select" : "Done") {
                        selection = selection == nil ? [] : nil
                    }
                    .disabled(items.isEmpty && selection == nil)
                }

                if needsSource > 0 {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("\(needsSource) \(needsSource == 1 ? "title needs" : "titles need") a source")
                        Spacer()
                        Button("Review…") { showUnresolved = true }
                    }
                    .padding(10)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }

                if options.sort == .releaseYear, arrangement.unknownCount > 0 {
                    let count = arrangement.unknownCount
                    Text("\(count) \(count == 1 ? "title has" : "titles have") no release date yet and \(count == 1 ? "is" : "are") listed last.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if selection != nil {
                    bulkBar(selection: chosenIDs, items: items)
                }

                if items.isEmpty {
                    ContentUnavailableView(
                        searchQuery.isEmpty
                            ? "No titles in \(collection.title)"
                            : "No matches for “\(searchQuery)”",
                        systemImage: searchQuery.isEmpty ? collection.icon : "magnifyingglass",
                        description: Text(
                            searchQuery.isEmpty
                                ? collection.emptyMessage
                                : "Check your spelling or clear the filter.",
                        ),
                    )
                    .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    LibraryArtworkCollection(
                        entries: dragOrder == nil ? arrangement.artwork : items.compactMap { arrangement.artworkByID[$0.id] },
                        mode: options.displayMode
                    ) { entry, geometry, catalog in
                        if let item = arrangement.itemsByID[entry.id] {
                            libraryCard(item, entry: entry, geometry: geometry, catalog: catalog,
                                        items: items, rearrangeable: rearrangeable)
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 16)
            .padding(.bottom, 48)
        }
        // A release in the gaps between cards still lands.
        .onDrop(of: [.text], delegate: CardReorderDelegate(targetID: nil, draggedID: draggedID, move: { _ in }, finish: finishDrag))
        // SwiftUI reports no end for a drag released where nothing accepts
        // it (outside the window): the button coming up is the end.
        .task(id: draggedID) {
            guard draggedID != nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                if NSEvent.pressedMouseButtons & 1 == 0 {
                    finishDrag()
                    return
                }
            }
        }
        .onChange(of: collection) { _, _ in
            selection = nil
        }
        // A title has the same ID in every profile: the picks must not reach the next one's.
        .onChange(of: LibraryStore.shared.profileGeneration) { _, _ in
            selection = nil
            confirmBulkRemove = false
        }
        // Sorting by release date asks for the missing dates of what is shown first.
        .task(id: arrangement.undatedIDs) {
            guard !arrangement.undatedIDs.isEmpty else { return }
            LibraryMetadataHydrator.shared.prioritize(arrangement.undatedIDs)
        }
        .sheet(item: $providerAssignment) { assignment in
            ProviderAssignmentSheet(assignment: assignment)
        }
        .sheet(isPresented: $showUnresolved) {
            UnresolvedTitlesSheet(profileID: ProfileStore.shared.activeID, owner: LibraryStore.shared.identityOwnerToken)
        }
        .onExitCommand { selection = nil }
        .confirmationDialog(
            bulkRemoveTitle,
            isPresented: $confirmBulkRemove,
        ) {
            Button("Remove", role: .destructive) {
                let store = LibraryStore.shared
                store.perform {
                    if collection == .favorites {
                        try store.setFavorite(itemIDs: chosenIDs, isFavorite: false)
                    } else {
                        try store.setWatchType(itemIDs: chosenIDs, watchType: nil)
                    }
                }
                selection = []
            }
        } message: {
            Text(collection == .favorites ? "They stay in your other lists." : "Resume positions and favorites are kept.")
        }
        .onLock { confirmBulkRemove = false }
    }

    private func libraryCard(_ item: StoredMediaItem, entry: LibraryArtworkItem, geometry: ArtworkGeometry?,
                             catalog: LibraryArtworkCatalog, items: [StoredMediaItem], rearrangeable: Bool) -> some View {
        Button {
            if selection != nil {
                toggleSelection(item.id)
            } else {
                windowSession.openLibraryItem(
                    id: item.id,
                    provider: item.providerName,
                    providerID: item.providerID,
                    url: item.providerURL,
                )
            }
        } label: {
            PosterCard(
                title: item.title,
                subtitle: item.cardSubtitle,
                posterURL: LibraryStore.shared.displayPosterURL(for: item) ?? item.bannerURL,
                progressFraction: item.displayProgress,
                highlightBadge: item.newEpisodeCount > 0 ? "\(item.newEpisodeCount) NEW" : nil,
                isSelected: selection.map { $0.contains(item.id) },
                geometryHint: geometry,
                onGeometry: { catalog.record($0, for: entry) },
                onRest: selection == nil ? { await appState.prefetchDetails(for: item.detailCoordinate) } : nil,
            )
        }
        .buttonStyle(.plain)
        // The lifted card travels with the pointer; its slot stays open.
        .opacity(draggedID == item.id ? 0 : 1)
        .onDrag {
            guard canRearrange else { return NSItemProvider() }
            draggedID = item.id
            return NSItemProvider(object: item.id as NSString)
        } preview: {
            PosterCard(
                title: item.title,
                subtitle: item.cardSubtitle,
                posterURL: LibraryStore.shared.displayPosterURL(for: item) ?? item.bannerURL,
            )
            .frame(width: 170 * appState.preferences.posterScale)
        }
        .onDrop(of: [.text], delegate: CardReorderDelegate(
            targetID: item.id,
            draggedID: draggedID,
            move: { dragged in move(dragged, onto: item.id, in: items) },
            finish: finishDrag,
            accepts: acceptsDrop(on: entry, catalog: catalog),
        ))
        .contextMenu {
            WatchStatusMenu(current: item.watchType) { LibraryStore.shared.setWatchType($0, on: item) }
            // In Favorites this is what removing means, at the end of the menu.
            if collection != .favorites {
                Button {
                    LibraryStore.shared.toggleFavorite(item)
                } label: {
                    Label(item.isFavorite ? "Remove from Favorites" : "Add to Favorites",
                          systemImage: item.isFavorite ? "heart.slash" : "heart")
                }
            }
            AddToPageMenu(details: LibraryStore.shared.detailsPreview(for: item))
            SavePosterToGalleryButton(details: LibraryStore.shared.detailsPreview(for: item))
            ChangePosterMenuItems(details: LibraryStore.shared.detailsPreview(for: item))
            if item.mediaType != "Download", appState.isProviderMissing(item.providerID) {
                Button("Choose Provider…") {
                    providerAssignment = ProviderAssignment(id: item.id, title: item.title,
                        profileID: ProfileStore.shared.activeID,
                        owner: LibraryStore.shared.identityOwnerToken)
                }
            }
            if rearrangeable, items.count > 1 {
                Divider()
                Button("Move to Beginning") { place(item, atFront: true, in: items) }
                    .disabled(items.first?.id == item.id)
                Button("Move to End") { place(item, atFront: false, in: items) }
                    .disabled(items.last?.id == item.id)
            }
            Divider()
            if collection == .favorites {
                Button("Remove from Favorites", role: .destructive) {
                    LibraryStore.shared.perform { try LibraryStore.shared.setFavorite(itemIDs: [item.id], isFavorite: false) }
                }
            } else {
                Button("Remove from Library", role: .destructive) {
                    LibraryStore.shared.removeFromLibrary(item)
                }
            }
        }
    }

    private func acceptsDrop(on entry: LibraryArtworkItem, catalog: LibraryArtworkCatalog) -> Bool {
        guard options.displayMode == .categorized, let draggedID,
              let dragged = arrangement.artworkByID[draggedID] else { return true }
        return LibraryArtworkCategory(geometry: catalog.geometry(for: dragged))
            == LibraryArtworkCategory(geometry: catalog.geometry(for: entry))
    }

    // MARK: - Filters & bulk actions

    /// Single compact menu combining sort order and type/provider filters.
    private func viewOptionsMenu() -> some View {
        let categories = arrangement.categories
        let providers = arrangement.providers
        let filters = activeFilters()
        let active = filters.category != nil || filters.provider != nil
        let directions = options.sort.directionTitles
        let categoryFilter = Binding<MediaCategory?>(
            get: { filters.category },
            set: { option(\.category).wrappedValue = $0?.rawValue },
        )
        let providerFilter = Binding<String?>(
            get: { filters.provider },
            set: { option(\.provider).wrappedValue = $0 },
        )
        return Menu {
            Picker("Sort By", selection: option(\.sort)) {
                ForEach(SortOrder.allCases) { order in
                    Text(order.title).tag(order)
                }
            }
            .pickerStyle(.inline)
            if let directions {
                Picker("Order", selection: option(\.reversed)) {
                    Text(directions.natural).tag(false)
                    Text(directions.reversed).tag(true)
                }
                .pickerStyle(.inline)
            }
            Divider()
            Picker("Type", selection: categoryFilter) {
                Text("All Types").tag(MediaCategory?.none)
                ForEach(MediaCategory.allCases.filter(categories.contains)) { category in
                    Label(category.rawValue, systemImage: category.symbolName).tag(MediaCategory?.some(category))
                }
            }
            .pickerStyle(.inline)
            if providers.count > 1 {
                Picker("Provider", selection: providerFilter) {
                    Text("All Providers").tag(String?.none)
                    ForEach(providers, id: \.self) { provider in
                        Text(provider).tag(String?.some(provider))
                    }
                }
                .pickerStyle(.inline)
            }
            if active {
                Divider()
                Button("Clear Filters") {
                    categoryFilter.wrappedValue = nil
                    providerFilter.wrappedValue = nil
                }
            }
        } label: {
            Image(systemName: active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .imageScale(.large)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Sort and Filter")
        .help("Sort and filter")
    }

    private func bulkBar(selection: Set<String>, items: [StoredMediaItem]) -> some View {
        HStack(spacing: 12) {
            Text(selection.isEmpty ? "Select titles" : "\(selection.count) selected")
                .font(.callout.weight(.medium))
            Button(selection.count == items.count ? "Deselect All" : "Select All") {
                self.selection = selection.count == items.count ? [] : Set(items.map(\.id))
            }
            .buttonStyle(.borderless)
            Spacer()
            Menu("Change Status") {
                ForEach(WatchType.allCases) { type in
                    Button(type.label) {
                        LibraryStore.shared.perform { try LibraryStore.shared.setWatchType(itemIDs: selection, watchType: type) }
                        self.selection = []
                    }
                }
            }
            .fixedSize()
            .disabled(selection.isEmpty)
            Button("Merge") {
                LibraryStore.shared.perform { try LibraryStore.shared.mergeTitles(itemIDs: Array(selection)) }
                self.selection = []
            }
            .disabled(selection.count < 2)
            .help("Combine these titles into one entry with several sources, for the same show saved from different providers.")
            Button("Remove…", role: .destructive) { confirmBulkRemove = true }
                .disabled(selection.isEmpty)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.cardSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var bulkRemoveTitle: String {
        let count = chosenIDs.count
        return "Remove \(count) \(count == 1 ? "title" : "titles") from \(collection == .favorites ? "Favorites" : "the library")?"
    }

    /// What the bulk bar counts and changes.
    private var chosenIDs: Set<String> {
        Self.actionable(selection ?? [], in: arrangement.allIDs)
    }

    /// Pure: the picked titles the collection still holds. One that left it
    /// (dropped, removed) is not on screen any more and must not change. A
    /// text filter hides titles without unpicking them.
    static func actionable(_ selection: Set<String>, in collection: Set<String>) -> Set<String> {
        selection.intersection(collection)
    }

    private func toggleSelection(_ id: String) {
        guard var current = selection else { return }
        if current.contains(id) { current.remove(id) } else { current.insert(id) }
        selection = current
    }

    // MARK: - Query & Sort Helpers

    private func unfilteredItems() -> [StoredMediaItem] {
        let _ = storeVersion
        return Self.items(in: collection)
    }

    /// Every title of a collection, unsorted (the Home shelf reads the same).
    static func items(in collection: LibraryCollection) -> [StoredMediaItem] {
        let store = LibraryStore.shared
        switch collection {
        case .watching: return store.readForDisplay(or: [], { try store.items(withWatchType: .watching) })
        case .planToWatch: return store.readForDisplay(or: [], { try store.items(withWatchType: .planToWatch) })
        case .completed: return store.readForDisplay(or: [], { try store.items(withWatchType: .completed) })
        case .onHold: return store.readForDisplay(or: [], { try store.items(withWatchType: .onHold) })
        case .dropped: return store.readForDisplay(or: [], { try store.items(withWatchType: .dropped) })
        case .favorites: return store.readForDisplay(or: [], { try store.favorites })
        }
    }

    private func filteredAndSortedItems(_ all: [StoredMediaItem]) -> [StoredMediaItem] {
        var raw = all
        let filters = activeFilters()
        if let category = filters.category {
            raw = raw.filter { MediaCategory.of($0.mediaType) == category }
        }
        if let provider = filters.provider {
            raw = raw.filter { $0.providerName == provider }
        }
        return Self.arranged(raw, query: windowSession.libraryFilter, options: options, collection: collection)
    }

    /// A collection's titles in its remembered sort (the Home shelf shows
    /// the same order as the collection's own page).
    static func arranged(_ items: [StoredMediaItem], query: String = "", options: LibraryViewOptions,
                         collection: LibraryCollection) -> [StoredMediaItem] {
        filterAndSort(items, query: query, order: options.sort, reversed: options.reversed,
                      customPosition: collection == .favorites ? \.favoriteSortPosition : \.sortPosition)
    }

    // MARK: - Drag to rearrange

    /// Cards can be rearranged while every title of the collection is shown;
    /// a filtered or searched subset has no complete order to save.
    private var canRearrange: Bool {
        let filters = activeFilters()
        return selection == nil && filters.category == nil && filters.provider == nil
            && windowSession.libraryFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static let shiftDuration = 0.28

    /// Slides the dragged card into the target's place, starting from
    /// whatever order is shown. Nothing is saved until the drag ends.
    private func move(_ dragged: String, onto target: String, in items: [StoredMediaItem]) {
        guard canRearrange, Date().timeIntervalSince(lastShift) > Self.shiftDuration,
              let order = Self.reordered(items.map(\.id), moving: dragged, onto: target) else { return }
        lastShift = Date()
        withAnimation(reduceMotion ? nil : .smooth(duration: Self.shiftDuration)) { dragOrder = order }
    }

    /// Saves the tried arrangement as the collection's custom order.
    private func finishDrag() {
        guard draggedID != nil || dragOrder != nil else { return }
        if let dragOrder, saveCustomOrder(dragOrder), options.sort != .custom {
            option(\.sort).wrappedValue = .custom
        }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) { draggedID = nil }
        dragOrder = nil
    }

    /// The keyboard and VoiceOver route to the same arrangement as dragging.
    private func place(_ item: StoredMediaItem, atFront: Bool, in items: [StoredMediaItem]) {
        let order = (atFront ? [item.id] : []) + items.map(\.id).filter { $0 != item.id } + (atFront ? [] : [item.id])
        guard saveCustomOrder(order) else { return }
        withAnimation(reduceMotion ? nil : .smooth(duration: Self.shiftDuration)) {
            if options.sort != .custom { option(\.sort).wrappedValue = .custom }
        }
    }

    /// Saves `order` as the collection's custom order. Made while another
    /// sort shows, it replaces an earlier arrangement that isn't on screen,
    /// so that one can be brought back.
    private func saveCustomOrder(_ order: [String]) -> Bool {
        let store = LibraryStore.shared
        let favorites = collection == .favorites
        let sort = options.sort
        var replaced: [String: Double] = [:]
        guard store.perform({
            if sort != .custom {
                replaced = Self.replacedPlaces(in: try store.customPositions(favorites: favorites), by: order)
            }
            try store.setCustomOrder(itemIDs: order, favorites: favorites)
        }) else { return false }
        guard !replaced.isEmpty, let owner = try? store.captureProfileOperation() else { return true }
        appState.presentNotice("Custom order replaced", undo: { [replaced] in
            guard store.owns(owner), store.perform({
                try store.restoreCustomPositions(replaced, for: order, favorites: favorites)
            }) else { return }
            option(\.sort).wrappedValue = sort
        })
        return true
    }

    /// Pure: the hand-made places that a new order of these titles takes
    /// away. The other collections' titles keep theirs.
    static func replacedPlaces(in positions: [String: Double], by order: [String]) -> [String: Double] {
        let titles = Set(order)
        return positions.filter { titles.contains($0.key) }
    }

    /// Pure: `items` in the order of `ids`; titles the order does not name keep
    /// their relative order at the end. Each ID is read once and nothing is
    /// sorted: this runs on every render of a drag.
    static func applying(_ ids: [String]?, to items: [StoredMediaItem]) -> [StoredMediaItem] {
        guard let ids else { return items }
        let keyed = items.map { (id: $0.id, item: $0) }
        let byID = Dictionary(keyed.map { ($0.id, $0.item) }, uniquingKeysWith: { first, _ in first })
        let named = Set(ids)
        return ids.compactMap { byID[$0] } + keyed.filter { !named.contains($0.id) }.map(\.item)
    }

    /// Pure: `ids` with `dragged` moved to where `target` is (nil = no change).
    static func reordered(_ ids: [String], moving dragged: String, onto target: String) -> [String]? {
        guard dragged != target, let from = ids.firstIndex(of: dragged), let to = ids.firstIndex(of: target) else { return nil }
        var result = ids
        result.remove(at: from)
        result.insert(dragged, at: to)
        return result
    }

    /// Pure: text filter + sort (unit-tested).
    /// Ties fall back to recent activity (Release Date: to the name);
    /// `reversed` flips the primary key only, and titles without a release
    /// date or year stay last either way.
    static func filterAndSort(_ items: [StoredMediaItem], query rawQuery: String, order: SortOrder,
                              reversed: Bool = false,
                              customPosition: KeyPath<StoredMediaItem, Double?> = \.sortPosition) -> [StoredMediaItem] {
        var raw = items
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            raw = raw.filter { $0.title.localizedStandardContains(query) || ($0.userNote?.localizedStandardContains(query) ?? false) }
        }
        // Each title's keys are read once: reading a SwiftData property inside
        // the comparator cost ~0.8 s for 10,000 titles.
        /// `primary`: negative when `lhs` leads in the natural direction.
        func sorted<Key>(_ items: [StoredMediaItem], by key: (StoredMediaItem) -> Key,
                         _ primary: (Key, Key) -> Int) -> [StoredMediaItem] {
            items.map { (item: $0, key: key($0), updated: $0.lastUpdated, id: $0.id) }
                .sorted { lhs, rhs in
                    let result = primary(lhs.key, rhs.key)
                    if result != 0 { return reversed ? result > 0 : result < 0 }
                    if lhs.updated != rhs.updated { return lhs.updated > rhs.updated }
                    return lhs.id < rhs.id
                }
                .map(\.item)
        }
        func descending<Value: Comparable>(_ lhs: Value, _ rhs: Value) -> Int { lhs == rhs ? 0 : (lhs > rhs ? -1 : 1) }
        func alphabetical(_ lhs: String, _ rhs: String) -> Int {
            switch lhs.localizedStandardCompare(rhs) {
            case .orderedAscending: return -1
            case .orderedDescending: return 1
            case .orderedSame: return 0
            }
        }
        switch order {
        case .recentActivity:
            return sorted(raw, by: \.lastUpdated, descending)
        case .dateAdded:
            return sorted(raw, by: \.createdAt, descending)
        case .releaseYear:
            // The day when known, else the year; same day by name.
            return TitleMetadata.sortedByRelease(raw, reversed: reversed,
                                                 key: { TitleMetadata.releaseKey(date: $0.releaseDate, year: $0.releaseYear) },
                                                 title: \.title, tieBreak: { $0.id < $1.id })
        case .alphabetical:
            return sorted(raw, by: \.title, alphabetical)
        case .rating:
            return sorted(raw, by: \.userRating, descending)
        case .newEpisodes:
            return sorted(raw, by: \.newEpisodeCount, descending)
        case .custom:
            // Titles not placed yet (added since the last arrangement) lead,
            // newest first; the rest keep the order the user gave them.
            let keyed = raw.map { (item: $0, position: $0[keyPath: customPosition], created: $0.createdAt, id: $0.id) }
            return keyed.filter { $0.position == nil }.sorted { ($0.created, $0.id) > ($1.created, $1.id) }.map(\.item)
                + keyed.filter { $0.position != nil }.sorted { ($0.position ?? 0, $0.id) < ($1.position ?? 0, $1.id) }.map(\.item)
        }
    }
}


/// Live reordering: a dragged card resting on another one takes its place.
/// `targetID` nil = the space around the cards, which only accepts the drop.
private struct CardReorderDelegate: DropDelegate {
    let targetID: String?
    let draggedID: String?
    let move: (String) -> Void
    let finish: () -> Void
    var accepts = true

    func validateDrop(info: DropInfo) -> Bool { draggedID != nil && accepts }

    func dropEntered(info: DropInfo) { shift() }

    /// Pointer movement keeps asking, so a card that slid under the pointer
    /// while another shift was settling is still acted on.
    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard accepts else { return DropProposal(operation: .forbidden) }
        shift()
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard accepts else { return false }
        finish()
        return true
    }

    private func shift() {
        guard accepts, let draggedID, let targetID, draggedID != targetID else { return }
        move(draggedID)
    }
}

struct ProviderAssignment: Identifiable {
    let id: String
    let title: String
    let profileID: UUID
    let owner: ObjectIdentifier?
}

/// An explicit choice for entries whose installation was never recorded or
/// is no longer installed. The store performs the same snapshot-backed
/// atomic rekey. The choice can cover the other unresolved titles saved from
/// the same provider name and host, and is checked against the engine first.
struct ProviderAssignmentSheet: View {
    let assignment: ProviderAssignment
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID = ""
    @State private var failure: String?
    @State private var group: LibraryStore.ReassignmentGroup?
    @State private var includeSiblings = true
    @State private var isChecking = false
    /// The provider whose check failed; saving it again is the user's call.
    @State private var uncheckedID: String?

    private var providers: [LibraryIdentityMigration.Provider] {
        let catalog = LibraryIdentityMigration.catalog(plugins: appState.providers)
        var seen = Set<String>()
        return catalog.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
            .sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }
    }

    /// Providers that share a name are told apart by their extension.
    private func label(_ provider: LibraryIdentityMigration.Provider) -> String {
        guard let plugin = appState.providers.first(where: { $0.providerIds?.contains(provider.id) == true }) else {
            return "\(provider.name) — \(provider.id)"
        }
        let language = plugin.language.map { ", \($0.uppercased())" } ?? ""
        return "\(provider.name) — \(plugin.name) v\(plugin.version)\(language)"
    }

    private var siblings: [String] { includeSiblings ? group?.siblings ?? [] : [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Choose Provider").font(.title2)
            Text("Choose the installed provider for “\(assignment.title)”. Your notes, watch history, and playback settings will be kept.")
            if providers.isEmpty {
                Text("Install a provider from Extensions, then return here.").foregroundStyle(.secondary)
            } else {
                Picker("Provider", selection: $selectedID) {
                    Text("Choose a provider").tag("")
                    ForEach(providers, id: \.id) { provider in
                        Text(label(provider)).tag(provider.id)
                    }
                }
            }
            if let group, !group.siblings.isEmpty {
                Toggle(isOn: $includeSiblings) {
                    Text("Also apply to \(group.siblings.count) other \(group.siblings.count == 1 ? "title" : "titles") saved from “\(group.providerName)”\(group.host.map { " at \($0)" } ?? "")")
                }
            }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if isChecking { ProgressView().controlSize(.small); Text("Checking the provider…").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(uncheckedID == selectedID && !selectedID.isEmpty ? "Save Anyway" : "Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedID.isEmpty || isChecking || !appState.isEngineBootstrapped || AppLock.shared.isLocked)
            }
        }
        .padding(24)
        .frame(width: 460)
        .onAppear { group = try? LibraryStore.shared.reassignmentGroup(itemID: assignment.id, providers: providers) }
        .onChange(of: AppLock.shared.isLocked) { _, locked in if locked { dismiss() } }
        .onChange(of: ProfileStore.shared.activeID) { _, _ in dismiss() }
        .onChange(of: LibraryStore.shared.identityOwnerToken) { _, _ in dismiss() }
    }

    private var isCurrent: Bool {
        !AppLock.shared.isLocked && appState.isEngineBootstrapped
            && assignment.profileID == ProfileStore.shared.activeID
            && assignment.owner == LibraryStore.shared.identityOwnerToken
    }

    private func save() async {
        let providerID = selectedID
        guard isCurrent else {
            failure = "The library changed. Close this dialog and choose the title again."
            return
        }
        // The chosen provider must actually load this title before the
        // choice is recorded; a second Save overrides a failed check.
        if uncheckedID != providerID, let url = group?.url, !url.isEmpty {
            isChecking = true
            defer { isChecking = false }
            do {
                _ = try await DaemonClient.shared.details(provider: providerID, url: url)
            } catch {
                guard selectedID == providerID else { return }
                uncheckedID = providerID
                failure = "This provider couldn’t load “\(assignment.title)”: \(error.localizedDescription) Choose another provider, or save anyway."
                return
            }
            guard selectedID == providerID, isCurrent else {
                failure = "The library changed. Close this dialog and choose the title again."
                return
            }
        }
        do {
            let store = LibraryStore.shared
            let batch = try store.reassignableBatch(itemID: assignment.id, siblings: siblings, providerID: providerID)
            try store.reassignProvider(itemIDs: batch, providerID: providerID, providers: providers)
            dismiss()
        } catch { failure = error.localizedDescription }
    }
}

/// "N titles need a source" (DATA-04): each group of library titles saved
/// from a provider that is unknown or no longer installed, with the
/// installed providers that may serve it. Nothing is picked for the user;
/// a choice goes through the same checked, snapshot-backed rekey as
/// Choose Provider….
struct UnresolvedTitlesSheet: View {
    let profileID: UUID
    let owner: ObjectIdentifier?
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var windowSession
    @Environment(\.dismiss) private var dismiss
    @State private var groups: [LibraryStore.UnresolvedGroup] = []
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Titles Without a Source").font(.title2)
            Text("These titles were saved from providers that aren't installed. Choose a provider for each group, keep the titles as they are, or remove them from the library. Their history and notes stay.")
                .foregroundStyle(.secondary)
            if groups.isEmpty {
                Text("Every library title has a source.")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                List(groups) { group in
                    UnresolvedGroupRow(group: group, profileID: profileID, owner: owner,
                                       onSearch: search, onFailure: { failure = $0 })
                }
            }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 640, height: 560)
        .onAppear(perform: reload)
        .onChange(of: LibraryStore.shared.version) { _, _ in reload() }
        .onChange(of: appState.preferences.keptUnresolvedGroups) { _, _ in reload() }
        .onChange(of: AppLock.shared.isLocked) { _, locked in if locked { dismiss() } }
        .onChange(of: ProfileStore.shared.activeID) { _, _ in dismiss() }
        .onChange(of: LibraryStore.shared.identityOwnerToken) { _, _ in dismiss() }
    }

    private func reload() {
        guard appState.installedProviderKeys != nil else { groups = []; return }
        let catalog = LibraryIdentityMigration.catalog(plugins: appState.providers)
        let kept = appState.preferences.keptGroups(for: profileID)
        groups = LibraryStore.shared.readForDisplay(or: []) { try LibraryStore.shared.unresolvedGroups(providers: catalog) }
            .filter { !kept.contains($0.id) }
    }

    private func search(_ title: String) {
        dismiss()
        windowSession.search(for: title)
    }
}

private struct UnresolvedGroupRow: View {
    let group: LibraryStore.UnresolvedGroup
    let profileID: UUID
    let owner: ObjectIdentifier?
    let onSearch: (String) -> Void
    let onFailure: (String?) -> Void
    @Environment(AppState.self) private var appState
    @State private var selectedID = ""
    /// The provider whose check failed; using it anyway is the user's call.
    @State private var uncheckedID: String?
    @State private var isChecking = false
    @State private var showTitles = false
    @State private var confirmRemove = false

    private static let changed = "The library changed. Close this window and open it again."

    private var catalog: [LibraryIdentityMigration.Provider] {
        let catalog = LibraryIdentityMigration.catalog(plugins: appState.providers)
        var seen = Set<String>()
        return catalog.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
            .sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }
    }

    /// Site host by provider ID.
    private var sites: [String: String] {
        var sites: [String: String] = [:]
        for provider in DiscoverStore.shared.providers {
            if let id = provider.providerId, let host = URLComponents(string: provider.mainUrl)?.host { sites[id] = host }
        }
        return sites
    }

    private var isCurrent: Bool {
        !AppLock.shared.isLocked && appState.isEngineBootstrapped
            && profileID == ProfileStore.shared.activeID && owner == LibraryStore.shared.identityOwnerToken
    }

    var body: some View {
        let installed = catalog
        let candidates = LibraryIdentityMigration.candidates(providerName: group.providerName, host: group.host,
                                                             catalog: installed, sites: sites)
        let others = installed.filter { provider in !candidates.contains { $0.id == provider.id } }
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(group.providerName.isEmpty ? "Unknown provider" : group.providerName)
                    .font(.headline)
                Text([group.host, "\(group.titles.count) \(group.titles.count == 1 ? "title" : "titles")"]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Picker("Provider", selection: $selectedID) {
                    Text(candidates.isEmpty ? "No match. Choose a provider" : "Choose a provider").tag("")
                    ForEach(candidates) { candidate in
                        Text("\(candidate.provider.name) (\(Self.reason(candidate.reason)))").tag(candidate.id)
                    }
                    if !others.isEmpty {
                        Divider()
                        ForEach(others, id: \.id) { provider in
                            Text(provider.name).tag(provider.id)
                        }
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 260)
                Button(uncheckedID == selectedID && !selectedID.isEmpty ? "Use Anyway" : "Use") {
                    Task { await use() }
                }
                .disabled(selectedID.isEmpty || isChecking || !isCurrent)
                if isChecking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Keep as Is") { appState.preferences.keepUnresolvedGroup(group.id, for: profileID) }
                    .help("Hide these titles from this list; Choose Provider… on a title still works")
                Button("Remove…", role: .destructive) { confirmRemove = true }
            }
            DisclosureGroup("Titles", isExpanded: $showTitles) {
                ForEach(group.titles) { title in
                    HStack {
                        Text(title.name).lineLimit(1)
                        Spacer()
                        Button("Search Other Providers") { onSearch(title.name) }
                            .buttonStyle(.link)
                    }
                }
            }
        }
        .padding(.vertical, 6)
        .confirmationDialog(
            "Remove \(group.titles.count) \(group.titles.count == 1 ? "title" : "titles") from the library?",
            isPresented: $confirmRemove
        ) {
            Button("Remove", role: .destructive) { remove() }
        } message: {
            Text("They leave every collection and Favorites. Their history, notes and playback settings stay.")
        }
        .onLock { confirmRemove = false }
    }

    static func reason(_ reason: LibraryIdentityMigration.Candidate.Reason) -> String {
        switch reason {
        case .nameAndSite: return "same name and site"
        case .name: return "same name"
        case .site: return "same site"
        }
    }

    private func use() async {
        let providerID = selectedID
        guard isCurrent, let first = group.titles.first else { onFailure(Self.changed); return }
        let store = LibraryStore.shared
        let siblings: LibraryStore.ReassignmentGroup
        do { siblings = try store.reassignmentGroup(itemID: first.id, providers: catalog) }
        catch { onFailure(error.localizedDescription); return }
        // As in Choose Provider…: the provider must load one of these titles
        // first, and a second click uses it anyway.
        if uncheckedID != providerID, !siblings.url.isEmpty {
            isChecking = true
            defer { isChecking = false }
            do {
                _ = try await DaemonClient.shared.details(provider: providerID, url: siblings.url)
            } catch {
                guard selectedID == providerID else { return }
                uncheckedID = providerID
                onFailure("This provider couldn't load “\(first.name)”: \(error.localizedDescription) Choose another provider, or use it anyway.")
                return
            }
            guard selectedID == providerID, isCurrent else { onFailure(Self.changed); return }
        }
        do {
            let batch = try store.reassignableBatch(itemID: first.id, siblings: siblings.siblings, providerID: providerID)
            try store.reassignProvider(itemIDs: batch, providerID: providerID, providers: catalog)
            onFailure(nil)
        } catch { onFailure(error.localizedDescription) }
    }

    private func remove() {
        guard profileID == ProfileStore.shared.activeID, owner == LibraryStore.shared.identityOwnerToken,
              !AppLock.shared.isLocked else { onFailure(Self.changed); return }
        do {
            try LibraryStore.shared.removeFromLibrary(itemIDs: group.titles.map(\.id))
            onFailure(nil)
        } catch { onFailure("Couldn't remove the titles: \(error.localizedDescription)") }
    }
}
