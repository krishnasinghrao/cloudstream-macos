import AppKit
import SwiftUI

/// MediaDetailView: Apple TV macOS media details layout.
/// Features a prominent top-anchored hero backdrop with buttons and metadata
/// positioned lower down to showcase the artwork cleanly.
/// Includes an expandable synopsis, the classic image-based Cast & Crew shelf,
/// and an episode list for series.
struct MediaDetailView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var windowSession
    @Environment(\.colorScheme) private var colorScheme

    let details: DetailsDto
    /// Re-fetches details bypassing the daemon cache (toolbar ⌘R).
    var onRefresh: (() -> Void)? = nil
    var artworkReloadToken = 0

    @State private var selectedSeason = 1
    /// Season whose "Download from…" source picker is open.
    @State private var seasonSourcePicker: Int?
    @State private var showMovieSourcePicker = false
    @State private var isPlotExpanded = false
    @State private var preferDub = false

    /// Library state cached per store version: the hero screen
    /// re-renders often (hover, selection), and re-running four synchronous
    /// SwiftData fetches per render stalls the main thread. `.task(id:)` on
    /// the store version refreshes the cache off the render path and doubles
    /// as the observation hook for mutations.
    @State private var cachedIsFavorite = false
    @State private var cachedWatchType: WatchType?
    @State private var cachedResume: SourceState?
    /// Every source of this title, its primary first (ADR-0020); one entry when not merged.
    @State private var cachedSources: [SourceState] = []
    /// The library entry this page shows, so the Sources row can mark it.
    @State private var cachedItemID: String?
    /// Per-episode history keyed by `EpisodeDto.data`.
    @State private var cachedProgress: [String: EpisodeProgressSnapshot] = [:]
    /// Episode waiting on the "Resume / Start Over" choice.
    @State private var resumePrompt: ResumePrompt?
    @State private var didAutoSelectSeason = false
    @State private var noteDraft = ""
    /// The saved note the draft started from: what differs from it was typed here.
    @State private var noteLoadedText = ""
    @State private var noteLoaded = false
    /// The profile store the draft was loaded from; a save never lands in another profile.
    @State private var noteOwner: LibraryStore.ProfileOperationContext?
    @FocusState private var noteFocused: Bool
    /// This page, for the window's hook that saves its note.
    @State private var pageID = UUID()
    /// Reads the lone poster's shape for HeroArtwork.
    @State private var posterShapeLoader = ArtworkLoader()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Heights of the synopsis as shown and at full length: "More" appears
    /// only when the four-line clamp actually hides text.
    @State private var plotShownHeight: CGFloat = 0
    @State private var plotFullHeight: CGFloat = 0

    struct ResumePrompt: Identifiable {
        let episode: EpisodeDto
        let position: Double
        var id: String { episode.data }
    }

    /// What this page shows of a library entry, copied: the body runs again
    /// after a save that deleted the entry (Clear Watch History), and a
    /// deleted model must not be read.
    struct SourceState: Equatable, Identifiable {
        let id: String
        let providerName: String
        let providerID: String?
        let providerURL: String
        /// Merged into another entry, so it can be separated again.
        let isMergedSecondary: Bool
        let userRating: Int
        let userNote: String?
        let lastEpisodeData: String?
        let lastSeason: Int?
        let lastEpisode: Int?
        let lastAudio: String?
        let progressSeconds: Double
        let totalDurationSeconds: Double

        init(_ item: StoredMediaItem) {
            id = item.id
            providerName = item.providerName
            providerID = item.providerID
            providerURL = item.providerURL
            isMergedSecondary = item.mergedIntoID != nil
            userRating = item.userRating
            userNote = item.userNote
            lastEpisodeData = item.lastEpisodeData
            lastSeason = item.lastSeason
            lastEpisode = item.lastEpisode
            lastAudio = item.lastAudio
            progressSeconds = item.progressSeconds
            totalDurationSeconds = item.totalDurationSeconds
        }
    }

    /// A page that was loaded again can list other episodes, or the same ones
    /// under other data.
    private struct RefreshKey: Equatable {
        let version: UInt64
        let episodes: Int
        let last: String?
    }

    private func refreshLibraryState() {
        cachedIsFavorite = LibraryStore.shared.readForDisplay(or: false, { try LibraryStore.shared.isFavorite(details: details) })
        cachedWatchType = LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.watchType(details: details) })
        cachedResume = LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.resumeItem(for: details).map(SourceState.init) })
        cachedSources = LibraryStore.shared.readForDisplay(or: [], { try LibraryStore.shared.titleSources(details: details).map(SourceState.init) })
        cachedItemID = cachedSources.count > 1
            ? LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.persistedItemID(for: details) }) : nil
        cachedProgress = details.isSeries ? LibraryStore.shared.readForDisplay(or: [:], { try LibraryStore.shared.episodeProgress(details: details) }) : [:]
        if !noteLoaded || !noteFocused {
            noteLoadedText = titleEntry?.userNote ?? ""
            noteDraft = noteLoadedText
            noteOwner = try? LibraryStore.shared.captureProfileOperation()
            noteLoaded = true
        }
        if !didAutoSelectSeason, details.isSeries {
            didAutoSelectSeason = true
            preferDub = details.isAnime && cachedResume?.lastAudio == "dub"
            // Open on the season the user is actually in, not always Season 1.
            // An extra without a season is listed under Specials (0).
            if let pick = nextPick, availableSeasons.contains(pick.episode.season ?? 0) {
                selectedSeason = pick.episode.season ?? 0
            }
        }
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                heroSection
                synopsisSection
                personalSection

                if !details.actors.isEmpty {
                    castSection
                }

                if details.isSeries {
                    episodeSection
                        .padding(.horizontal, 36)
                        .padding(.top, 24)
                }

                MoreLikeThisSection(details: details)
            }
            .padding(.bottom, 60)
        }
        // The safe-area edge, title and toolbar background belong to the one
        // container that hosts this view (DetailsDestinationView): applied at
        // both levels they fought in full screen and clipped the toolbar.
        .task(id: RefreshKey(version: LibraryStore.shared.version, episodes: details.episodes.count, last: details.episodes.last?.data)) {
            refreshLibraryState()
        }
        .onAppear { windowSession.holdEdits(of: pageID, commit: saveNote) }
        .onDisappear { windowSession.releaseEdits(of: pageID) }
        .userActivity(UserActivityType.viewTitle) { activity in
            activity.title = details.name
            activity.isEligibleForHandoff = true
            activity.isEligibleForSearch = false
            var info = ["provider": details.provider, "url": details.url]
            if let providerID = details.providerId { info["providerId"] = providerID }
            activity.userInfo = info
            activity.requiredUserInfoKeys = ["provider", "url"]
        }
        .confirmationDialog(
            resumePrompt.map { "Resume \(PlayerViewModel.episodeLabel(for: $0.episode, fallbackIndex: nil))?" } ?? "",
            isPresented: Binding(get: { resumePrompt != nil }, set: { if !$0 { resumePrompt = nil } }),
            presenting: resumePrompt,
        ) { prompt in
            Button("Resume from \(WatchProgressPolicy.timestamp(prompt.position))") {
                startEpisode(prompt.episode, resumeAt: prompt.position)
            }
            .keyboardShortcut(.defaultAction)
            Button("Start Over") {
                startEpisode(prompt.episode, resumeAt: nil)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("You can change this in Settings ▸ Playback.")
        }
        .onLock { resumePrompt = nil }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) { actionButtons }
        }
        .focusedSceneValue(\.titlePage, TitlePageCommands(
            name: details.name,
            isFavorite: cachedIsFavorite,
            reload: onRefresh,
            play: { play() },
            toggleFavorite: { LibraryStore.shared.perform { try LibraryStore.shared.toggleFavorite(details: details) } },
        ))
    }

    @ViewBuilder
    private var actionButtons: some View {
        if let onRefresh {
            Button(action: onRefresh) {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            .labelStyle(.iconOnly)
            // ⌘R lives on View ▸ Reload Page.
            .help("Reload details from the provider (⌘R)")
        }

        let isFavorite = cachedIsFavorite
        Button {
            LibraryStore.shared.perform { try LibraryStore.shared.toggleFavorite(details: details) }
        } label: {
            Label(
                isFavorite ? "Remove from Favorites" : "Add to Favorites",
                systemImage: isFavorite ? "heart.fill" : "heart",
            )
        }
        .labelStyle(.iconOnly)
        // ⌘D lives on Title ▸ Add to Favorites.
        .help(isFavorite ? "Remove from Favorites (⌘D)" : "Add to Favorites (⌘D)")

        AddToPageMenu(details: details)
            .labelStyle(.iconOnly)
            .help("Add this title to one of your pages")

        if let shareURL = externalURL {
            ShareLink(item: shareURL) {
                Label("Share Link", systemImage: "square.and.arrow.up")
            }
            .labelStyle(.iconOnly)
            .help("Share Link")

            Button {
                NSWorkspace.shared.open(shareURL)
            } label: {
                Label("Open in Browser", systemImage: "safari")
            }
            .labelStyle(.iconOnly)
            .help("Open in Browser")
        }
    }

    // MARK: - Actions

    private var externalURL: URL? {
        guard let url = URL(string: details.url),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    /// Primary button: resumes the in-progress episode or starts the next
    /// unwatched one (Android's "Play S2 · E6"). Movies resume their position.
    private func play() {
        if details.isSeries {
            guard let pick = nextPick else { return }
            startEpisode(pick.episode, resumeAt: pick.resumeAt)
            return
        }
        let resume = LibraryStore.shared.readForDisplay(or: nil, { try LibraryStore.shared.resumeItem(for: details) })
        let position = resume?.progressSeconds ?? 0
        let finished = resume.map { WatchProgressPolicy.isWatched(position: $0.progressSeconds, duration: $0.totalDurationSeconds) } ?? false
        startEpisode(nil, resumeAt: position > WatchProgressPolicy.minimumResumeSeconds && !finished ? position : nil)
    }

    private func startEpisode(_ episode: EpisodeDto?, resumeAt: Double?) {
        Task {
            await appState.player.play(
                details: details,
                episode: episode,
                resumeAt: resumeAt,
                preferences: UserPreferences.shared,
            )
        }
    }

    /// Episode-row tap: honours Settings ▸ Playback ▸ "When Resuming".
    private func playEpisodeFromRow(_ episode: EpisodeDto) {
        guard let snapshot = cachedProgress[episode.data], snapshot.isResumable else {
            startEpisode(episode, resumeAt: nil)
            return
        }
        switch UserPreferences.shared.resumeBehavior {
        case .ask: resumePrompt = ResumePrompt(episode: episode, position: snapshot.positionSeconds)
        case .alwaysResume: startEpisode(episode, resumeAt: snapshot.positionSeconds)
        case .alwaysStartOver: startEpisode(episode, resumeAt: nil)
        }
    }

    /// What the primary button plays for a series.
    private var nextPick: NextEpisodeResolver.Pick? {
        NextEpisodeResolver.pick(
            in: details, progress: cachedProgress,
            last: cachedResume.map { .init(data: $0.lastEpisodeData, season: $0.lastSeason, episode: $0.lastEpisode, audio: $0.lastAudio) },
            edition: edition)
    }

    private var edition: String { preferDub ? "dub" : "sub" }

    /// Every episode in viewing order, following the sub/dub preference.
    private var playbackSequence: PlaybackSequence {
        PlaybackSequence(episodes: details.episodes, edition: details.isAnime ? edition : nil)
    }

    private func downloadSeason(season: Int, source: DownloadPolicy.SourceChoice? = nil) {
        let requests = episodes(forSeason: season).map { downloadRequest(for: $0, source: source) }
        DownloadService.shared.enqueueBatch(requests)
    }

    /// The episode whose sources stand in for the season: the first one that
    /// would actually be downloaded.
    private func sourceSampleEpisode(forSeason season: Int) -> EpisodeDto? {
        let seasonEpisodes = episodes(forSeason: season)
        return seasonEpisodes.first { episode in
            DownloadService.shared.activeItem(forProvider: details.provider, episodeData: episode.data) == nil
                && DownloadService.shared.completedRecord(provider: details.provider, episodeData: episode.data) == nil
        } ?? seasonEpisodes.first
    }

    @ViewBuilder
    private func seasonSourcePickerContent(season: Int) -> some View {
        if let sample = sourceSampleEpisode(forSeason: season) {
            DownloadSourcePicker(
                title: "Download \(details.seasonTitle(season)) from",
                footnote: "Sources of \(PlayerViewModel.episodeLabel(for: sample, fallbackIndex: details.episodes.firstIndex(of: sample))). Episodes without this source use the best available one.",
                provider: details.provider,
                providerID: details.providerId,
                episodeData: sample.data,
            ) { source in
                downloadSeason(season: season, source: source)
            }
        }
    }

    private func downloadMovie(source: DownloadPolicy.SourceChoice? = nil) {
        guard let dataString = details.movieData else { return }
        DownloadService.shared.enqueue(
            DownloadService.Request(
                title: details.name,
                episodeLabel: "Movie",
                provider: details.provider,
                providerID: details.providerId,
                episodeData: dataString,
                directory: UserPreferences.shared.downloadDirectory,
                baseName: details.name,
                durationSeconds: details.durationMinutes.map { Double($0) * 60 },
                preferredSource: source,
            ),
        )
    }

    private func enqueueEpisodeDownload(_ episode: EpisodeDto, source: DownloadPolicy.SourceChoice? = nil) {
        DownloadService.shared.enqueue(downloadRequest(for: episode, source: source))
    }

    /// Series files go into a per-show folder (Android parity); dubbed
    /// episodes get a suffix so they never share a name with the sub.
    private func downloadRequest(for episode: EpisodeDto, source: DownloadPolicy.SourceChoice? = nil) -> DownloadService.Request {
        let label = PlayerViewModel.episodeLabel(for: episode, fallbackIndex: details.episodes.firstIndex(of: episode))
        let audioSuffix = episode.isDub ? " (Dub)" : ""
        return DownloadService.Request(
            title: details.name,
            episodeLabel: label + audioSuffix,
            provider: details.provider,
            providerID: details.providerId,
            episodeData: episode.data,
            directory: UserPreferences.shared.downloadDirectory
                .appendingPathComponent(DownloadService.sanitizedFileName(details.name), isDirectory: true),
            baseName: "\(details.name) \(label)\(audioSuffix)",
            durationSeconds: episode.runTimeMinutes.map { Double($0) * 60 },
            preferredSource: source,
        )
    }

    // MARK: - Hero Section

    /// What the hero can show: a widescreen backdrop fills
    /// the full-height banner; a lone portrait poster is centred over a
    /// blurred copy of itself instead of being stretched; with no artwork the
    /// banner collapses to a compact gradient instead of a vacant 580 pt box.
    ///
    /// The one exception to the lone-poster layout: a poster that is itself
    /// landscape (a 16:9 video thumbnail, say) is a backdrop in all but name,
    /// so it fills the full-height banner too. Its shape is read from the
    /// decoded image (usually already known from the search or library card),
    /// never guessed from the provider or URL. Titles with a backdrop, or with
    /// a portrait or square poster, are unaffected.
    enum HeroArtwork: Equatable {
        case backdrop(String)
        /// A landscape poster with no backdrop, shown as the banner.
        case thumbnail(String)
        case poster(String)
        case none

        /// - Parameter posterShape: the poster's decoded shape, when known.
        ///   Consulted only when there is no backdrop; unknown means portrait.
        /// - Parameter poster: the poster the user chose (ADR-0025), shown in
        ///   place of the provider's.
        init(details: DetailsDto, posterShape: ArtworkGeometry? = nil, poster chosen: String? = nil) {
            if let banner = details.backgroundPosterUrl?.nonEmpty { self = .backdrop(banner) }
            else if let poster = chosen ?? details.posterUrl?.nonEmpty {
                self = posterShape?.isLandscape == true ? .thumbnail(poster) : .poster(poster)
            }
            else { self = .none }
        }

        /// The poster whose shape decides between `.thumbnail` and `.poster`:
        /// nil whenever a backdrop exists, so those titles do no extra work.
        static func posterToMeasure(in details: DetailsDto, poster chosen: String? = nil) -> String? {
            details.backgroundPosterUrl?.nonEmpty == nil ? (chosen ?? details.posterUrl?.nonEmpty) : nil
        }

        /// What Save Backdrop to Gallery saves: nil when the hero shows the
        /// poster, or nothing.
        func backdropRequest(headers: [String: String]?) -> ArtworkRequest? {
            guard case .backdrop(let url) = self else { return nil }
            return ArtworkRequest(url: url, headers: headers, rendition: .full)
        }

        var height: CGFloat {
            switch self {
            case .backdrop, .thumbnail: 580
            case .poster: 440
            case .none: 260
            }
        }
    }

    @ViewBuilder
    private func heroArtwork(_ artwork: HeroArtwork, height: CGFloat) -> some View {
        switch artwork {
        case .backdrop(let url):
            PosterImage(url: url, alignment: .top, placeholderIcon: nil, surface: ArtworkHero.surface, headers: details.posterHeaders, rendition: .full, urgent: true)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .clipped()
        case .thumbnail(let url):
            // Centred rather than top-aligned: many video thumbnails carry
            // letterbox bars at the top and bottom.
            PosterImage(url: url, alignment: .center, placeholderIcon: nil, surface: ArtworkHero.surface, headers: details.posterHeaders, rendition: .full, urgent: true)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .clipped()
        case .poster(let url):
            ZStack {
                PosterImage(url: url, alignment: .center, placeholderIcon: nil, surface: ArtworkHero.surface, headers: details.posterHeaders, rendition: .full, urgent: true)
                    .frame(maxWidth: .infinity)
                    .frame(height: height)
                    .blur(radius: 40, opaque: true)
                    .opacity(0.55)
                    .background(colorScheme == .dark ? .clear : .black)
                    .clipped()
                    .accessibilityHidden(true)
                PosterImage(url: url, alignment: .center, placeholderIcon: nil, surface: ArtworkHero.surface, headers: details.posterHeaders, rendition: .full, urgent: true)
                    .aspectRatio(2 / 3, contentMode: .fit)
                    .frame(height: height - 120)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 48)
                    .padding(.bottom, 60)
            }
            .frame(height: height)
        case .none:
            LinearGradient(colors: colorScheme == .dark ? [Color.accentColor.opacity(0.28), Color.canvas]
                               : [Color.accentColor.opacity(0.75), Color.accentColor.opacity(0.4)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .background(colorScheme == .dark ? .clear : .black)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .accessibilityHidden(true)
        }
    }

    /// The lone poster's shape, read through the same shared cache request
    /// the hero's PosterImage makes, so it never adds a download.
    private var posterShapeRequest: ArtworkRequest? {
        ArtworkRequest(url: HeroArtwork.posterToMeasure(in: details, poster: LibraryStore.shared.customPoster(for: details)),
                       headers: details.posterHeaders, rendition: .full)
    }

    private struct ShapeLoad: Hashable {
        let request: ArtworkRequest?
        let reloadToken: Int
    }

    private var logoTitle: TitleLogos.Title {
        TitleLogos.Title(id: (try? LibraryStore.shared.persistedItemID(for: details)) ?? details.id, name: details.name,
                         mediaType: details.type, year: details.year, externalIDs: TitleMetadata.externalIDs(from: details.syncIds))
    }

    private var heroSection: some View {
        let shapeRequest = posterShapeRequest
        let posterShape = shapeRequest.flatMap {
            posterShapeLoader.phase(for: $0).asset?.geometry ?? ImageCache.shared.geometry(for: $0)
        }
        let artwork = HeroArtwork(details: details, posterShape: posterShape, poster: LibraryStore.shared.customPoster(for: details))
        let heroHeight = artwork.height

        return ZStack(alignment: .bottomLeading) {
            heroArtwork(artwork, height: heroHeight)
                // ⌘R retries artwork that failed to load (memory hits stay instant).
                .id(artworkReloadToken)

            heroShade

            // Content inside the hero pinned to the bottom: Title, Metadata, Action Buttons
            VStack(alignment: .leading, spacing: 10) {
                // 1. Title: logo artwork when there is any, else text
                HeroTitle(title: logoTitle, logoURL: details.logoUrl, headers: details.posterHeaders, savesLogoOf: details)

                // 2. Metadata Badges Row (Left badges, Right provider pill)
                metadataBadges

                if let nextAiring = details.nextAiring, nextAiring.date > Date() {
                    nextAiringBadge(nextAiring)
                }

                // 3. Action Buttons (Play, Watching, Download)
                actionBar
            }
            .padding(.horizontal, 36)
            .padding(.bottom, colorScheme == .dark ? 16 : 24)
        }
        .frame(height: heroHeight)
        // Right-click the artwork; the logo and the buttons keep their own
        // menus. The picture under the pointer comes first. The poster stays
        // on offer over a backdrop, as the page shows it nowhere else then.
        .contextMenu {
            if let backdrop = artwork.backdropRequest(headers: details.posterHeaders) {
                SaveArtworkToGalleryButton(artwork: .backdrop, request: backdrop, details: details)
                Divider()
            }
            SavePosterToGalleryButton(details: details)
            ChangePosterMenuItems(details: details)
        }
        .task(id: ShapeLoad(request: shapeRequest, reloadToken: artworkReloadToken)) {
            await posterShapeLoader.load(shapeRequest, force: artworkReloadToken > 0, urgent: true)
        }
        .onChange(of: ArtworkRetry.shared.generation) {
            guard case .failure = posterShapeLoader.phase(for: shapeRequest) else { return }
            Task { await posterShapeLoader.load(shapeRequest, urgent: true) }
        }
    }

    /// Behind the title, badges and buttons; the upper half stays clear, so
    /// the artwork's own lettering and faces are unobscured (`ArtworkHero`).
    @ViewBuilder
    private var heroShade: some View {
        if colorScheme == .dark {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .clear, location: 0.55),
                    .init(color: Color.canvas.opacity(0.4), location: 0.72),
                    .init(color: Color.canvas.opacity(0.85), location: 0.88),
                    .init(color: Color.canvas, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            LinearGradient(stops: [.init(color: .clear, location: 0.5), .init(color: .black.opacity(0.4), location: 0.75),
                                   .init(color: .black.opacity(0.6), location: 0.9)], startPoint: .top, endPoint: .bottom)
            LinearGradient(stops: [.init(color: .black.opacity(0.4), location: 0), .init(color: .clear, location: 0.55)],
                           startPoint: .leading, endPoint: .trailing)
        }
    }

    // MARK: - Metadata Badges

    private var metadataBadges: some View {
        DetailsControlFlow(spacing: 10, rowSpacing: 6) {
            if let year = details.year {
                Text(String(year))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
            }

            if let rating = details.score {
                HStack(spacing: 3) {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                    Text(String(format: "%.1f", Double(rating) / 10.0))
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.yellow.opacity(0.18), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.yellow.opacity(0.3), lineWidth: 0.5))
            }

            if let contentRating = details.contentRating, !contentRating.isEmpty {
                Text(contentRating)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.4), lineWidth: 1)
                    )
            }

            Text(MediaTypeDisplay.name(for: details.type))
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))

            if let status = details.showStatus {
                let ongoing = status.caseInsensitiveCompare("Ongoing") == .orderedSame
                Text(ongoing ? "Ongoing" : "Completed")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(ongoing ? Color.green : .white.opacity(0.85))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background((ongoing ? Color.green : Color.white).opacity(0.15), in: Capsule())
                    .accessibilityLabel(ongoing ? "Currently airing" : "Finished airing")
            }

            if let duration = details.durationMinutes {
                Text(MediaTypeDisplay.duration(minutes: duration))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))
            }

            if !details.tags.isEmpty {
                Text(details.tags.prefix(2).joined(separator: ", "))
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }

            Text(details.provider)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(Color.white.opacity(0.12), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.5))
        }
    }

    private func nextAiringBadge(_ nextAiring: NextAiringDto) -> some View {
        let label = nextAiring.season.map { "S\($0) · E\(nextAiring.episode)" } ?? "Episode \(nextAiring.episode)"
        return HStack(spacing: 6) {
            Image(systemName: "calendar.badge.clock")
            Text("\(label) airs \(Text(nextAiring.date, style: .relative).monospacedDigit())")
            Text("·")
                .foregroundStyle(.white.opacity(0.4))
            Text(nextAiring.date, format: .dateTime.weekday(.abbreviated).month().day().hour().minute())
                .foregroundStyle(.white.opacity(0.7))
        }
        .font(.callout.weight(.medium))
        .foregroundStyle(.white)
        .help("Next episode air date from the provider")
    }

    // MARK: - Action Bar

    private var actionBar: some View {
        let currentWatchType = cachedWatchType

        return DetailsControlFlow {
            // Signature Apple TV Primary Play Pill (Solid white capsule with black text)
            Button {
                play()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                    Text(playButtonTitle)
                }
            }
            .buttonStyle(HeroPillButtonStyle(prominent: true))
            .help(playButtonTitle)

            // Watch Status Capsule (Frosted Translucent)
            Menu {
                ForEach(WatchType.allCases) { type in
                    Button {
                        LibraryStore.shared.perform { try LibraryStore.shared.upsertLibraryEntry(details: details, watchType: type) }
                    } label: {
                        Label(type.label, systemImage: type.symbolName)
                    }
                }

                if currentWatchType != nil {
                    Divider()
                    Button(role: .destructive) {
                        LibraryStore.shared.perform { try LibraryStore.shared.removeFromLibrary(details: details) }
                    } label: {
                        Label("Remove from Library", systemImage: "trash")
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: currentWatchType?.symbolName ?? "plus")
                    Text(currentWatchType?.label ?? "Add to Library")
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            // The label draws its own chevron; the button style draws the pill.
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(HeroPillButtonStyle())
            .fixedSize()
            .help("Set watch status")

            // Download Capsule
            if details.isSeries {
                let seasonEpisodes = episodes(forSeason: selectedSeason)
                let activeCountInSeason = seasonEpisodes.filter { ep in
                    DownloadService.shared.activeItem(forProvider: details.provider, episodeData: ep.data) != nil
                }.count

                Menu {
                    ForEach(availableSeasons, id: \.self) { season in
                        let episodesInSeason = episodes(forSeason: season)
                        let seasonActive = episodesInSeason.contains { ep in
                            DownloadService.shared.activeItem(forProvider: details.provider, episodeData: ep.data) != nil
                        }
                        if seasonActive {
                            Button("Cancel \(details.seasonTitle(season)) Downloads") {
                                // Active items only: finished downloads in
                                // the season keep their files.
                                for ep in episodesInSeason {
                                    if let item = DownloadService.shared.activeItem(forProvider: details.provider, episodeData: ep.data) {
                                        DownloadService.shared.cancel(item)
                                    }
                                }
                            }
                        } else {
                            Button("Download \(details.seasonTitle(season))") {
                                downloadSeason(season: season)
                            }
                            Button("Download \(details.seasonTitle(season)) from…") {
                                seasonSourcePicker = season
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if activeCountInSeason > 0 {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .controlSize(.small)
                            Text("Downloading Season (\(activeCountInSeason)/\(seasonEpisodes.count))")
                        } else {
                            Image(systemName: "arrow.down.circle")
                            Text("Download Season")
                        }
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(HeroPillButtonStyle())
                .fixedSize()
                .help("Download or cancel a full season — right-click to choose a source")
                .contextMenu {
                    Button("Download \(details.seasonTitle(selectedSeason)) from…") {
                        seasonSourcePicker = selectedSeason
                    }
                }
                .popover(
                    isPresented: Binding(
                        get: { seasonSourcePicker != nil },
                        set: { if !$0 { seasonSourcePicker = nil } },
                    ),
                    arrowEdge: .bottom,
                ) {
                    if let season = seasonSourcePicker {
                        seasonSourcePickerContent(season: season)
                    }
                }
                .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.75), value: activeCountInSeason)
            } else if let movieData = details.movieData,
                      // A broadcast has no end to download to; an old recording stays reachable.
                      PlaybackKind.catalogue(details.type) != .live
                          || DownloadService.shared.shownRecord(provider: details.provider, episodeData: movieData) != nil {
                movieDownloadCapsule(movieData: movieData)
            }

            if let trailer = details.trailers?.first {
                Button {
                    Task { await appState.player.playTrailer(trailer, for: details) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "film")
                        Text("Trailer")
                    }
                }
                .buttonStyle(HeroPillButtonStyle())
                .help("Play the trailer")
            }

        }
        .padding(.top, 2)
    }

    private var playButtonTitle: String {
        // Short numbered label only; an episode *name* (which can be a full
        // video title) does not belong in the primary button.
        if details.isSeries {
            guard let pick = nextPick else { return "Play" }
            let verb = pick.resumeAt != nil ? "Resume" : "Play"
            guard let number = pick.episode.episode else { return verb }
            if let season = pick.episode.season {
                return "\(verb) S\(season) · E\(number)"
            }
            return "\(verb) E\(number)"
        }
        if let resume = resumableMovie {
            if resume.totalDurationSeconds > 0 {
                return "Resume · " + WatchProgressPolicy.remainingLabel(resume.totalDurationSeconds - resume.progressSeconds)
            }
            return "Resume"
        }
        return "Play"
    }

    /// The film's saved state while it is worth resuming.
    private var resumableMovie: SourceState? {
        guard let resume = cachedResume, resume.progressSeconds > WatchProgressPolicy.minimumResumeSeconds,
              !WatchProgressPolicy.isWatched(position: resume.progressSeconds, duration: resume.totalDurationSeconds) else { return nil }
        return resume
    }

    /// Where a downloaded copy starts: the saved position, unless the user
    /// always starts over. `episode` is nil for a film.
    private func localResumePosition(for episode: EpisodeDto?) -> Double? {
        guard UserPreferences.shared.resumeBehavior != .alwaysStartOver else { return nil }
        guard let episode else { return resumableMovie?.progressSeconds }
        return cachedProgress[episode.data].flatMap { $0.isResumable ? $0.positionSeconds : nil }
    }

    // MARK: - Synopsis Section (Canvas)

    @ViewBuilder
    private var synopsisSection: some View {
        let cleanPlot = HTMLStringSanitizer.sanitize(details.plot)
        if !cleanPlot.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(cleanPlot)
                    .font(.body)
                    .lineSpacing(4)
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .lineLimit(isPlotExpanded ? nil : 4)
                    .textSelection(.enabled)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { plotShownHeight = $0 }
                    .background(alignment: .topLeading) {
                        // Unclamped twin, measured only.
                        Text(cleanPlot)
                            .font(.body)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden()
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { plotFullHeight = $0 }
                            .accessibilityHidden(true)
                    }

                if isPlotExpanded || plotFullHeight > plotShownHeight + 1 {
                    Button(isPlotExpanded ? "Less" : "More") {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            isPlotExpanded.toggle()
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel(isPlotExpanded ? "Show less of the synopsis" : "Show the full synopsis")
                }
            }
            .frame(maxWidth: 860, alignment: .leading)
            .padding(.horizontal, 36)
            .padding(.top, 24)
        }
    }

    // MARK: - Personal rating & note

    /// Where the title's rating and note live: its primary source when merged.
    private var titleEntry: SourceState? { cachedSources.first ?? cachedResume }

    private var personalSection: some View {
        let rating = titleEntry?.userRating ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                HStack(spacing: 2) {
                    ForEach(1...5, id: \.self) { star in
                        Button {
                            LibraryStore.shared.perform { try LibraryStore.shared.setUserRating(details: details, rating: star == rating ? 0 : star) }
                        } label: {
                            Image(systemName: star <= rating ? "star.fill" : "star")
                                .foregroundStyle(star <= rating ? Color.yellow : Color.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(star == rating ? "Clear rating" : "Rate \(star) of 5")
                        .accessibilityLabel("\(star) star\(star == 1 ? "" : "s")")
                        .accessibilityAddTraits(star <= rating ? .isSelected : [])
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Your rating")

                TextField("Add a private note…", text: $noteDraft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .focused($noteFocused)
                    .onSubmit(saveNote)
                    .onChange(of: noteFocused) { _, focused in if !focused { saveNote() } }
                    // A quit or a crash can't take more than the last second of typing.
                    .task(id: noteDraft) {
                        guard noteFocused else { return }
                        try? await Task.sleep(for: .seconds(1))
                        if !Task.isCancelled, noteFocused { saveNote() }
                    }
                    .frame(maxWidth: 520)

                Spacer()

                Button {
                    windowSession.searchQuery = details.name
                    windowSession.navigateTo(.search)
                    windowSession.commitSearch()
                } label: {
                    Label("Find on Other Providers", systemImage: "magnifyingglass")
                }
                .buttonStyle(.borderless)
                .help("Search every installed provider for “\(details.name)”")
            }
            if cachedSources.count > 1 {
                sourcesRow
            }
        }
        .frame(maxWidth: 1100, alignment: .leading)
        .padding(.horizontal, 36)
        .padding(.top, 16)
        .onDisappear(perform: saveNote)
    }

    /// The title's sources (ADR-0020): open another one, or separate a merged one again.
    private var sourcesRow: some View {
        HStack(spacing: 8) {
            Text("Sources").font(.callout).foregroundStyle(.secondary)
            ForEach(cachedSources) { source in
                sourceControl(source, isCurrent: source.id == cachedItemID)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sources of this title")
    }

    @ViewBuilder
    private func sourceControl(_ source: SourceState, isCurrent: Bool) -> some View {
        let label = Text(source.providerName).font(.callout.weight(isCurrent ? .semibold : .regular))
        if isCurrent, !source.isMergedSecondary {
            // The title's primary, viewed now: nothing to open or separate.
            label.help("You are viewing this source")
        } else {
            Menu {
                if !isCurrent {
                    Button("Open This Source") {
                        windowSession.openLibraryItem(id: source.id, provider: source.providerName,
                                                      providerID: source.providerID, url: source.providerURL)
                    }
                }
                if source.isMergedSecondary {
                    Button("Separate from This Title") {
                        LibraryStore.shared.perform { try LibraryStore.shared.separateSource(itemID: source.id) }
                    }
                }
            } label: {
                label
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(isCurrent ? "You are viewing this source" : "Open or separate this source")
        }
    }

    private func saveNote() {
        let store = LibraryStore.shared
        guard let noteOwner, store.owns(noteOwner) else { return }
        store.perform {
            // Read now: the note may have changed in another window or through MCP.
            var entry = try store.titleSources(details: details).first
            if entry == nil { entry = try store.resumeItem(for: details) }
            let stored = entry?.userNote ?? ""
            let typed = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            let note = Self.noteToSave(draft: noteDraft, loaded: noteLoadedText, stored: stored)
            if let note { try store.setUserNote(details: details, note: note) }
            noteLoadedText = note ?? stored
            // Left alone while it says the same, or a pause in typing would
            // take away the space just typed.
            if noteLoadedText != typed { noteDraft = noteLoadedText }
        }
    }

    /// The note to keep, or nil when nothing was typed here. `loaded` is the
    /// note the draft started from; `stored`, the saved one, can have changed
    /// since. Then both are kept.
    nonisolated static func noteToSave(draft: String, loaded: String, stored: String) -> String? {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed != loaded.trimmingCharacters(in: .whitespacesAndNewlines),
              typed != stored.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let note: String
        if stored == loaded || stored.isEmpty {
            note = typed
        } else if !loaded.isEmpty, stored.hasPrefix(loaded) {
            note = typed + stored.dropFirst(loaded.count)
        } else {
            note = stored + "\n\n" + typed
        }
        let kept = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return kept == stored ? nil : kept
    }

    // MARK: - Cast & Crew Section (Canvas)

    private var castSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Cast & Crew")
                .font(.title3.weight(.semibold))

            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(details.actors, id: \.self) { actor in
                        CastCard(actor: actor)
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, 36)
        .padding(.top, 24)
    }

    // MARK: - Episodes Section

    private var episodeSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Divider()
                .padding(.top, 8)

            HStack(spacing: 12) {
                Text("Episodes")
                    .font(.title3.weight(.semibold))

                Spacer()

                if details.isAnime {
                    Picker("Audio", selection: $preferDub) {
                        Text("Subbed").tag(false)
                        Text("Dubbed").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 140)
                    .help("Prefer subbed or dubbed episodes")
                }

                if availableSeasons.count > 1 {
                    Picker("Season", selection: $selectedSeason) {
                        ForEach(availableSeasons, id: \.self) { season in
                            Text(details.seasonTitle(season)).tag(season)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(minWidth: 140, maxWidth: 260)
                    .fixedSize()
                }

                seasonWatchMenu
            }

            // Lazy: providers can return hundreds of episodes per season.
            // Worked out once for the list, not once per row: each answer
            // sorts every episode of the show.
            let upNext = nextPick?.episode
            LazyVStack(spacing: 10) {
                ForEach(Array(episodesForSelectedSeason().enumerated()), id: \.element.id) { index, episode in
                    EpisodeRow(
                        episode: episode,
                        provider: details.provider,
                        title: details,
                        indexLabel: "Episode \(episode.episode ?? index + 1)",
                        progress: cachedProgress[episode.data],
                        isUpNext: upNext == episode,
                        onPlay: {
                            playEpisodeFromRow(episode)
                        },
                        onSetWatched: { watched in
                            LibraryStore.shared.perform { try LibraryStore.shared.setEpisodesWatched(details: details, episodes: [episode], watched: watched) }
                        },
                        onMarkPreviousWatched: {
                            LibraryStore.shared.perform { try LibraryStore.shared.markPreviousWatched(details: details, orderedEpisodes: playbackSequence.peers(of: episode), upTo: episode) }
                        },
                        onPlayLocal: { localURL in
                            Task {
                                await appState.player.play(
                                    details: details,
                                    episode: episode,
                                    resumeAt: localResumePosition(for: episode),
                                    preferences: UserPreferences.shared,
                                    localMediaURL: localURL,
                                )
                            }
                        },
                        onDownload: {
                            enqueueEpisodeDownload(episode)
                        },
                        providerID: details.providerId,
                        onDownloadFrom: { source in
                            enqueueEpisodeDownload(episode, source: source)
                        },
                    )
                }
            }
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func movieDownloadCapsule(movieData: String) -> some View {
        let queueItem = DownloadService.shared.queueItem(forProvider: details.provider, episodeData: movieData)
        let completedRecord = DownloadService.shared.shownRecord(provider: details.provider, episodeData: movieData)
        let control = EpisodeRow.DownloadControl.of(state: queueItem?.state, hasFile: completedRecord != nil)

        if control == .finishing {
            // The file is moved into place: nothing to cancel any more.
            Button {} label: {
                HStack(spacing: 6) {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                    Text("Finishing…")
                }
            }
            .buttonStyle(HeroPillButtonStyle())
            .disabled(true)
        } else if control == .busy, let item = queueItem {
            Button {
                DownloadService.shared.cancel(item)
            } label: {
                HStack(spacing: 6) {
                    if item.state == .downloading {
                        ProgressView(value: item.progress)
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                        Text("Downloading \(item.progressLabel)")
                    } else if item.state == .resolving {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                        Text("Preparing…")
                    } else if item.state == .paused {
                        Image(systemName: "pause.circle.fill")
                        Text("Paused")
                    } else {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                        Text("Queued")
                    }
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .buttonStyle(HeroPillButtonStyle())
            .help(item.state == .paused ? "Paused — click to cancel the download" : "Cancel download")
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.75), value: item.state)
        } else if control == .saved, let completed = completedRecord {
            Menu {
                Button("Play Local File") {
                    Task {
                        await appState.player.play(
                            details: details,
                            episode: nil,
                            resumeAt: localResumePosition(for: nil),
                            preferences: UserPreferences.shared,
                            localMediaURL: completed.destinationURL,
                        )
                    }
                }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([completed.destinationURL])
                }
                Divider()
                Button("Delete Download", role: .destructive) {
                    DownloadService.shared.deleteCompleted(
                        recordID: completed.id,
                        provider: completed.provider,
                        destinationURL: completed.destinationURL,
                    )
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text("Downloaded")
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(HeroPillButtonStyle())
            .fixedSize()
            .help("Downloaded — click for actions")
        } else {
            Button {
                withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.75)) {
                    downloadMovie()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle")
                    Text("Download")
                }
            }
            .buttonStyle(HeroPillButtonStyle())
            .help("Download this movie — right-click to choose a source")
            .contextMenu {
                Button("Download from…") { showMovieSourcePicker = true }
            }
            .popover(isPresented: $showMovieSourcePicker, arrowEdge: .bottom) {
                DownloadSourcePicker(
                    title: "Download from",
                    footnote: nil,
                    provider: details.provider,
                    providerID: details.providerId,
                    episodeData: movieData,
                ) { source in
                    downloadMovie(source: source)
                }
            }
        }
    }

    /// "8 of 12 watched" + bulk marking for the visible season.
    private var seasonWatchMenu: some View {
        let seasonEpisodes = episodesForSelectedSeason()
        let watchedCount = seasonEpisodes.filter { cachedProgress[$0.data]?.watched == true }.count
        let allWatched = !seasonEpisodes.isEmpty && watchedCount == seasonEpisodes.count
        return Menu {
            Button(allWatched ? "Mark Season as Unwatched" : "Mark Season as Watched") {
                LibraryStore.shared.perform { try LibraryStore.shared.setEpisodesWatched(details: details, episodes: seasonEpisodes, watched: !allWatched) }
            }
            Button("Mark All Episodes as Watched") {
                LibraryStore.shared.perform { try LibraryStore.shared.setEpisodesWatched(details: details, episodes: playbackSequence.episodes, watched: true) }
            }
            Divider()
            Button("Clear Watch History", role: .destructive) {
                LibraryStore.shared.perform { try LibraryStore.shared.clearWatchHistory(details: details) }
            }
            .disabled(cachedProgress.isEmpty)
        } label: {
            Label("\(watchedCount)/\(seasonEpisodes.count) watched", systemImage: allWatched ? "checkmark.circle.fill" : "checkmark.circle")
                .font(.callout.monospacedDigit())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Watched episodes in this season")
    }

    /// The numbered seasons, then 0 for the specials and extras beside them.
    private var availableSeasons: [Int] {
        let seasons = Set(details.episodes.compactMap(\.season)).filter { $0 > 0 }
        guard !seasons.isEmpty else { return [1] }
        let hasSpecials = details.episodes.contains { ($0.season ?? 0) <= 0 }
        return seasons.sorted() + (hasSpecials ? [0] : [])
    }

    private func episodesForSelectedSeason() -> [EpisodeDto] {
        episodes(forSeason: selectedSeason)
    }

    /// The episodes shown for a season — also what "Download Season"
    /// queues: season-less shows fall back to every episode, and anime
    /// follows the Sub/Dub preference instead of downloading both.
    private func episodes(forSeason season: Int) -> [EpisodeDto] {
        var forSeason = details.episodes.filter { season == 0 ? ($0.season ?? 0) <= 0 : $0.season == season }
        if forSeason.isEmpty {
            forSeason = details.episodes
        }

        if details.isAnime {
            let filtered = forSeason.filter { $0.audio == edition }
            if !filtered.isEmpty {
                forSeason = filtered
            }
        }

        // Unnumbered specials follow the numbered ones, as in playback.
        let unnumbered = season == 0 ? Int.max : 0
        return forSeason.enumerated().sorted { lhs, rhs in
            (lhs.element.episode ?? unnumbered, lhs.offset) < (rhs.element.episode ?? unnumbered, rhs.offset)
        }.map(\.element)
    }
}

// MARK: - Hero Title

/// Keep a readable title and a stable title slot while optional logo artwork
/// loads. Request identity includes credentials, and late completions cannot
/// replace the title of a different item.
///
/// While a logo is loading the text is held back (it keeps its slot) so it
/// never flashes and is then swapped for the logo; it appears when there is
/// no logo, the logo fails, or it is slower than `patience`. A logo that
/// arrives after that still replaces the text: the text used to stay for the
/// whole visit, so a logo that took a little longer on a first open only
/// showed once the page was opened again.
enum HeroTitlePresentation: Equatable {
    case logo
    /// The text's slot, empty while the logo may still come.
    case waiting
    case text

    static func of(hasLogoRequest: Bool, logoLoaded: Bool, logoFailed: Bool, patienceOver: Bool) -> Self {
        guard hasLogoRequest else { return .text }
        if logoLoaded { return .logo }
        return logoFailed || patienceOver ? .text : .waiting
    }
}

struct HeroTitle: View {
    let title: TitleLogos.Title
    /// The provider's logo; TMDB's stands in when there is none or it fails
    /// (`TitleLogos`).
    let logoURL: String?
    var headers: [String: String]? = nil
    /// Keeps a logo's full height for a text title too, so a page doesn't
    /// move when the logo arrives.
    var keepsHeight = true
    /// The most room a logo takes; a text title is as high at most.
    var logoSize = CGSize(width: 380, height: 100)
    /// Right-clicking the logo offers to save it to the Gallery, for this
    /// title. nil leaves the logo without a menu of its own.
    var savesLogoOf: DetailsDto? = nil
    @State private var loader = ArtworkLoader()
    /// The logo failed or is taking too long; the text is shown instead.
    @State private var fellBack = false
    /// TMDB's logo, once the provider's has failed or it was looked up.
    @State private var standIn: (source: Source, request: ArtworkRequest)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let patience: Duration = .seconds(2.5)

    var body: some View {
        let own = TitleLogos.request(logoURL, headers: headers)
        let source = Source(id: title.id, own: own)
        let request = (standIn?.source == source ? standIn?.request : nil) ?? own ?? TitleLogos.shared.found(for: title)
        let phase = loader.phase(for: request)
        let failed: Bool = if case .failure = phase { true } else { false }
        let presentation = HeroTitlePresentation.of(hasLogoRequest: request != nil, logoLoaded: phase.asset != nil,
                                                    logoFailed: failed, patienceOver: fellBack)
        let asset = presentation == .logo ? phase.asset : nil
        let waitingForLogo = presentation == .waiting
        ZStack(alignment: .bottomLeading) {
            if let asset {
                logo(asset, request: request)
                    .frame(maxWidth: logoSize.width, maxHeight: logoSize.height, alignment: .bottomLeading)
                    .transition(.opacity)
            } else {
                Text(title.name)
                    .font(.largeTitle.bold())
                    .foregroundStyle(.white)
                    .lineLimit(3)
                    .opacity(waitingForLogo ? 0 : 1)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, minHeight: keepsHeight ? logoSize.height : nil, maxHeight: logoSize.height, alignment: .bottomLeading)
        .fixedSize(horizontal: false, vertical: !keepsHeight)
        .shadow(color: .black.opacity(0.6), radius: 8, y: 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title.name)
        .accessibilityAddTraits(.isHeader)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: asset != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: waitingForLogo)
        .task(id: source) { await load(source) }
        .task(id: source) {
            try? await Task.sleep(for: Self.patience)
            if !Task.isCancelled { fellBack = true }
        }
        .onChange(of: ArtworkRetry.shared.generation) {
            if failed { Task { await loader.load(request, urgent: true) } }
        }
    }

    @ViewBuilder
    private func logo(_ asset: ArtworkAsset, request: ArtworkRequest?) -> some View {
        let image = Image(nsImage: asset.image).resizable().scaledToFit()
        if let savesLogoOf, let request {
            image
                .contentShape(Rectangle())
                .contextMenu { SaveArtworkToGalleryButton(artwork: .logo, request: request, details: savesLogoOf) }
        } else {
            image
        }
    }

    /// What this title's logo is loaded for.
    private struct Source: Equatable {
        let id: String
        let own: ArtworkRequest?
    }

    private func load(_ source: Source) async {
        fellBack = false
        let first = source.own ?? TitleLogos.shared.found(for: title)
        await loader.load(first, urgent: true)
        guard !Task.isCancelled, loader.phase(for: first).asset == nil else { return }
        // The name stays as text until the other logo is there.
        fellBack = true
        guard let found = await TitleLogos.shared.find(for: title), found != first, !Task.isCancelled else { return }
        standIn = (source, found)
        await loader.load(found, urgent: true)
    }
}

// MARK: - Hero pill

/// The hero's action capsules: one prominent white Play pill, the rest
/// translucent. Hover and press feedback match the rest of the app, and
/// the press never animates scale under Reduce Motion.
struct HeroPillButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        HeroPill(configuration: configuration, prominent: prominent)
    }

    private struct HeroPill: View {
        let configuration: ButtonStyleConfiguration
        let prominent: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                // The pill sits on dark artwork: a progress ring in it too.
                .environment(\.colorScheme, prominent ? .light : .dark)
                .font(.body.weight(prominent ? .bold : .medium))
                .foregroundStyle(prominent ? Color.black : Color.white)
                .padding(.horizontal, prominent ? 22 : 14)
                .padding(.vertical, 9)
                .background {
                    Capsule().fill(prominent
                        ? Color.white.opacity(hovering ? 0.86 : 1)
                        : Color.white.opacity(hovering ? 0.24 : 0.15))
                }
                .overlay {
                    if !prominent {
                        Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 1)
                    }
                }
                .shadow(color: .black.opacity(prominent ? 0.3 : 0), radius: 6, y: 2)
                .contentShape(Capsule())
                .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

private extension String {
    var nonEmpty: String? { trimmingCharacters(in: .whitespaces).isEmpty ? nil : self }
}
