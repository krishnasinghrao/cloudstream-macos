import SwiftUI

/// One of the user's library pages (ADR-0021): whole titles as posters and
/// single episodes as 16:9 cards, filtered by the window's search field.
struct LibraryPageView: View {
    let pageID: String

    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState
    @State private var cache = Cache()

    /// The page as last read, reused until the library, the sort or the
    /// filter changes: hovering re-renders the body.
    @MainActor
    final class Cache {
        struct Key: Equatable {
            var profileID: UUID
            var version: UInt64
            var pageID: String
            var options: LibraryViewOptions
            var query: String
        }

        private var key: Key?
        private(set) var page: LibraryPageSummary?
        private(set) var content = Content()
        private(set) var artwork: [LibraryArtworkItem] = []
        private(set) var entriesByID: [String: LibraryPageEntry] = [:]

        func update(_ key: Key, _ make: () -> (LibraryPageSummary?, Content)) {
            guard key != self.key else { return }
            (page, content) = make()
            artwork = content.titles.map { LibraryArtworkItem(id: $0.id, url: LibraryStore.shared.displayPosterURL(for: $0) ?? $0.bannerURL) }
            entriesByID = Dictionary(content.titles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            self.key = key
        }
    }

    /// A page's entries split for display, with each episode's history.
    struct Content {
        var titles: [LibraryPageEntry] = []
        var episodes: [LibraryPageEntry] = []
        var progress: [String: EpisodeProgressSnapshot] = [:]
        /// The order shown, which the sort menu ticks.
        var sort: LibrarySortOrder = .dateAdded

        var isEmpty: Bool { titles.isEmpty && episodes.isEmpty }
    }

    private var optionsKey: String { "page:\(pageID)" }

    private var options: LibraryViewOptions {
        appState.preferences.libraryViewOptions[optionsKey] ?? LibraryViewOptions()
    }

    var body: some View {
        let query = windowSession.libraryFilter
        let _ = cache.update(.init(profileID: ProfileStore.shared.activeID, version: LibraryStore.shared.version, pageID: pageID, options: options.orderingAndFilters, query: query)) {
            let store = LibraryStore.shared
            let page = store.readForDisplay(or: nil, { try store.page(id: pageID) })
            return (page, Self.load(pageID: pageID, query: query, options: options, store: store))
        }
        let content = cache.content

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                if let page = cache.page {
                    header(page)
                    if content.isEmpty {
                        ContentUnavailableView(
                            query.isEmpty ? "Nothing on \(page.name) yet" : "No matches for “\(query)”",
                            systemImage: query.isEmpty ? "rectangle.stack" : "magnifyingglass",
                            description: Text(query.isEmpty
                                ? "Right-click a title or an episode anywhere in CloudStream and choose Add to Page."
                                : "Check your spelling or clear the filter."),
                        )
                        .frame(maxWidth: .infinity, minHeight: 300)
                    } else {
                        sections(content)
                    }
                } else {
                    ContentUnavailableView("Page Not Found", systemImage: "rectangle.stack",
                                           description: Text("This page was deleted."))
                        .frame(maxWidth: .infinity, minHeight: 300)
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 16)
            .padding(.bottom, 48)
        }
        .navigationTitle(AppLock.shared.isLocked ? "CloudStream" : cache.page?.name ?? "Page")
    }

    // MARK: - Layout

    private func header(_ page: LibraryPageSummary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Spacer()
            LibraryLayoutPicker(selection: Binding(get: { options.displayMode }, set: { update(\.displayMode, $0) }))
            sortMenu
            Menu {
                Button("Rename Page…") {
                    windowSession.pageEditor = PageEditorRequest(mode: .rename(pageID: page.id, currentName: page.name))
                }
                Button("Delete Page…", role: .destructive) { windowSession.pageToDelete = page }
            } label: {
                Image(systemName: "ellipsis.circle").imageScale(.large)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Page Actions")
            .help("Rename or delete this page")
        }
    }

    /// The orders a page offers.
    static let sortOrders: [LibrarySortOrder] = [.custom, .dateAdded, .releaseYear, .alphabetical]

