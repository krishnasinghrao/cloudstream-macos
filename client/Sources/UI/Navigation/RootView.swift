import AppKit
import CoreSpotlight
import SwiftUI

/// RootView: the main window shell — sidebar + detail stack. Playback lives
/// in its own window (PlayerWindowController), not an overlay here.
///
/// Its body reads only what the shell itself depends on: each pass lays the
/// split view out again, so what changes by itself (the engine, messages, the
/// network) is read by the views that show it (`ProblemBanners`).
struct RootView: View, Equatable {
    /// The app makes this view anew whenever a menu command changes. It takes
    /// nothing, so that is no reason to lay the window out again; without
    /// this the unused session each new copy brings would be one.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { true }

    @Environment(AppState.self) private var appState
    @State private var windowSession = WindowSession(waitForEngine: { try await AppState.shared.waitForUsableEngine() })
    @State private var showOnboarding = !UserPreferences.shared.onboardingComplete && !AppLock.shared.isLocked

    /// A still open over this window; not while it fills the screen in
    /// its own window.
    private var windowShowsStill: Bool {
        windowSession.openStill != nil && !windowSession.stillPresented
    }

    /// Overlays end at the title bar, so what must cover the whole window
    /// takes the toolbar away: its page names, search words and buttons
    /// would stay readable and usable above the lock screen.
    static func hidesToolbar(showsStill: Bool, isLocked: Bool) -> Bool {
        showsStill || isLocked
    }

