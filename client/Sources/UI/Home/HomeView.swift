import SwiftUI

/// Home (ADR-0027): a hero of suggestions from the user's own library,
/// Continue Watching, a library row the user picks (a watch status, Favorites
/// or one of their pages, in the same order as its own Library screen), a few
/// rows of suggestions, then the provider's homepage.
struct HomeView: View, Equatable {
    /// The window's passes make this view anew; only another service is news.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.service === rhs.service }

    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var windowSession
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var service: RecommendationService = .shared
    /// The page's size; only the hero reads it, so resizing the window does
    /// not read the library again.
    @State private var page = HomePageSize()
    /// The hero is behind the toolbar, not yet scrolled out from under it.
    @State private var heroUnderToolbar = true

    /// Reading the store version registers observation: any library mutation
    /// invalidates this body. No `.id()` identity nukes.
    private var storeVersion: UInt64 { LibraryStore.shared.version }

    var body: some View {
        let _ = storeVersion
        let store = LibraryStore.shared
        let plan = appState.preferences.showSuggestions ? service.plan : HomePlan()
        let inProgress = store.readForDisplay(or: [], { try store.continueWatching })
        // A brand new library gets one hint instead of a row of empty boxes.
        let isNew = inProgress.isEmpty && store.readForDisplay(or: false, { try store.isEmptyLibrary() })
        let hasHero = !plan.hero.isEmpty || (appState.preferences.showSuggestions && service.expectsHero)
        // Where the toolbar is solid the hero starts below it, as on a
        // title's page.
        let bleeds = hasHero && ArtworkHero.runsUnderToolbar(in: windowSession, colorScheme: colorScheme)
        let clearToolbar = bleeds && heroUnderToolbar

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 32) {
                if hasHero {
                    HomeHeroSlot(picks: plan.hero, page: page, onShown: service.noteShown)
                        .padding(.bottom, -8)
                }
                if isNew {
                    welcome
                } else {
                    if !inProgress.isEmpty || plan.isEmpty {
                        continueWatchingSection(inProgress)
                    }
                    HomeLibraryRow()
                }
                ForEach(plan.rows) { row in
                    HomeSuggestionRow(row: row, onShown: service.noteShown)
                }
                if appState.preferences.showDiscoverOnHome {
                    // Beside suggestions the provider's page starts short, so
                    // the user's own titles are not buried again.
                    DiscoverSection(startsShort: !plan.isEmpty && !isNew)
                }
            }
            .padding(.top, hasHero ? 0 : 24)
            .padding(.bottom, 24)
            // A hero nobody made room for (the first titles of a new library)
            // slides the page down instead of making it jump.
            .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: hasHero)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { page.size = $0 }
        .onScrollGeometryChange(for: Bool.self) {
            $0.contentOffset.y < HomeHero.size(in: $0.containerSize).height - HomeHero.fade / 2 - Self.toolbarHeight
        } action: { _, under in heroUnderToolbar = under }
        .ignoresSafeArea(edges: bleeds ? .top : [])
        // Over the artwork the toolbar shows its controls alone; its own
        // background and title come back once the rows pass under it. An
        // empty title keeps its place, so the search field doesn't move.
        .toolbarBackgroundVisibility(clearToolbar ? .hidden : .automatic, for: .windowToolbar)
        .navigationTitle(clearToolbar ? "" : "Home")
        .background(SuggestionsRefresh(service: service))
    }

    /// About the title bar and toolbar together.
    private static let toolbarHeight: CGFloat = 60

    private var welcome: some View {
        ContentUnavailableView {
            Label("Your Home grows with you", systemImage: "sparkles.tv")
        } description: {
            Text("Save titles or start watching something. CloudStream then brings back what you meant to watch, and what fits your taste, right here.")
        } actions: {
            Button("Search for a Title") { windowSession.navigateTo(.search) }
        }
        .frame(height: 220)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, HomeHero.margin)
    }

    // MARK: - Continue Watching

    private func continueWatchingSection(_ items: [StoredMediaItem]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Continue Watching")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(.horizontal, HomeHero.margin)

            if items.isEmpty {
                ContentUnavailableView(
                    "No titles in progress",
                    systemImage: "play.circle",
                    description: Text("Start watching any movie or episode to pick up where you left off."),
                )
                .frame(height: 180)
                .padding(.horizontal, HomeHero.margin)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(items) { item in
                            ContinueWatchingCard(
                                item: item,
                                onPlay: {
                                    LibraryStore.shared.startResume(item: item, appState: appState)
                                },
                                onShowDetails: {
                                    windowSession.openLibraryItem(id: item.id, provider: item.providerName,
                                                                  providerID: item.providerID, url: item.providerURL)
                                },
                                onMarkWatched: {
                                    LibraryStore.shared.perform { try LibraryStore.shared.markWatched(itemID: item.id) }
                                },
                                onRemove: {
                                    LibraryStore.shared.perform { try LibraryStore.shared.removeProgress(id: item.id) }
                                },
                            )
                        }
                    }
                    .padding(.horizontal, HomeHero.margin)
                    .padding(.vertical, 6)
                }
                .scrollIndicators(.hidden)
            }
        }
    }
}