    /// The order a page shows. Its options start with an order pages don't
    /// offer, which means that none was picked: an arranged page then keeps
    /// its arrangement, and any other one shows the newest entries first.
    static func effectiveSort(_ options: LibraryViewOptions, entries: [LibraryPageEntry]) -> LibrarySortOrder {
        if sortOrders.contains(options.sort) { return options.sort }
        return entries.contains { $0.sortPosition != nil } ? .custom : .dateAdded
    }

    private var sortMenu: some View {
        let order = Binding(
            get: { cache.content.sort },
            set: { update(\.sort, $0) },
        )
        return Menu {
            Picker("Sort By", selection: order) {
                ForEach(Self.sortOrders) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            let directions = order.wrappedValue.directionTitles
            if let directions {
                Picker("Order", selection: Binding(get: { options.reversed }, set: { update(\.reversed, $0) })) {
                    Text(directions.natural).tag(false)
                    Text(directions.reversed).tag(true)
                }
                .pickerStyle(.inline)
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down.circle").imageScale(.large)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Sort")
        .help("Sort this page")
    }

    @ViewBuilder
    private func sections(_ content: Content) -> some View {
        let scale = appState.preferences.posterScale
        if !content.titles.isEmpty {
            section("Titles") {
                LibraryArtworkCollection(entries: cache.artwork, mode: options.displayMode) { entry, geometry, catalog in
                    if let saved = cache.entriesByID[entry.id] {
                        PageEntryCard(entry: saved, progress: nil, geometryHint: geometry,
                                      onGeometry: { catalog.record($0, for: entry) })
                    }
                }
            }
        }
        if !content.episodes.isEmpty {
            section("Episodes") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 240 * scale, maximum: 320 * scale), spacing: 20)], spacing: 24) {
                    ForEach(content.episodes, id: \.id) { entry in
                        PageEntryCard(entry: entry, progress: content.progress[entry.id])
                    }
                }
            }
        }
    }

    private func section(_ title: String, @ViewBuilder grid: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.weight(.semibold))
            grid()
        }
    }

    private func update<Value>(_ keyPath: WritableKeyPath<LibraryViewOptions, Value>, _ value: Value) {
        var updated = options
        updated[keyPath: keyPath] = value
        appState.preferences.libraryViewOptions[optionsKey] = updated
    }

    // MARK: - Pure helpers (unit-tested)

    /// Reads a page the way its screen and the Home row both show it.
    static func load(pageID: String, query: String, options: LibraryViewOptions, store: LibraryStore) -> Content {
        let entries = store.readForDisplay(or: [], { try store.pageEntries(pageID: pageID) })
        let releaseKeys = effectiveSort(options, entries: entries) == .releaseYear
            ? store.readForDisplay(or: [:], { try store.releaseKeys(itemIDs: Set(entries.map(\.itemID))) })
            : [:]
        return content(entries, query: query, options: options, releaseKeys: releaseKeys, store: store)
    }

    /// Filters by title or episode name and sorts (`effectiveSort`): in the
    /// given order, newest first, by name (episodes by show, then season and
    /// number), or by release date (`releaseKeys` by title ID; episodes by
    /// their show's date).
    static func content(_ entries: [LibraryPageEntry], query rawQuery: String, options: LibraryViewOptions,
                        releaseKeys: [String: Date], store: LibraryStore = .shared) -> Content {
        let sort = effectiveSort(options, entries: entries)
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = query.isEmpty ? entries : entries.filter {
            $0.title.localizedStandardContains(query) || ($0.episodeName?.localizedStandardContains(query) ?? false)
        }
        let byName = sort == .alphabetical
        func ordered(_ lhs: LibraryPageEntry, _ rhs: LibraryPageEntry) -> Bool {
            if byName {
                switch lhs.title.localizedStandardCompare(rhs.title) {
                case .orderedAscending: return !options.reversed
                case .orderedDescending: return options.reversed
                case .orderedSame:
                    let left = (lhs.season ?? 0, lhs.episode ?? 0), right = (rhs.season ?? 0, rhs.episode ?? 0)
                    if left != right { return options.reversed ? left > right : left < right }
                }
            } else if lhs.addedAt != rhs.addedAt {
                return options.reversed ? lhs.addedAt < rhs.addedAt : lhs.addedAt > rhs.addedAt
            }
            return lhs.id < rhs.id
        }
        let sorted: [LibraryPageEntry]
        switch sort {
        case .custom:
            sorted = matching
        case .releaseYear:
            sorted = TitleMetadata.sortedByRelease(matching, reversed: options.reversed, key: { releaseKeys[$0.itemID] }, title: \.title) {
                let left = ($0.season ?? 0, $0.episode ?? 0), right = ($1.season ?? 0, $1.episode ?? 0)
                return left != right ? left < right : $0.id < $1.id
            }
        default:
            sorted = matching.sorted(by: ordered)
        }
        let episodes = sorted.filter(\.isEpisode)
        var progress: [String: EpisodeProgressSnapshot] = [:]
        for (itemID, group) in Dictionary(grouping: episodes, by: \.itemID) {
            let history = store.readForDisplay(or: [:], { try store.episodeProgress(itemID: itemID, episodes: group.compactMap(\.episodeDto)) })
            for entry in group { if let data = entry.episodeData { progress[entry.id] = history[data] } }
        }
        return Content(titles: sorted.filter { !$0.isEpisode }, episodes: episodes, progress: progress, sort: sort)
    }
}