    var body: some View {
        @Bindable var windowSession = windowSession
        let isLocked = AppLock.shared.isLocked

        // Sidebar is fixed (Apple TV–style): pinned visible, no toggle button,
        // resizable only within a narrow range.
        NavigationSplitView(columnVisibility: .constant(.all)) {
            SidebarView().sidebarColumn()
        } detail: {
            NavigationStack(path: $windowSession.detailPath) {
                detailContent
                    // No screen may raise the window's minimum size: with
                    // .contentMinSize that grows the window past the display and
                    // shifts the whole UI off-screen (seen with safe mode).
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    // Root screens only: pushed title pages have no search
                    // field (their own toolbar actions keep the header height).
                    .globalSearch()
                    .navigationDestination(for: DetailCoordinate.self) { coordinate in
                        DetailsDestinationView(coordinate: coordinate)
                    }
            }
        }
        .navigationSplitViewStyle(.balanced)
        // Keyboard shortcuts and VoiceOver don't reach behind the lock screen.
        .disabled(isLocked)
        .accessibilityHidden(isLocked)
        .environment(windowSession)
        .focusedSceneValue(\.windowSession, windowSession)
        .background(WindowSessionAnchor(session: windowSession).frame(width: 0, height: 0))
        .sheet(isPresented: $windowSession.showShortcuts) { KeyboardShortcutsView() }
        .pageEditing(windowSession)
        .boardEditing(windowSession)
        .posterEditing(windowSession)
        // A still opened from the gallery fills the window, sidebar too.
        .overlay {
            if windowShowsStill {
                StillViewer()
                    .environment(windowSession)
                    .transition(.opacity)
            }
        }
        .toolbar(Self.hidesToolbar(showsStill: windowShowsStill, isLocked: isLocked) ? .hidden : .automatic, for: .windowToolbar)
        .animation(.easeInOut(duration: 0.18), value: windowShowsStill)
        .overlay {
            if isLocked {
                LockView()
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .topTrailing) { ProblemBanners() }
        .overlay(alignment: .top) { NoticeBanners() }
        .onOpenURL(perform: handleOpenURL)
        // An open window takes the app's links instead of SwiftUI opening a
        // new one for each (APP-03). Only link schemes: "*" also matches the
        // launch, which then opens a second window.
        .handlesExternalEvents(preferring: Self.linkSchemes, allowing: Self.linkSchemes)
        // Spotlight result → its title page.
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard !AppLock.shared.isLocked else { return }
            guard let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                  let item = LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.item(id: id) }) else { return }
            windowSession.perform(.openTitle(provider: item.providerName, providerID: item.providerID, url: item.providerURL))
        }
        // Handoff from another Mac.
        .onContinueUserActivity(UserActivityType.viewTitle) { activity in
            guard !AppLock.shared.isLocked else { return }
            guard let provider = activity.userInfo?["provider"] as? String,
                  let url = activity.userInfo?["url"] as? String else { return }
            windowSession.perform(.openTitle(provider: provider, providerID: activity.userInfo?["providerId"] as? String, url: url))
        }
        .sheet(isPresented: $showOnboarding) {
            // Both Choose Extensions and Set Up Later explicitly complete
            // onboarding; neither depends on network or installed providers.
            OnboardingView()
                .environment(windowSession)
                .interactiveDismissDisabled()
        }
        .onChange(of: appState.preferences.onboardingComplete) { _, complete in
            showOnboarding = !complete
        }
        // Closed like every sheet, and back after unlocking.
        .onChange(of: isLocked) { _, locked in
            showOnboarding = !locked && !appState.preferences.onboardingComplete
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch windowSession.selection {
        case .home:
            HomeView().equatable()
        case .search:
            SearchView()
                .navigationTitle("Search")
        case .watching:
            LibraryView(collection: .watching)
                .navigationTitle("Watching")
        case .planToWatch:
            LibraryView(collection: .planToWatch)
                .navigationTitle("Plan to Watch")
        case .favorites:
            LibraryView(collection: .favorites)
                .navigationTitle("Favorites")
        case .completed:
            LibraryView(collection: .completed)
                .navigationTitle("Completed")
        case .onHold:
            LibraryView(collection: .onHold)
                .navigationTitle("On Hold")
        case .dropped:
            LibraryView(collection: .dropped)
                .navigationTitle("Dropped")
        case .downloaded:
            DownloadsView()
                .navigationTitle("Downloads")
        case .history:
            HistoryView()
                .navigationTitle("History")
        case .extensions:
            ExtensionsView()
                .navigationTitle("Extensions")
        case .page(let id):
            LibraryPageView(pageID: id)
        case .gallery:
            GalleryView(scope: .all)
        case .board(let id):
            GalleryView(scope: .board(id))
        }
    }

    static let linkSchemes: Set<String> = ["cloudstreamapp", "cloudstreamplayer", "cloudstream", "cloudstreamrepo"]

    /// SwiftUI hands a link to one window; it runs in the window the user
    /// last used, whichever window received it (APP-03).
    private func handleOpenURL(_ url: URL) {
        guard !AppLock.shared.isLocked else { return }
        WindowSessionRegistry.shared.routedSession.handleDeepLink(url)
    }
}

/// Banners slide in from the top; under Reduce Motion they only fade.
private func bannerTransition(reduceMotion: Bool) -> AnyTransition {
    reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
}

