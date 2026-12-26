import Foundation

/// App preferences (provider selection, repositories, download directory).
/// Stored in UserDefaults — never holds credentials (SEC-02: tokens are
/// ephemeral; sync account logins are explicitly out of scope for macOS v1).
@MainActor
@Observable
final class UserPreferences {
    static let shared = UserPreferences()

    @ObservationIgnored
    private let defaults: UserDefaults

    var activeProvider: String {
        didSet { defaults.set(activeProvider, forKey: "activeProvider") }
    }

    var repositoryURLs: [String] {
        didSet { defaults.set(repositoryURLs, forKey: "repositoryURLs") }
    }

    var downloadDirectory: URL {
        didSet { defaults.set(downloadDirectory.path, forKey: "downloadDirectory") }
    }

    var preferredQuality: Int {
        didSet { defaults.set(preferredQuality, forKey: "preferredQuality") }
    }

    var subtitleLanguage: String {
        didSet { defaults.set(subtitleLanguage, forKey: "subtitleLanguage") }
    }

    var subtitleFontSize: Double? {
        didSet { defaults.set(subtitleFontSize, forKey: "subtitleFontSize") }
    }

    var subtitleOutlineWidth: Double? {
        didSet { defaults.set(subtitleOutlineWidth, forKey: "subtitleOutlineWidth") }
    }

    var subtitleTextColor: String? {
        didSet { defaults.set(subtitleTextColor, forKey: "subtitleTextColor") }
    }

    var subtitleBackgroundColor: String? {
        didSet { defaults.set(subtitleBackgroundColor, forKey: "subtitleBackgroundColor") }
    }

    /// Auto-advance to the next episode when one finishes (Settings ▸ Playback).
    var continuousPlayback: Bool {
        didSet { defaults.set(continuousPlayback, forKey: "continuousPlayback") }
    }

    /// Zoom video to fill the player, cropping edges instead of showing
    /// letterbox bars when the video's shape differs from the screen's.
    var videoFillsScreen: Bool {
        didSet { defaults.set(videoFillsScreen, forKey: "videoFillsScreen") }
    }

    /// Simultaneous downloads overall (Android default: 3).
    var maxConcurrentDownloads: Int {
        didSet { defaults.set(maxConcurrentDownloads, forKey: "maxConcurrentDownloads") }
    }

    /// Simultaneous downloads per provider: hammering one host with a whole
    /// season in parallel gets IPs rate-limited or banned.
    var maxDownloadsPerProvider: Int {
        didSet { defaults.set(maxDownloadsPerProvider, forKey: "maxDownloadsPerProvider") }
    }

    static let downloadConcurrencyRange = BackupPreferencePolicy.downloadConcurrencyRange

    var autoAddDownloadsToLibrary: Bool {
        didSet { defaults.set(autoAddDownloadsToLibrary, forKey: "autoAddDownloadsToLibrary") }
    }

    var onboardingComplete: Bool {
        didSet { defaults.set(onboardingComplete, forKey: "onboardingComplete") }
    }

    /// Starting a Plan-to-Watch title moves it to Watching; finishing it
    /// moves it to Completed (Settings ▸ Library).
    var autoUpdateLibraryStatus: Bool {
        didSet { defaults.set(autoUpdateLibraryStatus, forKey: "autoUpdateLibraryStatus") }
    }

    /// What happens when an episode with a saved position is played.
    var resumeBehavior: ResumeBehavior {
        didSet { defaults.set(resumeBehavior.rawValue, forKey: "resumeBehavior") }
    }

    // MARK: Playback

    /// Seconds of "Up Next" countdown before auto-advancing; 0 = advance
    /// only when the episode ends.
    var nextEpisodeCountdown: Int {
        didSet { defaults.set(nextEpisodeCountdown, forKey: "nextEpisodeCountdown") }
    }

    /// ←/→ seek step (Shift doubles it).
    var seekStepSeconds: Double {
        didSet { defaults.set(seekStepSeconds, forKey: "seekStepSeconds") }
    }

    /// The manual "Skip" jump for files without chapter markers (Android's
    /// "skip op" = 85 s).
    var manualSkipSeconds: Double {
        didSet { defaults.set(manualSkipSeconds, forKey: "manualSkipSeconds") }
    }

    /// Re-apply the source, audio/subtitle language, subtitle offset and speed
    /// chosen for a title the next time it plays.
    var rememberPlaybackPerTitle: Bool {
        didSet { defaults.set(rememberPlaybackPerTitle, forKey: "rememberPlaybackPerTitle") }
    }

    /// Learn which sources work for each show and try those first (3.5).
    var learnSourceRanking: Bool {
        didSet { defaults.set(learnSourceRanking, forKey: "learnSourceRanking") }
    }

    /// Thumbnails above the timeline while hovering or dragging. Each new
    /// position fetches a little of the stream over a second connection.
    var showScrubPreviews: Bool {
        didSet { defaults.set(showScrubPreviews, forKey: "showScrubPreviews") }
    }

