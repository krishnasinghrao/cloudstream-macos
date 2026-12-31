import AppKit
import SwiftUI

/// Settings pane for the standard `Settings` scene (⌘,) — System
/// Settings-style grouped forms with toolbar tabs.
struct SettingsView: View {
    @Environment(AppState.self) private var appState

    enum SettingsTab: String, CaseIterable, Identifiable {
        case general
        case library
        case playback
        case subtitles
        case downloads
        case network
        case storage
        case diagnostics
        case advanced

        var id: RawValue { rawValue }

        var title: String {
            switch self {
            case .general: return "General"
            case .library: return "Library"
            case .playback: return "Playback"
            case .subtitles: return "Subtitles"
            case .downloads: return "Downloads"
            case .network: return "Network"
            case .storage: return "Storage"
            case .diagnostics: return "Diagnostics"
            case .advanced: return "Advanced"
            }
        }

        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .library: return "books.vertical"
            case .playback: return "play.tv"
            case .subtitles: return "captions.bubble"
            case .downloads: return "arrow.down.circle"
            case .network: return "network"
            case .storage: return "internaldrive"
            case .diagnostics: return "stethoscope"
            case .advanced: return "slider.horizontal.3"
            }
        }
    }

    @State private var selectedTab: SettingsTab = .general
    @State private var showFolderPicker = false
    @State private var showProfileManager = false
    @State private var showDeleteCloudStream = false

    var body: some View {
        TabView(selection: $selectedTab) {
            generalTab
                .tabItem { Label(SettingsTab.general.title, systemImage: SettingsTab.general.icon) }
                .tag(SettingsTab.general)

            libraryTab
                .tabItem { Label(SettingsTab.library.title, systemImage: SettingsTab.library.icon) }
                .tag(SettingsTab.library)

            PlaybackSettingsView()
                .tabItem { Label(SettingsTab.playback.title, systemImage: SettingsTab.playback.icon) }
                .tag(SettingsTab.playback)

            SubtitleSettingsView()
                .tabItem { Label(SettingsTab.subtitles.title, systemImage: SettingsTab.subtitles.icon) }
                .tag(SettingsTab.subtitles)

            downloadsTab
                .tabItem { Label(SettingsTab.downloads.title, systemImage: SettingsTab.downloads.icon) }
                .tag(SettingsTab.downloads)

            NetworkSettingsView()
                .tabItem { Label(SettingsTab.network.title, systemImage: SettingsTab.network.icon) }
                .tag(SettingsTab.network)

            StorageSettingsView()
                .tabItem { Label(SettingsTab.storage.title, systemImage: SettingsTab.storage.icon) }
                .tag(SettingsTab.storage)

            DiagnosticsView()
                .tabItem { Label(SettingsTab.diagnostics.title, systemImage: SettingsTab.diagnostics.icon) }
                .tag(SettingsTab.diagnostics)

            advancedTab
                .tabItem { Label(SettingsTab.advanced.title, systemImage: SettingsTab.advanced.icon) }
                .tag(SettingsTab.advanced)
        }
        .frame(width: 640, height: 560)
        // CloudStream ▸ Check for Updates… shows its result here.
        .onChange(of: SoftwareUpdater.shared.settingsFocusRequest) { selectedTab = .general }
        // Settings can export the library and manage profiles, so it sits
        // behind the same lock as the main window (ADR-0014). The overlay
        // alone would leave its controls to the keyboard and VoiceOver.
        .disabled(AppLock.shared.isLocked)
        .accessibilityHidden(AppLock.shared.isLocked)
        .overlay {
            if AppLock.shared.isLocked { LockView() }
        }
        .sheet(isPresented: $showDeleteCloudStream) {
            DeleteCloudStreamView()
        }
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false,
        ) { result in
            if case .success(let urls) = result, let folder = urls.first {
                appState.preferences.downloadDirectory = folder
            }
        }
        .onLock { showFolderPicker = false }
    }

    // MARK: - General

    private var generalTab: some View {
        Form {
            SoftwareUpdateSettingsSection()

            Section("Onboarding") {
                LabeledContent("Welcome Tour") {
                    Button("Show Onboarding") {
                        appState.preferences.onboardingComplete = false
                    }
                }
                .help("Review the introduction and initial setup again")
            }

            Section {
                LabeledContent("Profiles") {
                    HStack(spacing: 8) {
                        Text(ProfileStore.shared.profiles.map(\.name).joined(separator: ", "))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Button("Manage…") { showProfileManager = true }
                    }
                }
                Toggle("Require \(AppLock.biometryName) to open CloudStream", isOn: Binding(
                    get: { appState.preferences.requireUnlock },
                    set: { newValue in
                        Task {
                            guard await AppLock.shared.verifyCanEnable() else { return }
                            appState.preferences.requireUnlock = newValue
                        }
                    },
                ))
                Picker("Lock again after", selection: Binding(
                    get: { appState.preferences.lockAfterMinutes },
                    set: { appState.preferences.lockAfterMinutes = $0 },
                )) {
                    Text("Only at launch and sleep").tag(0)
                    ForEach([1, 5, 15, 30, 60], id: \.self) { minutes in
                        Text("\(minutes) min in the background").tag(minutes)
                    }
                }
                .disabled(!appState.preferences.requireUnlock && !ProfileStore.shared.profiles.contains(where: \.requiresUnlock))
            } header: {
                Text("Profiles & Privacy")
            } footer: {
                Text("The lock also applies when the Mac sleeps or you switch users. Locked profiles ask before you switch into them. The lock hides the app; it doesn't encrypt your library.")
                    .foregroundStyle(.secondary)
            }
            .sheet(isPresented: $showProfileManager) { ProfileManagerView() }

            Section {
                @Bindable var preferences = appState.preferences
                Toggle("Back up the library automatically every day", isOn: $preferences.autoBackupEnabled)
                LabeledContent("Last automatic backup") {
                    let _ = preferences.autoBackupRevision
                    Text(preferences.lastAutoBackup(for: ProfileStore.shared.activeID).map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Never")
                        .foregroundStyle(.secondary)
                }
                .help("Each profile is backed up once a day while CloudStream is running, including profiles that are not selected.")
                if BackupService.shared.pendingExternalRestore != nil {
                    LabeledContent("Restore") {
                        Button("Finish Restoring Extensions") {
                            Task {
                                do {
                                    let result = try await BackupService.shared.retryExternalRestore(appState: appState)
                                    if result.warnings.isEmpty { appState.presentNotice("Extension setup restored") }
                                    else { appState.presentError(result.warnings.joined(separator: "\n")) }
                                } catch { appState.presentError(error.localizedDescription) }
                            }
                        }
                        .disabled(!appState.isEngineBootstrapped)
                    }
                    .help("Adds the repositories and disabled providers from the last restored backup. Your library is not changed again.")
                }
                HStack {
                    Button("Export Backup…") { BackupService.shared.exportInteractively(appState: appState) }
                        .disabled(BackupService.shared.isRestoring)
                    Button("Import Backup…") { BackupService.shared.importInteractively(appState: appState) }
                        .disabled(BackupService.shared.isRestoring)
                    if BackupService.shared.isRestoring {
                        ProgressView().controlSize(.small)
                        Text("Restoring…").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Show Backups Folder") {
                        let folder = BackupService.shared.backupsDirectory
                        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(folder)
                    }
                }
            } header: {
                Text("Backup")
            } footer: {
                Text("Backups contain your library, watch history, per-show settings, preferences and extension list — never passwords, downloaded files or Gallery stills. Import also accepts backups from CloudStream for Android. The last \(BackupService.retainedAutoBackups) automatic backups of each profile are kept.")
                    .foregroundStyle(.secondary)
            }

            Section("System Integration") {
                Toggle("Show titles from your library in Spotlight", isOn: Binding(
                    get: { appState.preferences.indexInSpotlight },
                    set: { enabled in
                        appState.preferences.indexInSpotlight = enabled
                    },
                ))
                if let failure = SpotlightIndexer.shared.lastFailure {
                    Text("Couldn’t update Spotlight: \(failure)").foregroundStyle(.secondary)
                    Button("Retry Spotlight Update") { Task { await SpotlightIndexer.shared.retry() } }
                }
                Toggle("Show CloudStream in the menu bar", isOn: Binding(
                    get: { appState.preferences.showMenuBarExtra },
                    set: { appState.preferences.showMenuBarExtra = $0 },
                ))
                Toggle("Show active downloads on the Dock icon", isOn: Binding(
                    get: { appState.preferences.showDockBadge },
                    set: { appState.preferences.showDockBadge = $0; DockBadge.update() },
                ))
            }

            Section("Maintenance") {
                // Clear Cache moved to Storage, with each cache's size and limit.
                LabeledContent("Caches") {
                    Button("Manage Storage…") { selectedTab = .storage }
                }
                .help("Sizes, limits and Clear for each cache, and the sizes of downloads and the library.")
            }

            Section {
                LabeledContent("Delete CloudStream") {
                    Button("Delete CloudStream…", role: .destructive) { showDeleteCloudStream = true }
                        .disabled(AppLock.shared.isLocked)
                        .accessibilityIdentifier("Delete CloudStream Settings Button")
                }
            } footer: {
                Text("Removes your library, history, Gallery, profiles, extensions, settings, caches and logs from this Mac, then moves CloudStream to the Trash. You’re asked to back up first. Downloaded videos are kept unless you choose otherwise.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Library

    @State private var confirmResetSuggestions = false

    private var libraryTab: some View {
        @Bindable var preferences = appState.preferences

        return Form {
            Section {
                Toggle("Update watch status automatically", isOn: $preferences.autoUpdateLibraryStatus)
            } footer: {
                Text("Playing a Plan to Watch title moves it to Watching; finishing every episode moves it to Completed. Titles outside your library are never added.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Check Watching series for new episodes", isOn: $preferences.checkForNewEpisodes)
                Toggle("Notify me about new episodes", isOn: $preferences.notifyNewEpisodes)
                    .disabled(!preferences.checkForNewEpisodes)
                LabeledContent("Check now") {
                    Button("Check") {
                        Task { await EpisodeUpdateChecker.shared.runOnce(appState: appState) }
                    }
                    .disabled(!preferences.checkForNewEpisodes || !appState.isEngineReady)
                }
            } header: {
                Text("New Episodes")
            } footer: {
                Text("Uses your installed providers, a few titles at a time, at most every 6 hours per title.")
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("Poster size") {
                    HStack {
                        Slider(value: Binding(
                            get: { Double(appState.preferences.posterSize) },
                            set: { appState.preferences.posterSize = Int($0.rounded()) },
                        ), in: Double(UserPreferences.posterSizeRange.lowerBound)...Double(UserPreferences.posterSizeRange.upperBound), step: 10)
                        .frame(width: 200)
                        .accessibilityLabel("Poster size")
                        .accessibilityValue("\(preferences.posterSize)%")
                        Text("\(preferences.posterSize)%")
                            .font(.body.monospacedDigit())
                            .frame(width: 48, alignment: .trailing)
                        Button("Reset") { appState.preferences.posterSize = UserPreferences.standardPosterSize }
                            .disabled(preferences.posterSize == UserPreferences.standardPosterSize)
                            .help("Back to the standard size")
                    }
                }
                Toggle("Show posters only", isOn: $preferences.showPostersOnly)
            } header: {
                Text("Title Cards")
            } footer: {
                Text("Poster size changes the title and episode cards on Home, in the Library, on pages, in Search and in More Like This. Show posters only hides the title, episode, year and other text under them; point at a poster to see its title.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Suggest titles from my library", isOn: $preferences.showSuggestions)
                LabeledContent("Suggestions") {
                    Button("Reset…") { confirmResetSuggestions = true }
                }
                .help("Forgets which titles you marked Not Interested, what was suggested and which title pages you opened.")
                Toggle("Show provider homepage (Discover)", isOn: $preferences.showDiscoverOnHome)
            } header: {
                Text("Home")
            } footer: {
                Text("Suggestions bring back titles you saved, started or looked at, on Home and under More Like This. They are worked out on this Mac from your library, history, ratings, pages and downloads. Nothing is sent anywhere.")
                    .foregroundStyle(.secondary)
            }

            WatchHistorySection()
        }
        .formStyle(.grouped)
        .confirmationDialog("Reset suggestions?", isPresented: $confirmResetSuggestions) {
            Button("Reset Suggestions", role: .destructive) { LibraryStore.shared.perform { try RecommendationService.shared.reset() } }
        } message: {
            Text("Titles marked Not Interested can be suggested again, and CloudStream forgets which title pages you opened. Your library and history stay.")
        }
        .onLock { confirmResetSuggestions = false }
    }

    // MARK: - Downloads

    private var downloadsTab: some View {
        Form {
            Section("Storage Destination") {
                LabeledContent("Download Folder") {
                    Button("Choose…") {
                        showFolderPicker = true
                    }
                }

                LabeledContent {
                    EmptyView()
                } label: {
                    Text(appState.preferences.downloadDirectory.path)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }

            Section {
                @Bindable var preferences = appState.preferences
                Stepper(
                    "Simultaneous downloads: \(preferences.maxConcurrentDownloads)",
                    value: $preferences.maxConcurrentDownloads,
                    in: UserPreferences.downloadConcurrencyRange,
                )
                Stepper(
                    "Per provider: \(preferences.maxDownloadsPerProvider)",
                    value: $preferences.maxDownloadsPerProvider,
                    in: UserPreferences.downloadConcurrencyRange,
                )
                .help("Limits parallel downloads from one provider so its hosts don't rate-limit you")
                // A raised limit starts waiting downloads now, not when one ends.
                .onChange(of: preferences.maxConcurrentDownloads) { DownloadService.shared.drainQueue() }
                .onChange(of: preferences.maxDownloadsPerProvider) { DownloadService.shared.drainQueue() }
                Picker("Download quality", selection: $preferences.preferredQuality) {
                    Text("Best available").tag(0)
                    Text("2160p").tag(2160)
                    Text("1080p").tag(1080)
                    Text("720p").tag(720)
                    Text("480p").tag(480)
                    Text("360p").tag(360)
                }
                .help("Picks the closest quality at or below this; other sources remain as fallbacks")
            } header: {
                Text("Transfers")
            } footer: {
                Text("Subtitles in your subtitle language (\(appState.preferences.subtitleLanguage)) are saved next to each download.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Advanced

    private var advancedTab: some View {
        Form {
            Section("Engine") {
                LabeledContent("Engine Version") {
                    Text(appState.daemonVersion ?? "Not connected")
                        .font(.body.monospaced())
                }

                LabeledContent("Providers Loaded") {
                    Text("\(appState.providers.count)")
                        .font(.body.monospacedDigit())
                }

                LabeledContent("Restart Engine") {
                    Button("Restart") {
                        DaemonSupervisor.shared.restart()
                    }
                }
                .help("Stops and restarts the engine that runs your extensions")

                LabeledContent("Extension Safe Mode") {
                    Button("Restart in Safe Mode") {
                        appState.restartEngine(safeMode: true)
                    }
                }
                .help("Restarts the engine without loading any extension, so a misbehaving one can be disabled or uninstalled. You can also hold ⌥ while CloudStream opens.")

                if appState.extensions.settings.developerModeAllowed {
                    Toggle("Developer mode: install extensions from files", isOn: Binding(
                        get: { appState.extensions.settings.developerMode },
                        set: { value in Task { await appState.extensions.setDeveloperMode(value) } }
                    ))
                    .disabled(!appState.isEngineReady)
                    .help("Adds Install from File… to Extensions. Local extensions are not verified by any repository, start disabled, and stop loading when this is turned off.")
                }

                LabeledContent("Diagnostics") {
                    Button("Export Diagnostics…") {
                        Task {
                            if let message = await DiagnosticsExporter.export(appState: appState) {
                                appState.presentError(message)
                            }
                        }
                    }
                }
                .help("Saves a support file with your extension setup and recent engine events. Passwords, cookies and tokens are removed.")
            }

            MCPSettingsSection()
        }
        .formStyle(.grouped)
    }
}

/// Settings ▸ Storage: each cache's size, limit and Clear, and the
/// sizes of what is kept (downloads, the library). Caches are rebuilt as
/// you browse; clearing one never touches downloads, the library or
/// extensions.
struct StorageSettingsView: View {
    @Environment(AppState.self) private var appState

    @State private var artworkBytes: Int64?
    @State private var savedPagesBytes: Int64?
    @State private var network: NetworkSettingsDto?
    @State private var networkError: String?
    @State private var downloadsBytes: Int64?
    @State private var libraryBytes: Int64?
    @State private var clearedAll = false

    /// Per extension, as Settings ▸ Network offered it.
    static let httpCacheSizes = [0, 25, 50, 100, 200, 500]

    var body: some View {
        Form {
            Section {
                LabeledContent("Artwork") {
                    HStack(spacing: 10) {
                        size(artworkBytes)
                        Picker("Limit", selection: artworkLimit) {
                            ForEach(ImageCache.diskLimitOptions, id: \.self) { limit in
                                Text(limit.formatted(.byteCount(style: .file))).tag(limit)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .help("Older artwork is removed first once the cache reaches this size.")
                        Button("Clear") { AppCaches.clearArtwork(); Task { await refresh() } }
                            .disabled(artworkBytes == 0)
                    }
                }
                .help("Posters and backdrops, with card-sized copies.")

                LabeledContent("Saved pages") {
                    HStack(spacing: 10) {
                        size(savedPagesBytes)
                        Button("Clear") { AppCaches.clearSavedPages(); Task { await refresh() } }
                            .disabled(savedPagesBytes == 0)
                    }
                }
                .help("Home of the last 20 providers and up to 500 info pages (200 MB), each kept 7 days, so they show at once.")

                LabeledContent("Extension HTTP cache") {
                    HStack(spacing: 10) {
                        if let network {
                            size(network.cacheSizeBytes)
                            Picker("Limit", selection: httpCacheLimit) {
                                ForEach(Self.httpCacheSizes, id: \.self) { size in
                                    Text(size == 0 ? "Off" : "\(size) MB each").tag(size)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                            Button("Clear") { Task { await clearHTTPCache() } }
                                .disabled(network.cacheSizeBytes == 0)
                        } else {
                            Text(networkError ?? "Waiting for the engine…").foregroundStyle(.secondary)
                        }
                    }
                }
                .help("Provider pages and API responses. Each extension keeps its own cache up to this size. Sites decide what may be cached.")
            } header: {
                Text("Caches")
            } footer: {
                HStack {
                    Text("Caches are rebuilt as you browse. Clearing them keeps downloads, the library and extensions.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(clearedAll ? "Cleared" : "Clear All") { Task { await clearAll() } }
                        .disabled(clearedAll)
                }
            }

            Section {
                LabeledContent("Downloads") { size(downloadsBytes) }
                    .help("Downloaded videos and their subtitles. Remove them in Downloads.")
                LabeledContent("Library and history") { size(libraryBytes) }
                    .help("Every profile's library, watch history and per-show settings.")
            } header: {
                Text("Your data")
            }
        }
        .formStyle(.grouped)
        .task(id: appState.isEngineReady) { await refresh() }
    }

    @ViewBuilder
    private func size(_ bytes: Int64?) -> some View {
        Text(bytes.map { $0.formatted(.byteCount(style: .file)) } ?? "…")
            .monospacedDigit()
            .foregroundStyle(.secondary)
    }

    private var artworkLimit: Binding<Int64> {
        Binding(
            get: { appState.preferences.artworkCacheLimitBytes },
            set: { limit in
                appState.preferences.artworkCacheLimitBytes = limit
                Task {
                    await ImageCache.shared.setMaxDiskBytes(limit)
                    await refresh()
                }
            },
        )
    }

    private var httpCacheLimit: Binding<Int> {
        Binding(
            get: { network?.httpCacheMb ?? 0 },
            set: { size in Task { await setHTTPCacheLimit(size) } },
        )
    }

    private func refresh() async {
        artworkBytes = await AppCaches.artworkBytes()
        savedPagesBytes = await AppCaches.savedPagesBytes()
        downloadsBytes = await AppCaches.downloadsBytes()
        libraryBytes = await AppCaches.libraryBytes()
        guard appState.isEngineReady else { network = nil; networkError = nil; return }
        do {
            network = try await DaemonClient.shared.networkSettings()
            networkError = nil
        } catch {
            networkError = "Unavailable"
        }
    }

    /// Fetched first, so only the cache size changes.
    private func setHTTPCacheLimit(_ size: Int) async {
        do {
            var settings = try await DaemonClient.shared.networkSettings()
            guard settings.httpCacheMb != size else { return }
            settings.httpCacheMb = size
            network = try await DaemonClient.shared.updateNetworkSettings(settings)
        } catch {
            appState.presentError("Couldn't change the HTTP cache: \(error.localizedDescription)")
        }
    }

    private func clearHTTPCache() async {
        do {
            network = try await DaemonClient.shared.clearHTTPCache()
        } catch {
            appState.presentError("Couldn't clear the HTTP cache: \(error.localizedDescription)")
        }
    }

    private func clearAll() async {
        AppCaches.clearAll()
        if appState.isEngineReady { await clearHTTPCache() }
        clearedAll = true
        await refresh()
        try? await Task.sleep(for: .seconds(2))
        clearedAll = false
    }
}

/// A view of its own: it reads the whole history, which a switch or a slider
/// elsewhere in Settings must not do again.
private struct WatchHistorySection: View {
    @State private var stats = LibraryStore.WatchStats()
    @State private var confirmClear = false

    var body: some View {
        Section("Watch History") {
            LabeledContent("Titles", value: stats.titles.formatted())
                .task(id: LibraryStore.shared.version) {
                    stats = LibraryStore.shared.readForDisplay(or: LibraryStore.WatchStats(), { try LibraryStore.shared.watchStats() })
                }
            LabeledContent("Episodes watched", value: stats.episodesWatched.formatted())
            LabeledContent("Movies watched", value: stats.moviesWatched.formatted())
            LabeledContent("Time watched", value: Duration.seconds(stats.secondsWatched)
                .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
            if stats.unownedEntries > 0 {
                Text("\(stats.unownedEntries) more entries belong to titles that are no longer stored. Clearing history removes them.")
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Clear History") {
                Button("Clear…", role: .destructive) { confirmClear = true }
                    .disabled(stats.titles == 0 && stats.unownedEntries == 0)
            }
            .help("Removes every resume position and watched mark. Library lists and favorites are kept.")
            .confirmationDialog("Clear all watch history?", isPresented: $confirmClear) {
                Button("Clear History", role: .destructive) { LibraryStore.shared.perform { try LibraryStore.shared.clearAllWatchHistory() } }
            } message: {
                Text("Resume positions and watched marks for every title are removed. This can't be undone.")
            }
            .onLock { confirmClear = false }
        }
    }
}