/// Keeps the suggestions up to date while Home is open. A view of its own,
/// because it follows the engine and the provider's page: read by Home, each
/// of their changes read the library and laid the page out again.
private struct SuggestionsRefresh: View {
    @Environment(AppState.self) private var appState
    let service: RecommendationService

    var body: some View {
        Color.clear
            .task(id: service.trigger(appState: appState)) {
                await service.refresh(service.trigger(appState: appState))
                LibraryMetadataHydrator.shared.suggested = service.plan.hero.map(\.id)
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
                service.dayChanged()
            }
    }
}

// MARK: - Library Shelf

/// The library row the user picked. A view of its own, because it reads its
/// whole collection: scrolling the hero away or new suggestions re-render
/// Home, and at 10,000 titles each such read held the window up for a moment.
private struct HomeLibraryRow: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var windowSession

    /// What the chosen row holds, read once per render.
    private enum ShelfContent {
        case titles(LibraryCollection, [StoredMediaItem])
        case page(LibraryPageSummary, LibraryPageView.Content)

        var count: Int {
            switch self {
            case .titles(_, let items): items.count
            case .page(let page, _): page.count
            }
        }
    }

    var body: some View {
        // Any change to the library reads the row again.
        let _ = LibraryStore.shared.version
        let preferences = appState.preferences
        let store = LibraryStore.shared
        let pages = store.readForDisplay(or: [], { try store.pages() })
        let shelf: HomeShelf
        let content: ShelfContent
        if case .page(let id) = preferences.homeShelf, let page = pages.first(where: { $0.id == id }) {
            shelf = .page(id: id)
            content = .page(page, LibraryPageView.load(pageID: id, query: "",
                options: preferences.libraryViewOptions["page:\(id)"] ?? LibraryViewOptions(), store: store))
        } else {
            // A deleted page (or one of another profile) shows the default row.
            let collection: LibraryCollection = if case .collection(let chosen) = preferences.homeShelf { chosen } else { HomeShelf.defaultCollection }
            shelf = .collection(collection)
            content = .titles(collection, LibraryView.arranged(LibraryView.titles(in: collection),
                options: preferences.libraryViewOptions[collection.rawValue] ?? LibraryViewOptions(), collection: collection).map(\.item))
        }

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Picker("Library Row", selection: Binding(get: { shelf }, set: { preferences.homeShelf = $0 })) {
                    ForEach(WatchType.allCases) { type in
                        Label(type.label, systemImage: type.symbolName).tag(HomeShelf.collection(LibraryCollection(type)))
                    }
                    Divider()
                    Label(LibraryCollection.favorites.title, systemImage: LibraryCollection.favorites.icon)
                        .tag(HomeShelf.collection(.favorites))
                    if !pages.isEmpty {
                        Divider()
                        ForEach(pages) { page in
                            Label(page.name, systemImage: "rectangle.stack").tag(HomeShelf.page(id: page.id))
                        }
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .font(.title3.weight(.semibold))
                .fixedSize()
                .help("Choose what this row shows")

                Spacer()
            }
            .padding(.horizontal, HomeHero.margin)

            switch content {
            case .titles(let collection, let items) where items.isEmpty:
                emptyShelf("No titles in \(collection.title)", systemImage: collection.icon, message: collection.emptyMessage)
            case .titles(_, let items):
                shelfRow {
                    ForEach(items) { item in
                        Button {
                            windowSession.openLibraryItem(id: item.id, provider: item.providerName,
                                                          providerID: item.providerID, url: item.providerURL)
                        } label: {
                            PosterCard(title: item.title, subtitle: item.cardSubtitle,
                                       posterURL: LibraryStore.shared.displayPosterURL(for: item) ?? item.bannerURL,
                                       layout: .shelf(posterWidth: 168),
                                       onRest: { await appState.prefetchDetails(for: item.detailCoordinate) })
                        }
                        .buttonStyle(.plain)
                        .contextMenu { titleMenu(item) }
                    }
                }
            case .page(let page, let entries) where entries.isEmpty:
                emptyShelf("Nothing on \(page.name) yet", systemImage: "rectangle.stack",
                           message: "Right-click a title or an episode and choose Add to Page.")
            case .page(_, let entries):
                shelfRow {
                    ForEach(entries.titles, id: \.id) { PageEntryCard(entry: $0, progress: nil, layout: .shelf(posterWidth: 168)) }
                    ForEach(entries.episodes, id: \.id) { PageEntryCard(entry: $0, progress: entries.progress[$0.id]).frame(width: 280 * preferences.posterScale) }
                }
            }
        }
    }

    private func emptyShelf(_ title: String, systemImage: String, message: String) -> some View {
        ContentUnavailableView(title, systemImage: systemImage, description: Text(message))
            .frame(height: 180)
            .padding(.horizontal, HomeHero.margin)
    }

    private func shelfRow(@ViewBuilder _ cards: () -> some View) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 16) { cards() }
                .padding(.horizontal, HomeHero.margin)
                .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private func titleMenu(_ item: StoredMediaItem) -> some View {
        WatchStatusMenu(current: item.watchType) { LibraryStore.shared.setWatchType($0, on: item) }
        Button(item.isFavorite ? "Remove from Favorites" : "Add to Favorites") {
            LibraryStore.shared.toggleFavorite(item)
        }
        AddToPageMenu(details: LibraryStore.shared.detailsPreview(for: item))
        SavePosterToGalleryButton(details: LibraryStore.shared.detailsPreview(for: item))
        ChangePosterMenuItems(details: LibraryStore.shared.detailsPreview(for: item))
        Divider()
        Button("Remove from Library", role: .destructive) { LibraryStore.shared.removeFromLibrary(item) }
    }
}