    var lastVolume: Double {
        didSet { defaults.set(lastVolume, forKey: "lastVolume") }
    }

    /// Highest quality picked automatically for playback; 0 = best.
    var playbackMaxQuality: Int {
        didSet { defaults.set(playbackMaxQuality, forKey: "playbackMaxQuality") }
    }

    /// Open more connections to a source when one is slower than the video.
    var usesMoreConnections: Bool {
        didSet { defaults.set(usesMoreConnections, forKey: "usesMoreConnections") }
    }

    /// What playback does when a source keeps buffering.
    var stallAction: StallAction {
        didSet { defaults.set(stallAction.rawValue, forKey: "stallAction") }
    }

    /// Preferred sources (normalised keys), most preferred first.
    var sourcePriority: [String] {
        didSet { defaults.set(sourcePriority, forKey: "sourcePriority") }
    }

    /// Sources used only as a last resort.
    var avoidedSources: [String] {
        didSet { defaults.set(avoidedSources, forKey: "avoidedSources") }
    }

    /// Sources seen in real provider sessions, most recently used first, so
    /// the priority editor can offer them. Capped; the least recently used
    /// goes first.
    var knownSources: [KnownSource] {
        didSet { Self.storeKnownSources(knownSources, in: defaults) }
    }

    var screenshotDirectory: URL {
        didSet { defaults.set(screenshotDirectory.path, forKey: "screenshotDirectory") }
    }

    // MARK: Subtitles

    /// Turn subtitles on automatically in the first available language of
    /// `preferredSubtitleLanguages`.
    var autoSelectSubtitles: Bool {
        didSet { defaults.set(autoSelectSubtitles, forKey: "autoSelectSubtitles") }
    }

    /// Fetch subtitles from OpenSubtitles.com when a source has none in the
    /// wanted languages. Works only with the user's own account there.
    var findSubtitlesAutomatically: Bool {
        didSet { defaults.set(findSubtitlesAutomatically, forKey: "findSubtitlesAutomatically") }
    }

    /// Ordered language codes (ISO 639-1), most wanted first.
    var preferredSubtitleLanguages: [String] {
        didSet { defaults.set(preferredSubtitleLanguages, forKey: "preferredSubtitleLanguages") }
    }

    /// nil = mpv default font.
    var subtitleFont: String? {
        didSet { defaults.set(subtitleFont, forKey: "subtitleFont") }
    }

    var subtitleBold: Bool {
        didSet { defaults.set(subtitleBold, forKey: "subtitleBold") }
    }

    var subtitleShadowOffset: Double {
        didSet { defaults.set(subtitleShadowOffset, forKey: "subtitleShadowOffset") }
    }

    /// mpv `sub-pos`: 100 = bottom edge, lower values move subtitles up.
    var subtitlePosition: Int {
        didSet { defaults.set(subtitlePosition, forKey: "subtitlePosition") }
    }

    /// Wanted sound, most wanted first: `SourcePreferences.originalAudio` or
    /// a language code.
    var preferredAudioLanguages: [String] {
        didSet { defaults.set(preferredAudioLanguages, forKey: "preferredAudioLanguages") }
    }

    static let defaultAudioLanguages = [SourcePreferences.originalAudio, "en"]

    var sourcePreferences: SourcePreferences {
        SourcePreferences(priority: sourcePriority, avoided: Set(avoidedSources), maxQuality: playbackMaxQuality, audio: preferredAudioLanguages)
    }

    static let knownSourcesLimit = 200

    /// Remembers the sources of a real provider session and when they were
    /// last used. The caller leaves out trailers and local files.
    func noteSources(_ links: [StreamLinkDto], providerID: String, now: Date = Date()) {
        let seen = links.compactMap { link -> KnownSource? in
            guard let name = Self.sourceName(of: link) else { return nil }
            return KnownSource(key: LinkRanker.sourceKey(name), displayName: name, lastSeen: now,
                               providerIDs: providerID.isEmpty ? [] : [providerID])
        }
        guard !seen.isEmpty else { return }
        let merged = Self.mergingSources(knownSources, seen)
        if merged != knownSources { knownSources = merged }
    }

    /// The name a link is ranked by, or nil when it is not worth listing: a
    /// link without a source is ranked by its name, which is often a file
    /// name or a title, so only a short name that reads like a server counts.
    /// A source that names the language in its links is listed once, not once
    /// for each.
    static func sourceName(of link: StreamLinkDto) -> String? {
        if !link.source.isEmpty {
            let source = link.source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !source.isEmpty else { return nil }
            let facts = LinkFacts(sourceName: source)
            return facts.audio == .unknown ? source : facts.family
        }
        let name = link.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 24, !looksLikeFileName(name) else { return nil }
        return name
    }