/// The window's one banner channel for problems, top trailing below the
/// toolbar: engine failures, one-off action errors and library store
/// failures. (The library banner used to sit top leading, over the sidebar.)
/// Empty over the lock screen: the messages name titles.
private struct ProblemBanners: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Height of the title bar + toolbar, so banners sit below the toolbar's
    /// search field instead of covering it.
    @State private var toolbarInset: CGFloat = 52
    @State private var asksAboutExtensions = false
    @State private var asksAboutLibrary = false

    private var libraryFailure: String? {
        LibraryStore.shared.readFailure ?? LibraryStore.shared.pendingProgressFailure ?? LibraryStore.shared.identityMigrationFailure
    }

    var body: some View {
        let isLocked = AppLock.shared.isLocked
        VStack(alignment: .trailing, spacing: 8) {
            // Also while a video plays: it has a window of its own.
            if !isLocked {
                if let transient = appState.transientError {
                    ErrorBanner(message: transient, isTransient: true) {
                        appState.dismissTransientError()
                    }
                    .transition(bannerTransition(reduceMotion: reduceMotion))
                } else if appState.isExtensionListDamaged {
                    ErrorBanner(message: "CloudStream's list of extensions is damaged, so none of them runs.", isTransient: false,
                                actionTitle: "Repair…") { asksAboutExtensions = true }
                        .transition(bannerTransition(reduceMotion: reduceMotion))
                } else if case .error(let message) = appState.daemonState {
                    ErrorBanner(message: message, isTransient: false,
                                actionTitle: "Retry") { DaemonSupervisor.shared.restart() }
                        .transition(bannerTransition(reduceMotion: reduceMotion))
                }
            }
            if !isLocked, let libraryFailure { libraryBanner(libraryFailure) }
        }
        .animation(.easeInOut(duration: 0.22), value: appState.transientError)
        .animation(.easeInOut(duration: 0.22), value: libraryFailure)
        .padding(.trailing, 16)
        .padding(.top, toolbarInset + 8)
        .ignoresSafeArea()
        .background(ToolbarInsetReader(inset: $toolbarInset).frame(width: 0, height: 0))
        .confirmationDialog("Start again without extensions?", isPresented: $asksAboutExtensions) {
            Button("Start Without Extensions", role: .destructive) { appState.startWithoutExtensions() }
            Button("Try Again") { DaemonSupervisor.shared.restart() }
        } message: {
            Text("The damaged list is kept under another name. Your library stays. To get the repositories back, choose Settings ▸ General ▸ Import Backup, then install the extensions again.")
        }
        .confirmationDialog("Set the damaged library aside?", isPresented: $asksAboutLibrary) {
            Button("Set Aside and Import a Backup…", role: .destructive) {
                let isOpen = LibraryStore.shared.perform {
                    _ = try LibraryStore.shared.setDamagedLibraryAside(profileStoreName: activeStoreName)
                    try DownloadService.shared.retryRestoringQueue()
                }
                if isOpen { BackupService.shared.importInteractively(appState: appState) }
            }
            Button("Try Again", action: retryLibrary)
        } message: {
            Text("macOS can't open the file that holds this profile's library. It is kept under another name, and CloudStream starts with an empty one that you can fill from a daily backup. The main profile's file holds the list of downloads too: the videos stay on the disk, but the list starts empty.")
        }
        .onLock {
            asksAboutExtensions = false
            asksAboutLibrary = false
        }
    }

    private var activeStoreName: String? {
        let profile = ProfileStore.shared.active
        return profile.isDefault ? nil : profile.storeName
    }

    private func retryLibrary() {
        LibraryStore.shared.perform {
            try LibraryStore.shared.retryLibrary(profileStoreName: activeStoreName)
            try DownloadService.shared.retryRestoringQueue()
        }
    }

    private func libraryBanner(_ failure: String) -> some View {
        let store = LibraryStore.shared
        return Group {
            if store.readFailure != nil {
                ErrorBanner(message: "Couldn't load the library: \(failure)", isTransient: false,
                            actionTitle: store.canSetLibraryAside ? "Repair Library…" : "Retry Library") {
                    if store.canSetLibraryAside { asksAboutLibrary = true } else { retryLibrary() }
                }
            } else if store.pendingProgressFailure != nil {
                ErrorBanner(message: "Couldn't save playback progress: \(failure)", isTransient: false, actionTitle: "Retry Saving") {
                    store.perform { try store.flushPendingProgress() }
                }
            } else {
                ErrorBanner(message: "Couldn't update the library: \(failure)", isTransient: false, actionTitle: "Retry Library Update") {
                    store.perform { try store.migrateProviderIdentities(providers: LibraryIdentityMigration.catalog(plugins: appState.providers)) }
                }
            }
        }
        .transition(bannerTransition(reduceMotion: reduceMotion))
    }
}