// MARK: - Discover (provider homepage)

/// The selected provider's homepage shelves (Android's Home screen).
struct DiscoverSection: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var windowSession
    @Environment(\.openSettings) private var openSettings
    /// Shows the first shelves and a button for the rest.
    var startsShort = false
    @State private var showsAll = false
    static let shortCount = 2
    private var store: DiscoverStore { DiscoverStore.shared }
    private var provider: String { store.effectiveProvider(appState.preferences) }

    var body: some View {
        let homepages = store.homepageProviders

        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 10) {
                Text("Discover")
                    .font(.title3.weight(.semibold))

                if !homepages.isEmpty {
                    Picker("Provider", selection: Binding(get: { provider }, set: { appState.preferences.discoverProvider = $0 })) {
                        ForEach(homepages) { provider in
                            Text(provider.needsVPN ? "\(provider.name) (VPN)" : provider.name).tag(provider.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .help("Homepage source")
                }

                Spacer()

                if !store.rows.isEmpty {
                    Button {
                        if let item = store.randomItem() { windowSession.openDetails(item) }
                    } label: {
                        Label("Surprise Me", systemImage: "shuffle")
                    }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .help("Open a random title from this homepage (⇧⌘R)")
                }

                Button {
                    reload()
                } label: {
                    Label("Reload", systemImage: "arrow.clockwise")
                }
                .labelStyle(.iconOnly)
                .disabled(store.state == .loading || provider.isEmpty)
                .help("Reload homepage")
            }
            .padding(.horizontal, HomeHero.margin)

            content
        }
        // The saved page shows at once, also while the engine starts.
        .task { await store.showSaved(provider: appState.preferences.discoverProvider) }
        .task(id: appState.isEngineBootstrapped) {
            guard appState.isEngineBootstrapped else { return }
            await store.refreshProviders(preferences: appState.preferences)
            store.load(provider: provider, configuration: appState.providerDataGeneration)
        }
        .onChange(of: appState.preferences.discoverProvider) { _, _ in
            store.load(provider: provider, configuration: appState.providerDataGeneration)
        }
        .onChange(of: appState.providerDataGeneration) { _, _ in
            guard appState.isEngineBootstrapped else { return }
            Task {
                await store.refreshProviders(preferences: appState.preferences)
                store.load(provider: provider, configuration: appState.providerDataGeneration)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if !appState.isEngineBootstrapped || !store.askedForProviders {
            if store.rows.isEmpty { SkeletonShelves() } else { shelves }
        } else if store.homepageProviders.isEmpty {
            ContentUnavailableView {
                Label("No homepages yet", systemImage: "square.grid.2x2")
            } description: {
                Text("Install an extension whose provider has a homepage to browse it here.")
            } actions: {
                Button("Browse Extensions") { windowSession.navigateTo(.extensions) }
            }
            .frame(height: 200)
        } else if store.rows.isEmpty, store.state == .loading || store.state == .idle {
            SkeletonShelves()
        } else if store.rows.isEmpty, case .failed(let message) = store.state {
            ContentUnavailableView {
                Label("Couldn't load \(store.displayName(for: provider))", systemImage: "wifi.exclamationmark")
            } description: {
                Text(message)
            } actions: {
                Button("Retry") { reload() }
                Button("Network Settings…") { openSettings() }
            }
            .frame(height: 220)
        } else {
            shelves
        }
    }

    /// The shown page: its age or why it could not be refreshed, its
    /// sections, and each section that did not load.
    private var shelves: some View {
        LazyVStack(alignment: .leading, spacing: 28) {
            status
            let isShort = startsShort && !showsAll && store.rows.count > Self.shortCount
            ForEach(isShort ? Array(store.rows.prefix(Self.shortCount)) : store.rows) { row in
                shelf(row)
            }
            if isShort {
                HStack {
                    Spacer()
                    Button("Show All \(store.rows.count) Shelves") { showsAll = true }
                    Spacer()
                }
            }
            ForEach(isShort ? [] : store.failedSections, id: \.self) { name in
                VStack(alignment: .leading, spacing: 6) {
                    Text(name)
                        .font(.headline)
                    HStack(spacing: 10) {
                        Text("This section didn't load.")
                            .foregroundStyle(.secondary)
                        Button("Retry") { reload() }
                            .disabled(store.state == .loading)
                    }
                }
                .padding(.horizontal, HomeHero.margin)
            }
            if store.hasNextPage, !isShort {
                HStack {
                    Spacer()
                    Button(store.isLoadingMore ? "Loading…" : "Load More") { store.loadMore() }
                        .disabled(store.isLoadingMore)
                    Spacer()
                }
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        if let status = DiscoverStore.statusText(state: store.state, updatedAt: store.updatedAt, hasRows: !store.rows.isEmpty) {
            HStack(spacing: 10) {
                if status.retry {
                    let reason: String = if case .failed(let message) = store.state { message } else { "" }
                    Label(status.text, systemImage: "exclamationmark.triangle")
                        .help(reason)
                    Button("Retry") { reload() }
                } else {
                    Text(status.text)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, HomeHero.margin)
        }
    }

    private func reload() {
        store.load(provider: provider, force: true, configuration: appState.providerDataGeneration)
    }

    private func shelf(_ row: HomePageListDto) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(row.name)
                    .font(.headline)
                if store.staleSections.contains(row.name) {
                    Text("Not updated")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("This section didn't load. It shows the earlier copy.")
                }
            }
            .padding(.horizontal, HomeHero.margin)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(row.items) { item in
                        Button {
                            windowSession.openDetails(item)
                        } label: {
                            PosterCard(
                                title: item.name,
                                subtitle: [item.year.map(String.init), item.quality, MediaTypeDisplay.name(for: item.type)].compactMap { $0 }.first,
                                posterURL: LibraryStore.shared.displayPosterURL(for: item),
                                posterHeaders: item.posterHeaders,
                                layout: .shelf(posterWidth: 150, landscapeHint: row.isHorizontal),
                                onRest: { await appState.prefetchDetails(for: .result(item)) },
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu { DiscoverItemMenu(item: item) }
                    }
                }
                .padding(.horizontal, HomeHero.margin)
                .padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)
        }
        // The shelf's next cards are loaded while the first ones show.
        .task(id: row.items.map(\.id)) { await ImageCache.shared.prefetch(Self.prefetchRequests(row.items)) }
    }

    /// The same artwork requests the shelf's cards make.
    static func prefetchRequests(_ items: [SearchResultDto]) -> [ArtworkRequest] {
        let rendition = ArtworkRendition.card(scale: UserPreferences.shared.posterScale)
        return items.prefix(ImageCache.shelfPrefetchCount).compactMap {
            ArtworkRequest(url: LibraryStore.shared.displayPosterURL(for: $0), headers: $0.posterHeaders, rendition: rendition)
        }
    }
}

/// Context actions for a browse/search result that isn't in the library yet.
struct DiscoverItemMenu: View {
    @Environment(WindowSession.self) private var windowSession
    let item: SearchResultDto

    var body: some View {
        Button("Open") { windowSession.openDetails(item) }
        Menu("Add to Library") {
            ForEach(WatchType.allCases) { type in
                Button(type.label) {
                    LibraryStore.shared.perform { try LibraryStore.shared.upsertLibraryEntry(details: LibraryStore.shared.detailsPreview(for: item), watchType: type) }
                }
            }
        }
        AddToPageMenu(details: LibraryStore.shared.detailsPreview(for: item))
        SavePosterToGalleryButton(details: LibraryStore.shared.detailsPreview(for: item))
        ChangePosterMenuItems(details: LibraryStore.shared.detailsPreview(for: item))
        Button("Search All Providers") {
            windowSession.searchQuery = item.name
            windowSession.navigateTo(.search)
            windowSession.commitSearch()
        }
    }
}

/// Placeholder shelves while the homepage loads (no spinners on Home). The pulse is driven by a
/// task that exists only while this view is on screen in an active window,
/// and it settles after `maximumPulses`: a load that never
/// finishes, or a window in the background, no longer repaints forever.
struct SkeletonShelves: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive
    @State private var pulse = false
    static let pulseInterval: Duration = .milliseconds(900)
    static let maximumPulses = 40

    var body: some View {
        let scale = UserPreferences.shared.posterScale
        VStack(alignment: .leading, spacing: 28) {
            ForEach(0..<2, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 10) {
                    RoundedRectangle(cornerRadius: 4).fill(Color.cardSurface).frame(width: 160, height: 16)
                    HStack(spacing: 16) {
                        ForEach(0..<6, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.cardSurface)
                                .frame(width: 150 * scale, height: 225 * scale)
                        }
                    }
                    // Placeholders past the window's edge are cut off, not
                    // allowed to widen the page.
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .clipped()
                }
            }
        }
        .padding(.horizontal, HomeHero.margin)
        .opacity(pulse ? 0.55 : 1)
        // Restarted when the window becomes active; cancelled when it is not or the view goes away.
        .task(id: appearsActive && !reduceMotion) {
            guard appearsActive, !reduceMotion else {
                pulse = false
                return
            }
            for _ in 0..<Self.maximumPulses {
                withAnimation(.easeInOut(duration: 0.9)) { pulse.toggle() }
                do { try await Task.sleep(for: Self.pulseInterval) } catch { break }
            }
            withAnimation(.easeOut(duration: 0.3)) { pulse = false }
        }
        .accessibilityLabel("Loading")
    }
}