    static func looksLikeFileName(_ name: String) -> Bool {
        name.contains("/") || name.contains("\\")
            || name.range(of: #"\.[A-Za-z0-9]{2,4}$"#, options: .regularExpression) != nil
            || name.range(of: #"(?i)\b\d{3,4}p\b|\bS\d{1,2}\s?E\d{1,4}\b"#, options: .regularExpression) != nil
    }

    /// Adds or refreshes sources by key: the newest use sets the date and
    /// the name, providers accumulate (newest first). Most recently used
    /// first; beyond the cap the least recently used are dropped.
    static func mergingSources(_ current: [KnownSource], _ incoming: [KnownSource]) -> [KnownSource] {
        var byKey: [String: KnownSource] = [:]
        var order: [String] = []
        for source in current + incoming {
            let key = LinkRanker.sourceKey(source.key)
            guard !key.isEmpty else { continue }
            guard var existing = byKey[key] else {
                var added = source
                added.key = key
                added.providerIDs = Array(source.providerIDs.prefix(KnownSource.providerLimit))
                byKey[key] = added
                order.append(key)
                continue
            }
            if source.lastSeen >= existing.lastSeen {
                existing.lastSeen = source.lastSeen
                existing.displayName = source.displayName
                existing.providerIDs = source.providerIDs + existing.providerIDs.filter { !source.providerIDs.contains($0) }
            } else {
                let known = existing.providerIDs
                existing.providerIDs = known + source.providerIDs.filter { !known.contains($0) }
            }
            existing.providerIDs = Array(existing.providerIDs.prefix(KnownSource.providerLimit))
            byKey[key] = existing
        }
        let sorted = order.enumerated().compactMap { index, key in byKey[key].map { (index, $0) } }
            .sorted { $0.1.lastSeen != $1.1.lastSeen ? $0.1.lastSeen > $1.1.lastSeen : $0.0 < $1.0 }
            .map { $0.1 }
        return Array(sorted.prefix(knownSourcesLimit))
    }

    /// Names only, as older builds kept them: they become sources
    /// last used at `seen`, from no known extension.
    static func sourcesFromNames(_ names: [String], seen: Date) -> [KnownSource] {
        mergingSources([], names.compactMap { name -> KnownSource? in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : KnownSource(key: LinkRanker.sourceKey(trimmed), displayName: trimmed, lastSeen: seen, providerIDs: [])
        })
    }

    static func loadKnownSources(_ defaults: UserDefaults, now: Date = Date()) -> [KnownSource] {
        if let json = defaults.string(forKey: "knownSourceRecords"), let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([KnownSource].self, from: data) {
            return decoded
        }
        let names = defaults.stringArray(forKey: "knownSources") ?? []
        guard !names.isEmpty else { return [] }
        let migrated = sourcesFromNames(names, seen: now)
        storeKnownSources(migrated, in: defaults)
        return migrated
    }

    /// JSON text, so it travels in backups like any other string; the names
    /// stay under the old key for older builds.
    private static func storeKnownSources(_ sources: [KnownSource], in defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(sources), let json = String(data: data, encoding: .utf8) {
            defaults.set(json, forKey: "knownSourceRecords")
        }
        defaults.set(sources.map(\.displayName), forKey: "knownSources")
    }

    /// Forgets these sources everywhere: the list, Preferred and Avoided.
    func removeSources(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        if knownSources.contains(where: { keys.contains($0.key) }) { knownSources.removeAll { keys.contains($0.key) } }
        if sourcePriority.contains(where: keys.contains) { sourcePriority.removeAll { keys.contains($0) } }
        if avoidedSources.contains(where: keys.contains) { avoidedSources.removeAll { keys.contains($0) } }
    }

    /// After extensions were uninstalled: forgets Default sources that one
    /// of them offered and no installed extension offers. Preferred and
    /// Avoided sources stay; the editor marks them.
    func pruneSources(removedProviders removed: Set<String>, installedProviders installed: Set<String>) {
        let ranked = Set(sourcePriority + avoidedSources)
        let kept = knownSources.filter { source in
            ranked.contains(source.key) || !source.providerIDs.contains(where: removed.contains)
                || source.providerIDs.contains(where: installed.contains)
        }
        if kept.count != knownSources.count { knownSources = kept }
    }

    /// Groups of library titles without a source the user kept as they
    /// are, by profile ID. The Library banner leaves them out.
    var keptUnresolvedGroups: [String: [String]] {
        didSet { defaults.set(keptUnresolvedGroups, forKey: "keptUnresolvedGroups") }
    }

    func keptGroups(for profileID: UUID) -> Set<String> {
        Set(keptUnresolvedGroups[profileID.uuidString] ?? [])
    }

    func keepUnresolvedGroup(_ groupID: String, for profileID: UUID) {
        var kept = keptUnresolvedGroups[profileID.uuidString] ?? []
        guard !kept.contains(groupID) else { return }
        kept.append(groupID)
        keptUnresolvedGroups[profileID.uuidString] = kept
    }

    /// Provider whose homepage Home shows.
    var discoverProvider: String {
        didSet { defaults.set(discoverProvider, forKey: "discoverProvider") }
    }

    /// Title cards show the artwork alone, without the title and the line
    /// under it (Settings ▸ Library). The title stays in the tooltip and
    /// the accessibility label.
    var showPostersOnly: Bool {
        didSet { defaults.set(showPostersOnly, forKey: "showPostersOnly") }
    }

    /// Size of poster and episode cards on every screen, in percent of the
    /// standard size (Settings ▸ Library). Kept inside `posterSizeRange`.
    var posterSize: Int {
        didSet { defaults.set(posterSize, forKey: "posterSize") }
    }

    static let posterSizeRange = BackupPreferencePolicy.posterSizeRange
    static let standardPosterSize = 100

    /// What card widths are multiplied by; 1 is the standard size.
    var posterScale: CGFloat { CGFloat(posterSize) / CGFloat(Self.standardPosterSize) }

    /// Home sections the user hid.
    var showDiscoverOnHome: Bool {
        didSet { defaults.set(showDiscoverOnHome, forKey: "showDiscoverOnHome") }
    }

    /// Suggestions from the user's own library on Home and title pages
    /// (ADR-0027). Off also stops remembering which title pages were opened.
    var showSuggestions: Bool {
        didSet { defaults.set(showSuggestions, forKey: "showSuggestions") }
    }

    /// Periodically check Watching series for new episodes.
    var checkForNewEpisodes: Bool {
        didSet { defaults.set(checkForNewEpisodes, forKey: "checkForNewEpisodes") }
    }

    var notifyNewEpisodes: Bool {
        didSet { defaults.set(notifyNewEpisodes, forKey: "notifyNewEpisodes") }
    }

    /// The library collection or page Home's shelf shows.
    var homeShelf: HomeShelf {
        didSet { defaults.set(homeShelf.storageValue, forKey: "homeShelf") }
    }

    /// Sort and filters of each library collection, keyed by
    /// `LibraryCollection.rawValue`.
    var libraryViewOptions: [String: LibraryViewOptions] {
        didSet { defaults.set(try? JSONEncoder().encode(libraryViewOptions), forKey: "libraryViewOptions") }
    }

    /// Layout, grouping, sort and filters of the Gallery tab ("all") and of
    /// each board's page ("board:<id>"), as `GalleryViewOptions.key` names them.
    var galleryViewOptions: [String: GalleryViewOptions] {
        didSet { defaults.set(try? JSONEncoder().encode(galleryViewOptions), forKey: "galleryViewOptions") }
    }

    /// Drops the views of deleted boards. Only theirs: the other profiles'
    /// boards are kept here too, and this profile's library doesn't know them.
    func forgetGalleryViewOptions(ofBoards boardIDs: Set<String>) {
        let deleted = Set(boardIDs.map { GalleryViewOptions.key(boardID: $0) })
        let kept = galleryViewOptions.filter { key, _ in !deleted.contains(key) }
        if kept.count != galleryViewOptions.count { galleryViewOptions = kept }
    }

    var recentlySearched: [SearchResultDto] {
        didSet {
            defaults.set(try? JSONEncoder().encode(Array(recentlySearched.prefix(8))), forKey: "recentlySearched")
        }
    }

    init(defaults: UserDefaults = AppEnvironment.defaults) {
        self.defaults = defaults
        self.activeProvider = defaults.string(forKey: "activeProvider") ?? ""
        self.repositoryURLs = defaults.stringArray(forKey: "repositoryURLs") ?? []
        if let raw = defaults.string(forKey: "downloadDirectory"), !raw.isEmpty {
            self.downloadDirectory = URL(fileURLWithPath: raw)
        } else {
            self.downloadDirectory = AppEnvironment.directory("Downloads") ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
        }
        self.preferredQuality = defaults.integer(forKey: "preferredQuality")
        self.subtitleLanguage = defaults.string(forKey: "subtitleLanguage") ?? "en"
        self.subtitleFontSize = defaults.object(forKey: "subtitleFontSize") as? Double
        self.subtitleOutlineWidth = defaults.object(forKey: "subtitleOutlineWidth") as? Double
        // Builds ≤ 1.1 persisted ARGB; mpv expects RGBA (SubtitleColor doc).
        self.subtitleTextColor = SubtitleColor.migratingLegacy(defaults.string(forKey: "subtitleTextColor"))
        self.subtitleBackgroundColor = SubtitleColor.migratingLegacy(defaults.string(forKey: "subtitleBackgroundColor"))
        self.continuousPlayback = defaults.object(forKey: "continuousPlayback") as? Bool ?? true
        self.videoFillsScreen = defaults.bool(forKey: "videoFillsScreen")
        self.maxConcurrentDownloads = Self.clampedConcurrency(defaults.object(forKey: "maxConcurrentDownloads") as? Int, fallback: 3)
        self.maxDownloadsPerProvider = Self.clampedConcurrency(defaults.object(forKey: "maxDownloadsPerProvider") as? Int, fallback: 2)
        self.autoAddDownloadsToLibrary = defaults.object(forKey: "autoAddDownloadsToLibrary") as? Bool ?? true
        self.onboardingComplete = defaults.bool(forKey: "onboardingComplete")
        self.autoUpdateLibraryStatus = defaults.object(forKey: "autoUpdateLibraryStatus") as? Bool ?? true
        self.resumeBehavior = ResumeBehavior(rawValue: defaults.string(forKey: "resumeBehavior") ?? "") ?? .ask
        self.nextEpisodeCountdown = defaults.object(forKey: "nextEpisodeCountdown") as? Int ?? 10
        self.seekStepSeconds = (defaults.object(forKey: "seekStepSeconds") as? Double).flatMap { $0 > 0 ? $0 : nil } ?? 10
        self.manualSkipSeconds = (defaults.object(forKey: "manualSkipSeconds") as? Double).flatMap { $0 > 0 ? $0 : nil } ?? 85
        self.rememberPlaybackPerTitle = defaults.object(forKey: "rememberPlaybackPerTitle") as? Bool ?? true
        self.usesMoreConnections = defaults.object(forKey: "usesMoreConnections") as? Bool ?? true
        self.learnSourceRanking = defaults.object(forKey: "learnSourceRanking") as? Bool ?? true
        self.showScrubPreviews = defaults.object(forKey: "showScrubPreviews") as? Bool ?? true
        self.lastVolume = min(100, max(0, defaults.object(forKey: "lastVolume") as? Double ?? 100))
        self.playbackMaxQuality = defaults.integer(forKey: "playbackMaxQuality")
        // "ask" (before 1.2.0) is no longer a choice: it reads as the default.
        self.stallAction = StallAction(rawValue: defaults.string(forKey: "stallAction") ?? "") ?? .switchAutomatically
        self.sourcePriority = defaults.stringArray(forKey: "sourcePriority") ?? []
        self.avoidedSources = defaults.stringArray(forKey: "avoidedSources") ?? []
        self.knownSources = Self.loadKnownSources(defaults)
        self.discoverProvider = defaults.string(forKey: "discoverProvider") ?? ""
        self.keptUnresolvedGroups = defaults.dictionary(forKey: "keptUnresolvedGroups") as? [String: [String]] ?? [:]
        self.checkForNewEpisodes = defaults.object(forKey: "checkForNewEpisodes") as? Bool ?? true
        self.autoBackupEnabled = defaults.object(forKey: "autoBackupEnabled") as? Bool ?? true
        self.requireUnlock = defaults.bool(forKey: "requireUnlock")
        self.indexInSpotlight = defaults.object(forKey: "indexInSpotlight") as? Bool ?? true
        self.showMenuBarExtra = defaults.object(forKey: "showMenuBarExtra") as? Bool ?? true
        self.showDockBadge = defaults.object(forKey: "showDockBadge") as? Bool ?? true
        self.lockAfterMinutes = max(0, defaults.object(forKey: "lockAfterMinutes") as? Int ?? 15)
        let artworkLimit = (defaults.object(forKey: "artworkCacheLimitBytes") as? NSNumber)?.int64Value
        self.artworkCacheLimitBytes = artworkLimit.flatMap { Self.artworkCacheLimitOptions.contains($0) ? $0 : nil }
            ?? Self.defaultArtworkCacheLimitBytes
        self.notifyNewEpisodes = defaults.object(forKey: "notifyNewEpisodes") as? Bool ?? true
        self.showDiscoverOnHome = defaults.object(forKey: "showDiscoverOnHome") as? Bool ?? true
        self.showSuggestions = defaults.object(forKey: "showSuggestions") as? Bool ?? true
        self.showPostersOnly = defaults.bool(forKey: "showPostersOnly")
        self.posterSize = (defaults.object(forKey: "posterSize") as? Int)
            .flatMap { Self.posterSizeRange.contains($0) ? $0 : nil } ?? Self.standardPosterSize
        self.autoSelectSubtitles = defaults.bool(forKey: "autoSelectSubtitles")
        self.findSubtitlesAutomatically = defaults.bool(forKey: "findSubtitlesAutomatically")
        let legacyLanguage = defaults.string(forKey: "subtitleLanguage") ?? "en"
        self.preferredSubtitleLanguages = defaults.stringArray(forKey: "preferredSubtitleLanguages") ?? [legacyLanguage]
        self.preferredAudioLanguages = defaults.stringArray(forKey: "preferredAudioLanguages") ?? Self.defaultAudioLanguages
        self.subtitleFont = defaults.string(forKey: "subtitleFont")
        self.subtitleBold = defaults.bool(forKey: "subtitleBold")
        self.subtitleShadowOffset = defaults.object(forKey: "subtitleShadowOffset") as? Double ?? 0
        self.subtitlePosition = min(150, max(0, defaults.object(forKey: "subtitlePosition") as? Int ?? 100))
        if let raw = defaults.string(forKey: "screenshotDirectory"), !raw.isEmpty {
            self.screenshotDirectory = URL(fileURLWithPath: raw)
        } else {
            self.screenshotDirectory = AppEnvironment.directory("Screenshots") ?? (FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory).appendingPathComponent("CloudStream", isDirectory: true)
        }
        self.homeShelf = Self.homeShelf(from: defaults.object(forKey: "homeShelf"))
        self.libraryViewOptions = defaults.data(forKey: "libraryViewOptions")
            .flatMap { try? JSONDecoder().decode([String: LibraryViewOptions].self, from: $0) } ?? [:]
        self.galleryViewOptions = defaults.data(forKey: "galleryViewOptions")
            .flatMap { try? JSONDecoder().decode([String: GalleryViewOptions].self, from: $0) } ?? [:]
        if let data = defaults.data(forKey: "recentlySearched"),
           let decoded = try? JSONDecoder().decode([SearchResultDto].self, from: data) {
            self.recentlySearched = decoded
        } else {
            self.recentlySearched = []
        }
    }

    /// Earlier versions stored a `WatchType` raw value.
    static func homeShelf(from stored: Any?) -> HomeShelf {
        switch stored {
        case let value as String: HomeShelf(storageValue: value) ?? .default
        case let value as Int: WatchType(rawValue: value).map { .collection(LibraryCollection($0)) } ?? .default
        default: .default
        }
    }

    private static func clampedConcurrency(_ stored: Int?, fallback: Int) -> Int {
        guard let stored, stored > 0 else { return fallback }
        return min(max(stored, downloadConcurrencyRange.lowerBound), downloadConcurrencyRange.upperBound)
    }

    var repositoryMigrationComplete: Bool {
        get { defaults.bool(forKey: "repositoryMigrationComplete.v1") }
        set { defaults.set(newValue, forKey: "repositoryMigrationComplete.v1") }
    }

    func rememberSearch(_ result: SearchResultDto) {
        var current = recentlySearched.filter { $0.id != result.id }
        current.insert(result, at: 0)
        recentlySearched = Array(current.prefix(8))
    }

    func forgetSearch(_ result: SearchResultDto) {
        recentlySearched.removeAll { $0.id == result.id }
    }

    // MARK: - Backup

    /// Preference keys that travel in a backup: behaviour and appearance
    /// only — no paths (machine-specific), no onboarding/migration flags, no
    /// search history.
    static var backupKeys: [String] { BackupPreferencePolicy.keys }

    func backupValues() -> [String: BackupValue] {
        var result: [String: BackupValue] = [:]
        for key in Self.backupKeys {
            if let raw = defaults.object(forKey: key), let value = BackupValue(any: raw) {
                result[key] = value
            }
        }
        // Read as the app uses them: the stored value may be from a build
        // that wrote it another way (see `init`).
        if result["stallAction"] != nil { result["stallAction"] = .string(stallAction.rawValue) }
        if result["subtitleTextColor"] != nil, let subtitleTextColor { result["subtitleTextColor"] = .string(subtitleTextColor) }
        if result["subtitleBackgroundColor"] != nil, let subtitleBackgroundColor {
            result["subtitleBackgroundColor"] = .string(subtitleBackgroundColor)
        }
        let (values, dropped) = BackupPreferencePolicy.usable(result)
        if !dropped.isEmpty { DaemonLog.client("backup.preferences_skipped", fields: ["keys": dropped.joined(separator: ",")]) }
        return values
    }

    /// Restores whitelisted values through the typed properties (so observers
    /// update and invalid values are normalised). Unknown keys are ignored.
    func applyBackupValues(_ input: [String: BackupValue]) throws {
        let values = try BackupPreferencePolicy.validated(input)
        func bool(_ key: String) -> Bool? { if case .bool(let v)? = values[key] { return v }; return nil }
        func int(_ key: String) -> Int? {
            switch values[key] { case .int(let v)?: return v; case .double(let v)?: return Int(exactly: v); default: return nil }
        }
        func double(_ key: String) -> Double? {
            switch values[key] { case .double(let v)?: return v; case .int(let v)?: return Double(v); default: return nil }
        }
        func string(_ key: String) -> String? { if case .string(let v)? = values[key] { return v }; return nil }
        func strings(_ key: String) -> [String]? { if case .strings(let v)? = values[key] { return v }; return nil }

        if let v = bool("continuousPlayback") { continuousPlayback = v }
        if let v = bool("videoFillsScreen") { videoFillsScreen = v }
        if let v = int("maxConcurrentDownloads") { maxConcurrentDownloads = Self.clampedConcurrency(v, fallback: maxConcurrentDownloads) }
        if let v = int("maxDownloadsPerProvider") { maxDownloadsPerProvider = Self.clampedConcurrency(v, fallback: maxDownloadsPerProvider) }
        if let v = bool("autoAddDownloadsToLibrary") { autoAddDownloadsToLibrary = v }
        if let v = int("preferredQuality"), v >= 0 { preferredQuality = v }
        if let v = string("subtitleLanguage") { subtitleLanguage = v }
        if let v = double("subtitleFontSize"), (10...200).contains(v) { subtitleFontSize = v }
        if let v = double("subtitleOutlineWidth"), (0...20).contains(v) { subtitleOutlineWidth = v }
        if let v = string("subtitleTextColor") { subtitleTextColor = SubtitleColor.migratingLegacy(v) }
        if let v = string("subtitleBackgroundColor") { subtitleBackgroundColor = SubtitleColor.migratingLegacy(v) }
        if let v = bool("autoUpdateLibraryStatus") { autoUpdateLibraryStatus = v }
        if let v = string("resumeBehavior").flatMap(ResumeBehavior.init(rawValue:)) { resumeBehavior = v }
        if let v = int("nextEpisodeCountdown"), (0...120).contains(v) { nextEpisodeCountdown = v }
        if let v = double("seekStepSeconds"), v > 0, v <= 300 { seekStepSeconds = v }
        if let v = double("manualSkipSeconds"), v > 0, v <= 600 { manualSkipSeconds = v }
        if let v = bool("rememberPlaybackPerTitle") { rememberPlaybackPerTitle = v }
        if let v = bool("usesMoreConnections") { usesMoreConnections = v }
        if let v = bool("learnSourceRanking") { learnSourceRanking = v }
        if let v = bool("showScrubPreviews") { showScrubPreviews = v }
        if let v = int("playbackMaxQuality"), v >= 0 { playbackMaxQuality = v }
        if let v = string("stallAction").flatMap(StallAction.init(rawValue:)) { stallAction = v }
        if let v = strings("sourcePriority") { sourcePriority = v.map(LinkRanker.sourceKey) }
        if let v = strings("avoidedSources") { avoidedSources = v.map(LinkRanker.sourceKey) }
        if let records = string("knownSourceRecords").flatMap({ Self.sourcesFromBackup($0) }) {
            knownSources = Self.mergingSources(knownSources, records)
        } else if let v = strings("knownSources") {
            knownSources = Self.mergingSources(knownSources, Self.sourcesFromNames(v, seen: Date()))
        }
        if let v = bool("autoSelectSubtitles") { autoSelectSubtitles = v }
        if let v = bool("findSubtitlesAutomatically") { findSubtitlesAutomatically = v }
        if let v = strings("preferredSubtitleLanguages") { preferredSubtitleLanguages = v }
        if let v = strings("preferredAudioLanguages") { preferredAudioLanguages = v }
        if let v = string("subtitleFont") { subtitleFont = v }
        if let v = bool("subtitleBold") { subtitleBold = v }
        if let v = double("subtitleShadowOffset"), (0...10).contains(v) { subtitleShadowOffset = v }
        if let v = int("subtitlePosition") { subtitlePosition = min(150, max(0, v)) }
        if let v = string("discoverProvider") { discoverProvider = v }
        if let v = bool("showDiscoverOnHome") { showDiscoverOnHome = v }
        if let v = bool("showSuggestions") { showSuggestions = v }
        if let v = bool("showPostersOnly") { showPostersOnly = v }
        if let v = int("posterSize"), Self.posterSizeRange.contains(v) { posterSize = v }
        if let v = bool("checkForNewEpisodes") { checkForNewEpisodes = v }
        if let v = bool("notifyNewEpisodes") { notifyNewEpisodes = v }
        if let v = bool("autoBackupEnabled") { autoBackupEnabled = v }
        if let v = bool("indexInSpotlight") { indexInSpotlight = v }
        if let v = bool("showMenuBarExtra") { showMenuBarExtra = v }
        if let v = bool("showDockBadge") { showDockBadge = v }
    }

    /// Sources a backup carries; dates past now are taken as now.
    static func sourcesFromBackup(_ json: String) -> [KnownSource]? {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([KnownSource].self, from: data) else { return nil }
        let now = Date()
        return decoded.map { source in
            var source = source
            source.displayName = String(source.displayName.prefix(200))
            source.lastSeen = min(source.lastSeen, now)
            return source
        }
    }

    /// Require Touch ID / password to open the app.
    var requireUnlock: Bool {
        didSet {
            defaults.set(requireUnlock, forKey: "requireUnlock")
            // The app lock also keeps library titles out of Spotlight.
            if oldValue != requireUnlock { spotlightPreferenceChanged?() }
        }
    }

    /// Artwork disk cache limit, one of `artworkCacheLimitOptions`
    /// (Settings ▸ Storage). Not part of backups: it is this Mac's.
    var artworkCacheLimitBytes: Int64 {
        didSet { defaults.set(artworkCacheLimitBytes, forKey: "artworkCacheLimitBytes") }
    }

    /// The artwork limits Settings ▸ Storage offers and the
    /// default. Here, not in `ImageCache`, so the preference
    /// policy builds without the UI.
    nonisolated static let artworkCacheLimitOptions: [Int64] = [500_000_000, 1_000_000_000, 2_000_000_000, 5_000_000_000]
    nonisolated static let defaultArtworkCacheLimitBytes: Int64 = 1_000_000_000

    /// Re-lock after the app was in the background this long; 0 = only on
    /// launch, sleep and user switch.
    var lockAfterMinutes: Int {
        didSet { defaults.set(lockAfterMinutes, forKey: "lockAfterMinutes") }
    }

    // MARK: System integration

    /// Bound by the application-owned indexer. Keeping this a Foundation-only
    /// callback preserves preference validation in the isolated backup harness.
    @ObservationIgnored var spotlightPreferenceChanged: (@MainActor () -> Void)?

    var indexInSpotlight: Bool {
        didSet {
            defaults.set(indexInSpotlight, forKey: "indexInSpotlight")
            if oldValue != indexInSpotlight { spotlightPreferenceChanged?() }
        }
    }

    var showMenuBarExtra: Bool {
        didSet { defaults.set(showMenuBarExtra, forKey: "showMenuBarExtra") }
    }

    var showDockBadge: Bool {
        didSet { defaults.set(showDockBadge, forKey: "showDockBadge") }
    }

    /// Daily rolling backups in Application Support.
    var autoBackupEnabled: Bool {
        didSet { defaults.set(autoBackupEnabled, forKey: "autoBackupEnabled") }
    }

    /// Last successful automatic backup of one profile. Each profile has its
    /// own clock; the old app-wide value said nothing about which profile it
    /// covered, so it is not carried over.
    func lastAutoBackup(for profileID: UUID) -> Date? {
        (defaults.dictionary(forKey: "lastAutoBackupByProfile") as? [String: Date])?[profileID.uuidString]
    }

    func setLastAutoBackup(_ date: Date?, for profileID: UUID) {
        var values = (defaults.dictionary(forKey: "lastAutoBackupByProfile") as? [String: Date]) ?? [:]
        values[profileID.uuidString] = date
        defaults.set(values, forKey: "lastAutoBackupByProfile")
        autoBackupRevision &+= 1
    }

    /// Observation hook for the "last automatic backup" row.
    private(set) var autoBackupRevision: UInt64 = 0

    func clearSearchHistory() {
        recentlySearched = []
    }
}

/// A source the priority editor offers.
struct KnownSource: Codable, Sendable, Hashable {
    static let providerLimit = 16

    /// `LinkRanker.sourceKey`.
    var key: String
    var displayName: String
    var lastSeen: Date
    /// Providers (`providerKey`) whose links offered it, newest first; empty
    /// for sources kept from before this was recorded.
    var providerIDs: [String]
}

/// What Settings ▸ Playback ▸ Source priority ▸ Clean Up… offers to remove:
/// sources only uninstalled extensions offered, and Default
/// sources not used for 90 days. Preferred and Avoided sources are listed
/// but start unticked.
enum SourceCleanup {
    static let unusedAfter: TimeInterval = 90 * 24 * 60 * 60

    enum Reason: Sendable, Equatable {
        case uninstalled, unused
    }

    struct Candidate: Identifiable, Sendable, Equatable {
        let key: String
        let name: String
        let ranked: Bool
        let reason: Reason
        var id: String { key }
    }

    /// `installedProviders` is nil while the extension list is incomplete;
    /// then no source counts as uninstalled.
    static func candidates(sources: [KnownSource], ranked: Set<String>, installedProviders: Set<String>?,
                           now: Date) -> [Candidate] {
        sources.compactMap { source in
            let isRanked = ranked.contains(source.key)
            if let installedProviders, !source.providerIDs.isEmpty,
               !source.providerIDs.contains(where: installedProviders.contains) {
                return Candidate(key: source.key, name: source.displayName, ranked: isRanked, reason: .uninstalled)
            }
            if !isRanked, now.timeIntervalSince(source.lastSeen) >= unusedAfter {
                return Candidate(key: source.key, name: source.displayName, ranked: false, reason: .unused)
            }
            return nil
        }
    }

    /// What starts ticked: every candidate that is not ranked.
    static func defaultSelection(_ candidates: [Candidate]) -> Set<String> {
        Set(candidates.filter { !$0.ranked }.map(\.key))
    }
}

enum ResumeBehavior: String, CaseIterable, Identifiable, Sendable {
    /// Android's resume dialog: "Resume from 34:12 / Start Over".
    case ask
    case alwaysResume
    case alwaysStartOver

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ask: return "Ask Every Time"
        case .alwaysResume: return "Always Resume"
        case .alwaysStartOver: return "Always Start Over"
        }
    }
}

/// Settings ▸ Playback ▸ "When a source keeps buffering".
/// The player never asks: it moves to the next source on its own, or, with
/// Do Nothing, stays where it is.
enum StallAction: String, CaseIterable, Identifiable, Sendable {
    case switchAutomatically
    case never

    var id: String { rawValue }

    var label: String {
        switch self {
        case .switchAutomatically: return "Switch Automatically"
        case .never: return "Do Nothing"
        }
    }
}