/// Top centre: no connection, short confirmations with their Undo, and a
/// site's check that needs a person.
private struct NoticeBanners: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            if !ConnectivityMonitor.shared.isOnline {
                OfflineBanner()
                    .transition(bannerTransition(reduceMotion: reduceMotion))
            }
            if !AppLock.shared.isLocked, let notice = appState.transientNotice {
                HStack(spacing: 12) {
                    Label(notice, systemImage: "checkmark.circle.fill")
                        .accessibilityAddTraits(.isStaticText)
                    if let undo = appState.noticeUndo {
                        Button("Undo") {
                            undo()
                            appState.dismissNotice()
                        }
                        .buttonStyle(.link)
                    }
                }
                .font(.callout)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                .transition(bannerTransition(reduceMotion: reduceMotion))
            }
            SiteCheckBanner()
        }
        .animation(.easeInOut(duration: 0.22), value: appState.transientNotice)
        .animation(.easeInOut(duration: 0.22), value: ConnectivityMonitor.shared.isOnline)
        .padding(.top, 10)
    }
}

/// Destination view for pushed media coordinates on the navigation stack.
struct DetailsDestinationView: View {
    let coordinate: DetailCoordinate
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var windowSession
    @Environment(\.colorScheme) private var colorScheme
    @State private var details: DetailsDto?
    @State private var loadError: String?
    @State private var reloadToken = 0
    /// The reload that was answered last, so coming back to the page doesn't
    /// ask the provider again.
    @State private var servedToken = 0
    /// When the shown page was loaded, while it is a saved copy.
    @State private var savedAt: Date?
    /// The saved copy shown could not be updated.
    @State private var updateFailed = false
    @State private var isUpdating = false

    private func refresh() {
        reloadToken += 1
    }

    private var runsUnderToolbar: Bool {
        ArtworkHero.runsUnderToolbar(in: windowSession, colorScheme: colorScheme)
    }

    /// The page's hero names the title, so the toolbar doesn't repeat it,
    /// except where the window's tab needs a name.
    private var tabTitle: String {
        AppLock.shared.isLocked ? "CloudStream" : details?.name ?? searchableTitle ?? "Title"
    }