/// A page entry as a card: a poster that opens the title, or a 16:9
/// episode card that plays the episode. Used on pages and the Home row.
struct PageEntryCard: View {
    let entry: LibraryPageEntry
    let progress: EpisodeProgressSnapshot?
    var layout: ArtworkCardLayout = .grid
    var geometryHint: ArtworkGeometry? = nil
    var onGeometry: ((ArtworkGeometry) -> Void)? = nil
    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState

    var body: some View {
        Button {
            if entry.isEpisode { LibraryStore.shared.playPageEpisode(entry, appState: appState) } else { openTitle() }
        } label: {
            if entry.isEpisode {
                EpisodeCard(title: episodeTitle,
                            showTitle: entry.title,
                            thumbnailURL: entry.episodeThumbnailURL ?? entry.bannerURL ?? entry.posterURL,
                            isDub: entry.audio == "dub", progress: progress)
            } else {
                PosterCard(title: entry.title, subtitle: MediaTypeDisplay.name(for: entry.mediaType),
                           posterURL: LibraryStore.shared.displayPosterURL(for: entry) ?? entry.bannerURL, layout: layout,
                           geometryHint: geometryHint, onGeometry: onGeometry)
            }
        }
        .buttonStyle(.plain)
        .help(helpText)
        .contextMenu {
            let details = LibraryStore.shared.detailsPreview(for: entry)
            if entry.isEpisode {
                Button("Play Episode") { LibraryStore.shared.playPageEpisode(entry, appState: appState) }
                Button("Open Show", action: openTitle)
            } else {
                Button("Open", action: openTitle)
            }
            AddToPageMenu(details: details, episode: entry.episodeDto)
            SavePosterToGalleryButton(details: details)
            ChangePosterMenuItems(details: details)
            Divider()
            Button("Remove from Page", role: .destructive) {
                LibraryStore.shared.perform { try LibraryStore.shared.removePageEntry(id: entry.id) }
            }
        }
    }

    private var episodeTitle: String {
        [entry.episodeLabel, entry.episodeName].compactMap { $0 }.joined(separator: " · ").nonEmpty ?? "Episode"
    }

    /// With Show posters only the card has no text, so the tooltip names
    /// the episode and its show.
    private var helpText: String {
        guard entry.isEpisode else { return "Open \(entry.title)" }
        return UserPreferences.shared.showPostersOnly ? "Play \(episodeTitle) — \(entry.title)" : "Play this episode"
    }

    private func openTitle() {
        windowSession.openLibraryItem(id: entry.itemID, provider: entry.providerName,
                                      providerID: entry.providerID, url: entry.providerURL)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