    /// The title to look for elsewhere: the search result's name, or the
    /// saved library entry's.
    private var searchableTitle: String? {
        let title: String? = switch coordinate {
        case .result(let result): result.name
        case .libraryItem(let id, _, _, _): LibraryStore.shared.readForDisplay(or: nil) { try LibraryStore.shared.item(id: id)?.title }
        }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func searchOtherProviders(for title: String) {
        // Search unwinds this section's pages, so the dead end is left behind.
        windowSession.search(for: title)
    }

    var body: some View {
        Group {
            if let details {
                MediaDetailView(details: details, onRefresh: refresh, artworkReloadToken: reloadToken)
                    .overlay(alignment: .bottomTrailing) { savedNotice }
            } else if let loadError {
                ContentUnavailableView {
                    Label("Couldn't Load Details", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                } actions: {
                    // The title is known even when its provider is gone
                    // (uninstalled extension, renamed source): offer the
                    // way forward instead of a dead end.
                    if let title = searchableTitle {
                        Button("Search Other Providers") { searchOtherProviders(for: title) }
                            .buttonStyle(.borderedProminent)
                            .help("Search every installed provider for “\(title)”")
                    }
                }
                .toolbar {
                    Button("Retry") { reloadToken += 1 }
                }
            } else {
                ProgressView { if !appState.isEngineBootstrapped { Text("Starting…") } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // The artwork runs under a transparent toolbar, or starts below a
        // solid one (`ArtworkHero`).
        .ignoresSafeArea(edges: runsUnderToolbar ? .top : [])
        .navigationTitle(windowSession.showsTabBar ? tabTitle : "")
        .toolbarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(runsUnderToolbar ? .hidden : .visible, for: .windowToolbar)
        // Details shown from an earlier engine or provider configuration are
        // revalidated as soon as a usable engine can answer, and a page that
        // failed for want of one is loaded.
        .onChange(of: appState.isEngineBootstrapped) { _, usable in
            if usable, (details == nil && loadError != nil) || appState.detailsAreStale(for: coordinate) { reloadToken += 1 }
        }
        .onChange(of: appState.extensions.providerGeneration) { _, _ in
            if appState.isEngineBootstrapped, appState.detailsAreStale(for: coordinate) { reloadToken += 1 }
        }
        .task(id: reloadToken) {
            loadError = nil
            updateFailed = false
            if details == nil {
                // A saved copy shows at once and is replaced below.
                if let saved = await appState.savedDetails(for: coordinate) {
                    details = saved
                    savedAt = appState.detailsSavedAt(for: coordinate)
                }
            }
            isUpdating = true
            let token = reloadToken
            let result = await appState.loadDetails(for: coordinate, refresh: token != servedToken && details != nil)
            if !Task.isCancelled { isUpdating = false }
            switch Self.outcome(of: result, isCancelled: Task.isCancelled, hasDetails: details != nil, isSaved: savedAt != nil) {
            case .loaded(let loaded):
                servedToken = token
                details = loaded
                savedAt = appState.detailsSavedAt(for: coordinate)
                // Only a current page counts as having seen its episodes.
                if savedAt == nil {
                    LibraryStore.shared.perform { try LibraryStore.shared.acknowledgeEpisodes(details: loaded) }
                    // For suggestions only: a failure is no reason to interrupt.
                    if appState.preferences.showSuggestions { try? LibraryStore.shared.recordOpen(details: loaded) }
                }
            case .savedCopyStays:
                updateFailed = true
            case .pageStays(let message):
                appState.presentError("Couldn't reload: \(message)")
            case .nothingToShow(let message):
                loadError = message
            case .ignored:
                break
            }
        }
    }
}

extension DetailsDestinationView {
    /// What a finished load means for the page.
    enum LoadOutcome {
        case loaded(DetailsDto)
        /// The saved copy stays, marked as not updated.
        case savedCopyStays
        /// A failed reload keeps the page and says why, instead of swapping
        /// it for an error screen.
        case pageStays(String)
        case nothingToShow(String)
        /// The page was left, or a newer load took over.
        case ignored
    }

    nonisolated static func outcome(of result: Result<DetailsDto, Error>, isCancelled: Bool, hasDetails: Bool, isSaved: Bool) -> LoadOutcome {
        if isCancelled { return .ignored }
        switch result {
        case .success(let details): return .loaded(details)
        case .failure where hasDetails && isSaved: return .savedCopyStays
        case .failure(let error) where hasDetails: return .pageStays(error.localizedDescription)
        case .failure(let error): return .nothingToShow(error.localizedDescription)
        }
    }

    /// Marks a saved copy: its age, and whether it is being updated.
    @ViewBuilder
    private var savedNotice: some View {
        if let savedAt {
            let age = savedAt.formatted(.relative(presentation: .named))
            HStack(spacing: 8) {
                if updateFailed {
                    Text("Saved \(age). Couldn't update.")
                    Button("Retry") { reloadToken += 1 }
                } else if isUpdating {
                    Text("Saved \(age). Updating…")
                } else {
                    Text("Saved \(age).")
                    Button("Update") { reloadToken += 1 }
                }
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .padding(20)
        }
    }
}

/// The main window's sidebar: a native sidebar `List`. The system draws the
/// selection, the badges, keyboard movement and type-select, and sizes rows
/// for the user's sidebar icon size setting; nothing here repaints those. Only
/// the icons get their colour here (`SidebarLabelStyle`).
struct SidebarView: View {
    @Environment(WindowSession.self) private var windowSession

    var body: some View {
        // The footer sits below the list, not over it. As a bottom safe-area
        // inset it had no background of its own, so in a short window the
        // last rows (Gallery, Extensions) were drawn straight through the
        // account row. Below the list, the list ends above the footer and
        // scrolls whatever no longer fits.
        VStack(spacing: 0) {
            sidebarList
                .frame(maxHeight: .infinity)
                .layoutPriority(1)
            VStack(spacing: 0) {
                Divider()
                // Only takes space while an update needs attention.
                SidebarUpdateRow()
                ProfileSwitcher()
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var sidebarList: some View {
        List(selection: selection) {
            Section {
                Label("Home", systemImage: "house").tag(AppDestination.home)
                Label("Search", systemImage: "magnifyingglass").tag(AppDestination.search)
            }

            Section("Library") {
                LibrarySidebarRows()
            }

            Section {
                PageSidebarRows()
            } header: {
                PagesSectionHeader()
            }

            Section {
                GallerySidebarRow()
            }

            Section {
                Label("Extensions", systemImage: "puzzlepiece.extension").tag(AppDestination.extensions)
            }
        }
        .listStyle(.sidebar)
        .labelStyle(SidebarLabelStyle())
        .accessibilityIdentifier("Main Sidebar")
    }

    /// Clicks, arrow keys and type-select go through the same navigateTo as
    /// the Go menu and deep links: pushed details unwind and the library
    /// filter clears. The list never empties the selection.
    private var selection: Binding<AppDestination?> {
        Binding {
            // A board's page sits inside the Gallery tab.
            if case .board = windowSession.selection { return .gallery }
            return windowSession.selection
        } set: { destination in
            if let destination { windowSession.navigateTo(destination) }
        }
    }
}

/// The system's sidebar label with an icon in a colour of its own.
///
/// A plain icon has none: macOS (seen on 15 and 27) mixes it with the
/// sidebar's glass behind it. Whenever the system draws the list as one picture
/// before putting it on that glass, there is nothing behind the icons to mix
/// with, and they are gone (a trace is left on the selected row) while the text
/// stays. A colour that is given is drawn as it is.
struct SidebarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        Label { configuration.title } icon: { Icon(icon: configuration.icon) }
    }

    private struct Icon: View {
        let icon: Configuration.Icon
        @Environment(\.appearsActive) private var appearsActive
        @Environment(\.backgroundProminence) private var backgroundProminence
        @Environment(\.colorScheme) private var colorScheme

        var body: some View {
            icon.foregroundStyle(SidebarLabelStyle.iconColor(
                appearsActive: appearsActive, onSelectionColor: backgroundProminence == .increased, isDark: colorScheme == .dark))
        }
    }

    /// As the system colours them: the accent, white on a selection in the
    /// accent, and grey while the window is inactive. The grey is a fixed one,
    /// because the label colours are mixed with the background too.
    static func iconColor(appearsActive: Bool, onSelectionColor: Bool, isDark: Bool) -> Color {
        guard appearsActive else { return Color(white: isDark ? 0.26 : 0.81) }
        return onSelectionColor ? .white : .accentColor
    }
}

/// The Library collections with their counts. Its own view, so the store
/// read happens when the library changes, not on every selection change.
private struct LibrarySidebarRows: View {
    var body: some View {
        let _ = LibraryStore.shared.version
        let counts = LibraryStore.shared.readForDisplay(or: LibraryStore.LibraryCounts(), { try LibraryStore.shared.counts() })
        Label("Watching", systemImage: "play.circle").badge(counts.watching).tag(AppDestination.watching)
        Label("Plan to Watch", systemImage: "bookmark").badge(counts.planToWatch).tag(AppDestination.planToWatch)
        Label("Favorites", systemImage: "heart").badge(counts.favorites).tag(AppDestination.favorites)
        Label("Completed", systemImage: "checkmark.circle").badge(counts.completed).tag(AppDestination.completed)
        Label("On Hold", systemImage: "pause.circle").badge(counts.onHold).tag(AppDestination.onHold)
        Label("Dropped", systemImage: "xmark.circle").badge(counts.dropped).tag(AppDestination.dropped)
        DownloadsSidebarRow()
        Label("History", systemImage: "clock.arrow.circlepath").tag(AppDestination.history)
    }
}

/// Downloads in progress or queued. Its own view: download progress ticks
/// often and must not re-read the library counts.
private struct DownloadsSidebarRow: View {
    var body: some View {
        Label("Downloads", systemImage: "arrow.down.circle")
            .badge(DownloadService.shared.totalActiveOrQueuedCount)
            .tag(AppDestination.downloaded)
    }
}

/// The user's pages (ADR-0021): reorderable by drag, with a context menu.
private struct PageSidebarRows: View {
    @Environment(WindowSession.self) private var windowSession

    var body: some View {
        let _ = LibraryStore.shared.version
        let pages = LibraryStore.shared.readForDisplay(or: [], { try LibraryStore.shared.pages() })
        ForEach(pages) { page in
            Label(page.name, systemImage: "rectangle.stack")
                .badge(page.count)
                .tag(AppDestination.page(page.id))
                .contextMenu { menu(for: page) }
        }
        .onMove { source, destination in
            LibraryStore.shared.perform { try LibraryStore.shared.movePages(fromOffsets: source, toOffset: destination) }
        }
    }

    @ViewBuilder
    private func menu(for page: LibraryPageSummary) -> some View {
        Button("Rename…") {
            windowSession.pageEditor = PageEditorRequest(mode: .rename(pageID: page.id, currentName: page.name))
        }
        Button("Delete Page…", role: .destructive) { windowSession.pageToDelete = page }
        Divider()
        Button("New Page…") { windowSession.pageEditor = PageEditorRequest(mode: .create(adding: nil)) }
    }
}

/// "Pages" with its New Page button, which also lives in File ▸ New Page (⌥⌘N).
private struct PagesSectionHeader: View {
    @Environment(WindowSession.self) private var windowSession

    var body: some View {
        HStack {
            Text("Pages")
            Spacer(minLength: 0)
            Button("New Page", systemImage: "plus") {
                windowSession.pageEditor = PageEditorRequest(mode: .create(adding: nil))
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .disabled(AppLock.shared.isLocked)
            .help("Create a new page (⌥⌘N)")
        }
        // Keeps the button off the sidebar's edge, over the rows' badges.
        .padding(.trailing, 8)
    }
}

enum SidebarLayout {
    static let minWidth: CGFloat = 230
    static let idealWidth: CGFloat = 240
    static let maxWidth: CGFloat = 300
    /// Shared by the sidebar's footer controls (update row, profile button),
    /// which sit outside the list's cells.
    static let edgeInset: CGFloat = 10
}

extension View {
    /// Makes this the main window's fixed sidebar column.
    ///
    /// The width comes last. `toolbar(removing:)` around it hides it from the
    /// split view, which then falls back to its own 140 pt minimum every time
    /// it is laid out: the sidebar jumped between two widths while the app
    /// started.
    func sidebarColumn() -> some View {
        toolbar(removing: .sidebarToggle)
            .background(SidebarPin().frame(width: 0, height: 0))
            .navigationSplitViewColumnWidth(min: SidebarLayout.minWidth, ideal: SidebarLayout.idealWidth, max: SidebarLayout.maxWidth)
    }
}

/// Keeps the sidebar open: SwiftUI alone still lets it be collapsed (by
/// dragging or double-clicking the divider, or making the window small), with
/// no way back. Its width is SwiftUI's alone (`sidebarColumn`): two owners
/// would undo each other's on every layout.
struct SidebarPin: NSViewRepresentable {
    func makeNSView(context: Context) -> PinView { PinView() }

    func updateNSView(_ view: PinView, context: Context) {
        view.pin()
    }

    final class PinView: NSView {
        private weak var pinned: NSSplitViewItem?
        private var observations: [NSKeyValueObservation] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            pin()
            // The split item may not be attached yet on first layout.
            DispatchQueue.main.async { [weak self] in self?.pin() }
        }

        func pin() {
            var ancestor = superview
            while let view = ancestor, !(view is NSSplitView) { ancestor = view.superview }
            guard let splitView = ancestor as? NSSplitView,
                  let controller = splitView.delegate as? NSSplitViewController,
                  let item = controller.splitViewItems.first(where: { isDescendant(of: $0.viewController.view) })
            else { return }
            enforce(on: item)
            guard pinned !== item else { return }
            pinned = item
            // SwiftUI rewrites these on its own updates, so re-assert each time.
            let reassert: @Sendable () -> Void = { [weak self] in
                DispatchQueue.main.async {
                    guard let self, let item = self.pinned else { return }
                    self.enforce(on: item)
                }
            }
            observations = [
                item.observe(\.canCollapse) { _, _ in reassert() },
                item.observe(\.isCollapsed) { _, _ in reassert() },
            ]
        }

        private func enforce(on item: NSSplitViewItem) {
            if item.canCollapse { item.canCollapse = false }
            if item.canCollapseFromWindowResize { item.canCollapseFromWindowResize = false }
            if item.isCollapsed { item.isCollapsed = false }
        }
    }
}

/// Reports the height of the window's title bar + toolbar (the part of the
/// content view that `contentLayoutRect` excludes), including across resize and
/// full-screen transitions.
struct ToolbarInsetReader: NSViewRepresentable {
    @Binding var inset: CGFloat

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = { inset = $0 }
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.onChange = { inset = $0 }
    }

    final class ReaderView: NSView {
        var onChange: ((CGFloat) -> Void)?
        private var last: CGFloat = -1
        private var tokens: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            guard let window else { return }
            for name in [NSWindow.didResizeNotification,
                         NSWindow.didEnterFullScreenNotification,
                         NSWindow.didExitFullScreenNotification] {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                })
            }
            // The toolbar is laid out after the view joins the window.
            DispatchQueue.main.async { [weak self] in self?.report() }
        }

        override func layout() {
            super.layout()
            DispatchQueue.main.async { [weak self] in self?.report() }
        }

        private func report() {
            guard let window, let contentView = window.contentView else { return }
            let inset = max(0, contentView.frame.height - window.contentLayoutRect.maxY)
            guard abs(inset - last) > 0.5 else { return }
            last = inset
            onChange?(inset)
        }
    }
}

/// Shown while the Mac has no network path. Library, history and downloaded
/// titles keep working, so this informs rather than blocks.
struct OfflineBanner: View {
    var body: some View {
        Label {
            Text("You're offline. Downloads are paused; your library and downloaded titles still work.")
                .font(.callout)
        } icon: {
            Image(systemName: "wifi.slash")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.6), lineWidth: 1))
        .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isStaticText)
    }
}

/// Banner used for engine and transient action errors. Not styled as glass —
/// it is content-layer feedback, and red+icon+text carries the signal.
struct ErrorBanner: View {
    let message: String
    var isTransient: Bool
    var onDismiss: (() -> Void)?
    /// A recovery action shown beside the message (for example Retry).
    var actionTitle: String?
    var onAction: (() -> Void)?

    init(message: String, isTransient: Bool, onDismiss: (() -> Void)? = nil) {
        self.message = message
        self.isTransient = isTransient
        self.onDismiss = onDismiss
    }

    init(message: String, isTransient: Bool, actionTitle: String, onAction: @escaping () -> Void) {
        self.message = message
        self.isTransient = isTransient
        self.actionTitle = actionTitle
        self.onAction = onAction
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(message)
                .font(.callout)
                .lineLimit(3)
                .textSelection(.enabled)
            if let actionTitle, let onAction {
                Button(actionTitle, action: onAction)
                    .buttonStyle(.bordered)
                    .tint(.white)
            }
            if isTransient {
                Button("Dismiss") { onDismiss?() }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.red.opacity(0.92), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .foregroundStyle(.white)
        .frame(maxWidth: 420)
        .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
    }
}
