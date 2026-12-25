import SwiftUI

// MARK: - A suggested title in the app's own terms

extension RecommendationTitle {
    /// Where its page opens: the title's first playable source.
    var coordinate: DetailCoordinate? {
        guard let source = sources.first else { return nil }
        guard origin == .homepage else {
            return .libraryItem(id: id, provider: source.providerName, providerID: source.providerID, url: source.url)
        }
        return .result(SearchResultDto(name: name, url: source.url, provider: source.providerName, providerId: source.providerID,
                                       type: mediaType, posterUrl: posterURL, quality: nil, score: score, language: nil,
                                       episodes: nil, year: year, isMovie: isFilm, posterHeaders: posterHeaders))
    }

    /// What library actions need. No plot, genres or cast, so a stored fact
    /// is never mistaken for what the provider says now.
    var detailsPreview: DetailsDto {
        let source = sources.first
        return DetailsDto(
            provider: source?.providerName ?? "", providerId: source?.providerID, url: source?.url ?? "", name: name,
            type: mediaType, posterUrl: posterURL.flatMap { CustomPosterReference.id(from: $0) == nil ? $0 : nil },
            backgroundPosterUrl: nil, logoUrl: nil, plot: nil, year: year, durationMinutes: nil, score: nil, tags: [],
            actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: nil, posterHeaders: posterHeaders
        )
    }

    /// "Resume S1 · E4", "Resume" or "Play": what playing it now does.
    var playLabel: String {
        guard hasResumePoint else { return "Play" }
        return positionLabel.map { "Resume \($0)" } ?? "Resume"
    }
}

@MainActor
func openSuggestion(_ title: RecommendationTitle, in session: WindowSession) {
    switch title.coordinate {
    case .result(let result): session.openDetails(result)
    case .libraryItem(let id, let provider, let providerID, let url):
        session.openLibraryItem(id: id, provider: provider, providerID: providerID, url: url)
    case nil: break
    }
}

/// The menu of a suggested title: the library's own actions, and a way to
/// say it isn't wanted here.
struct SuggestionMenu: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var windowSession
    let title: RecommendationTitle
    var offersPlay = true

    var body: some View {
        if offersPlay {
            Button {
                LibraryStore.shared.playSuggestion(title, appState: appState)
            } label: {
                Label(title.playLabel, systemImage: "play.fill")
            }
        }
        Button {
            openSuggestion(title, in: windowSession)
        } label: {
            Label("More Info", systemImage: "info.circle")
        }
        Divider()
        WatchStatusMenu(current: title.status) { type in
            LibraryStore.shared.perform { try LibraryStore.shared.upsertLibraryEntry(details: title.detailsPreview, watchType: type) }
        }
        Button(title.isFavorite ? "Remove from Favorites" : "Add to Favorites") {
            LibraryStore.shared.perform { try LibraryStore.shared.toggleFavorite(details: title.detailsPreview) }
        }
        AddToPageMenu(details: title.detailsPreview)
        Divider()
        Button {
            Self.dismiss(title, appState: appState)
        } label: {
            Label("Not Interested", systemImage: "hand.thumbsdown")
        }
    }

    static func dismiss(_ title: RecommendationTitle, appState: AppState, service: RecommendationService = .shared) {
        guard LibraryStore.shared.perform({ try service.dismiss(title) }) else { return }
        appState.presentNotice("\(title.name) won't be suggested again.") {
            LibraryStore.shared.perform { try service.allow(title) }
        }
    }
}

// MARK: - Rows

/// One row of suggestions: the same posters as the rest of Home, with the
/// reason under each where the row's name doesn't already give it.
struct HomeSuggestionRow: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var windowSession
    let row: HomeRow
    var onShown: (String) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(row.kind.title)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .lineLimit(1)
                .padding(.horizontal, HomeHero.margin)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(row.picks) { pick in
                        Button { openSuggestion(pick.title, in: windowSession) } label: { card(pick) }
                            .buttonStyle(.plain)
                            .contextMenu { SuggestionMenu(title: pick.title) }
                            .onAppear { onShown(pick.id) }
                    }
                }
                .padding(.horizontal, HomeHero.margin)
                .padding(.vertical, 6)
            }
            .scrollIndicators(.hidden)
        }
    }

    private func card(_ pick: HomePick) -> some View {
        PosterCard(title: pick.title.name, subtitle: Self.subtitle(pick, in: row.kind),
                   posterURL: pick.title.posterURL ?? pick.title.backdropURL,
                   progressFraction: pick.title.hasResumePoint ? pick.title.progress : nil,
                   posterHeaders: pick.title.posterHeaders,
                   highlightBadge: pick.title.newEpisodes > 0 ? "\(pick.title.newEpisodes) NEW" : nil,
                   layout: .shelf(posterWidth: 168),
                   onRest: { if let coordinate = pick.title.coordinate { await appState.prefetchDetails(for: coordinate) } })
    }

    /// The reason, unless the row says it for all of them: then what the title is.
    static func subtitle(_ pick: HomePick, in kind: HomeRow.Kind, now: Date = Date()) -> String {
        let about = pick.facts.filter { !$0.isEmpty }.prefix(2).joined(separator: " · ")
        switch (kind, pick.reason) {
        case (.topPicks, let reason?), (.savedLongAgo, let reason?), (.pickUpAgain, let reason?): return reason.text(now: now)
        default: return about
        }
    }
}

// MARK: - Hero

@Observable
@MainActor
final class HomePageSize {
    /// Starts at a new window's.
    var size: CGSize

    init(_ size: CGSize = CGSize(width: 1060, height: 800)) { self.size = size }
}

/// Home's opening picture: up to five suggestions, one at a time. The artwork
/// runs edge to edge, up behind the toolbar, and fades into the page below
/// it. It turns by itself once through, and never while it is pointed at, in
/// the background or with Reduce Motion.
struct HomeHero: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var windowSession
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.appearsActive) private var appearsActive
    let picks: [HomePick]
    let page: HomePageSize
    var onShown: (String) -> Void = { _ in }

    @State private var selectedID: String?
    @State private var hovering = false
    @State private var onScreen = true
    /// Turns made without being asked; one time round is enough.
    @State private var turns = 0

    static let interval: Duration = .seconds(9)
    /// The shape of almost every backdrop: the hero takes it, so the whole
    /// picture shows.
    static let artworkRatio: CGFloat = 16 / 9
    /// Room for the title, the plot and the buttons under the toolbar.
    static let minimumHeight: CGFloat = 400
    /// What always stays visible of the page below: the next row's name and
    /// the top of its posters.
    static let peek: CGFloat = 130
    /// The height over which the artwork fades into the page.
    static let fade: CGFloat = 84
    /// The margin of the hero's text and of every row on Home. The arrows
    /// stand in the middle of it, with as much room to the page's edge as to
    /// the text.
    static let margin: CGFloat = 40
    static let logoSize = CGSize(width: 300, height: 76)

    /// As wide as the page, as tall as the artwork's own shape makes it, and
    /// never so tall that the page below is out of sight.
    static func size(in page: CGSize) -> CGSize {
        let height = min(page.width / artworkRatio, page.height - peek)
        return CGSize(width: page.width, height: max(minimumHeight, height).rounded())
    }

    /// Only its height sizes the hero, which takes whatever width it is
    /// given: a scroll view is as wide as its content, so a hero as wide as
    /// the scroll view was last would widen it by the scroll bar each time.
    private var size: CGSize { Self.size(in: page.size) }
    private var index: Int { selectedID.flatMap { id in picks.firstIndex { $0.id == id } } ?? 0 }
    private var turnsByItself: Bool {
        picks.count > 1 && turns < picks.count && appearsActive && onScreen && !hovering && !reduceMotion && !voiceOver
    }

    var body: some View {
        if picks.indices.contains(index) {
            let pick = picks[index]
            ZStack(alignment: .bottomLeading) {
                ZStack {
                    HeroBackdrop(title: pick.title, size: size)
                        .id(pick.id)
                        .transition(.opacity)
                    shade
                }
                .mask { if colorScheme == .dark { Self.fadeOut } else { Color.black } }
                content(pick)
                    .id("content-\(pick.id)")
                    .transition(.opacity)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: size.height)
            .overlay(alignment: .bottom) { if picks.count > 1 { dots.padding(.bottom, 6) } }
            .overlay(alignment: .leading) { if picks.count > 1 { arrow("chevron.compact.left", label: "Previous suggestion") { turn(to: index - 1) } } }
            .overlay(alignment: .trailing) { if picks.count > 1 { arrow("chevron.compact.right", label: "Next suggestion") { turn(to: index + 1) } } }
            .contentShape(.rect)
            // Anywhere but on a control, which takes its own clicks.
            .onTapGesture { openSuggestion(pick.title, in: windowSession) }
            .contextMenu { SuggestionMenu(title: pick.title) }
            .onHover { hovering = $0 }
            .onScrollVisibilityChange(threshold: 0.4) { onScreen = $0 }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Suggested for you")
            .task(id: pick.id) {
                onShown(pick.id)
                await prefetchNext()
            }
            .task(id: Turn(id: pick.id, running: turnsByItself)) {
                guard turnsByItself else { return }
                do { try await Task.sleep(for: Self.interval) } catch { return }
                turns += 1
                select(index + 1)
            }
        }
    }

    private struct Turn: Equatable {
        let id: String
        let running: Bool
    }

    private func select(_ position: Int) {
        guard !picks.isEmpty else { return }
        let next = (position % picks.count + picks.count) % picks.count
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.45)) { selectedID = picks[next].id }
    }

    private func turn(to position: Int) {
        // The user turns the pages now.
        turns = picks.count
        select(position)
    }

    private func prefetchNext() async {
        guard picks.count > 1 else { return }
        let next = picks[(index + 1) % picks.count].title
        let backdrop = ArtworkRequest(url: next.backdropURL ?? next.posterURL, headers: next.posterHeaders, rendition: .full)
        await ImageCache.shared.prefetch([backdrop].compactMap { $0 })
        var logo = TitleLogos.request(next.logoURL, headers: next.posterHeaders)
        if logo == nil { logo = await TitleLogos.shared.find(for: next.logoTitle) }
        await ImageCache.shared.prefetch([logo].compactMap { $0 })
    }

    /// The bottom edge dissolves into the page, in dark appearance
    /// (`ArtworkHero`).
    static var fadeOut: some View {
        VStack(spacing: 0) {
            Color.black
            LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black.opacity(0.75), location: 0.3),
                                   .init(color: .black.opacity(0.25), location: 0.7), .init(color: .clear, location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: fade)
        }
    }

    /// White text stays readable on any artwork, in light and dark
    /// appearance. In dark the top is dimmed a little for the toolbar.
    private var shade: some View {
        ZStack {
            if colorScheme == .dark {
                LinearGradient(colors: [.black.opacity(0.35), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 104)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
            LinearGradient(stops: [.init(color: .black.opacity(0.62), location: 0), .init(color: .black.opacity(0.3), location: 0.35),
                                   .init(color: .clear, location: 0.65)], startPoint: .leading, endPoint: .trailing)
            LinearGradient(stops: [.init(color: .clear, location: 0.4), .init(color: .black.opacity(0.5), location: 0.8)],
                           startPoint: .top, endPoint: .bottom)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func content(_ pick: HomePick) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HeroTitle(title: pick.title.logoTitle, logoURL: pick.title.logoURL, headers: pick.title.posterHeaders, keepsHeight: false,
                      logoSize: Self.logoSize)
                .accessibilityAction { openSuggestion(pick.title, in: windowSession) }
                .accessibilityHint("Opens the title's page")
            details(pick)
            if let plot = pick.title.plot, !plot.isEmpty {
                Text(plot)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(2)
                    .frame(maxWidth: 420, alignment: .leading)
            }
            HStack(spacing: 10) {
                Button {
                    LibraryStore.shared.playSuggestion(pick.title, appState: appState)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                        Text(pick.title.playLabel)
                    }
                    .frame(minWidth: 150)
                }
                .buttonStyle(HeroPillButtonStyle(prominent: true))
                .help("\(pick.title.playLabel) \(pick.title.name)")

                Menu {
                    SuggestionMenu(title: pick.title, offersPlay: false)
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(height: 16)
                        .accessibilityLabel("More")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(HeroPillButtonStyle())
                .fixedSize()
                .help("More")
            }
            .fixedSize()
            .padding(.top, 4)
        }
        // Leaves the artwork's own side clear, also of a lone poster.
        .frame(maxWidth: size.width * 0.6, alignment: .leading)
        .padding(.leading, Self.margin)
        // Clear of the dots below.
        .padding(.bottom, 40)
    }

    /// What the title is and why it is suggested, on one line; the reason
    /// gets its own when both don't fit.
    @ViewBuilder
    private func details(_ pick: HomePick) -> some View {
        Group {
            if let reason = pick.reason?.text(now: Date()) {
                let why = Text(reason).fontWeight(.semibold).foregroundStyle(.white).lineLimit(1)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        facts(pick)
                        Text("·")
                        why
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        facts(pick)
                        why
                    }
                }
            } else {
                facts(pick)
            }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.white.opacity(0.85))
        .shadow(color: .black.opacity(0.4), radius: 3)
    }

    private func facts(_ pick: HomePick) -> some View {
        HStack(spacing: 8) {
            Text(pick.facts.joined(separator: " · "))
                .lineLimit(1)
            if let score = pick.title.score {
                HStack(spacing: 3) {
                    Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                    Text(String(format: "%.1f", Double(score) / 10)).monospacedDigit()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Rated \(String(format: "%.1f", Double(score) / 10)) of 10")
            }
        }
    }

    private var dots: some View {
        // No gaps: a click between two dots must not open the title.
        HStack(spacing: 0) {
            ForEach(Array(picks.enumerated()), id: \.element.id) { position, pick in
                Button { turn(to: position) } label: {
                    Circle()
                        .fill(.white.opacity(position == index ? 1 : 0.45))
                        .frame(width: 7, height: 7)
                        .shadow(color: .black.opacity(0.4), radius: 2)
                        .padding(7.5)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(pick.title.name)
                .accessibilityLabel(pick.title.name)
                .accessibilityAddTraits(position == index ? .isSelected : [])
            }
        }
    }

    /// In the page's margin, half way up, clear of the text.
    private func arrow(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(.white.opacity(hovering ? 0.95 : 0.6))
                .shadow(color: .black.opacity(0.5), radius: 3)
                .frame(width: Self.margin, height: 64)
                .contentShape(.rect)
        }
        .buttonStyle(PressFeedbackButtonStyle())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// The hero's place on Home. The hero comes in once, with its picture: shown
/// as soon as its titles were known, it was an empty page, then white text on
/// nothing, then the artwork, all within a second of opening the app.
struct HomeHeroSlot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let picks: [HomePick]
    let page: HomePageSize
    let onShown: (String) -> Void
    @State private var isReady: Bool

    /// Coming back to Home, the picture is still in memory: the hero is there
    /// from the first frame.
    init(picks: [HomePick], page: HomePageSize, onShown: @escaping (String) -> Void = { _ in }) {
        self.picks = picks
        self.page = page
        self.onShown = onShown
        _isReady = State(initialValue: picks.first.map { Self.missing(for: $0.title, in: .shared).isEmpty } ?? false)
    }

    /// How long the first picture may keep the hero waiting. After that the
    /// hero shows on its dark surface, and the picture follows.
    static let patience: Duration = .seconds(2)

    var body: some View {
        ZStack {
            if isReady, !picks.isEmpty {
                HomeHero(picks: picks, page: page, onShown: onShown)
                    .transition(.opacity)
            } else {
                HomeHeroPlaceholder(page: page)
                    .transition(.opacity)
            }
        }
        .task(id: picks.first?.id) {
            guard !isReady, let first = picks.first else { return }
            await Self.prepare(first.title)
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) { isReady = true }
        }
    }

    /// What the hero opens with, its picture and the logo that is already
    /// known, as far as it isn't in memory, where its first frame finds it.
    static func missing(for title: RecommendationTitle, in cache: ImageCache) -> [ArtworkRequest] {
        func loaded(_ request: ArtworkRequest) -> Bool {
            cache.synchronousMemoryImage(for: request.url, headers: request.headers, rendition: request.rendition) != nil
        }
        let picture = ArtworkRequest(url: title.backdropURL ?? title.posterURL, headers: title.posterHeaders, rendition: .full)
        let logo = TitleLogos.request(title.logoURL, headers: title.posterHeaders) ?? TitleLogos.shared.found(for: title.logoTitle)
        return [picture, logo].compactMap { $0 }.filter { !loaded($0) }
    }

    /// Returns once nothing is `missing`, or what is can't be had, or
    /// `patience` ran out. The pictures go on loading then.
    static func prepare(_ title: RecommendationTitle, cache: ImageCache = .shared, patience: Duration = HomeHeroSlot.patience) async {
        let artwork = missing(for: title, in: cache)
        guard !artwork.isEmpty else { return }
        let (finished, signal) = AsyncStream.makeStream(of: Void.self)
        Task {
            await withTaskGroup(of: Void.self) { group in
                for request in artwork {
                    group.addTask { _ = await cache.image(for: request.url, headers: request.headers, rendition: request.rendition, urgent: true) }
                }
            }
            signal.finish()
        }
        let limit = Task {
            try? await Task.sleep(for: patience)
            signal.finish()
        }
        for await _ in finished {}
        limit.cancel()
    }
}

/// Keeps the hero's place while the first answer of a launch is worked out
/// and its picture loads.
struct HomeHeroPlaceholder: View {
    @Environment(\.colorScheme) private var colorScheme
    let page: HomePageSize

    var body: some View {
        Color.cardSurface
            .frame(height: HomeHero.size(in: page.size).height)
            .mask { if colorScheme == .dark { HomeHero.fadeOut } else { Color.black } }
            .accessibilityHidden(true)
    }
}

/// How the hero shows a title's artwork.
enum HeroArtworkPlacement: Equatable {
    /// Edge to edge.
    case fill
    /// A hero much wider than the picture would cut most of it off: the
    /// picture keeps its shape at this width on the trailing side and melts
    /// into a blurred copy of itself.
    case trailing(width: CGFloat)
    /// A portrait poster stands on the trailing side over a blurred copy.
    case poster(height: CGFloat)

    /// Up to this shape a 16:9 picture loses at most a seventh of its height.
    static let widestFill: CGFloat = 2.08

    /// - Parameter shape: the artwork's decoded shape, nil until it is known.
    static func of(isBackdrop: Bool, shape: ArtworkGeometry?, in size: CGSize) -> Self {
        // A backdrop is taken at its word until its pixels say otherwise.
        guard shape?.isLandscape ?? isBackdrop else { return .poster(height: min(max(180, size.height - 180), 560)) }
        guard size.height > 0, size.width / size.height > widestFill else { return .fill }
        return .trailing(width: (size.height * widestFill).rounded())
    }
}

private struct HeroBackdrop: View {
    let title: RecommendationTitle
    let size: CGSize
    @State private var loader = ArtworkLoader()

    var body: some View {
        let url = title.backdropURL ?? title.posterURL
        let request = ArtworkRequest(url: url, headers: title.posterHeaders, rendition: .full)
        let shape = request.flatMap { loader.phase(for: $0).asset?.geometry ?? ImageCache.shared.geometry(for: $0) }
        Group {
            if let url {
                switch HeroArtworkPlacement.of(isBackdrop: title.backdropURL != nil, shape: shape, in: size) {
                case .fill:
                    image(url)
                case .trailing(let width):
                    ZStack(alignment: .trailing) {
                        blurred(url)
                        image(url)
                            .frame(width: width)
                            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.3)],
                                                 startPoint: .leading, endPoint: .trailing))
                    }
                case .poster(let height):
                    ZStack(alignment: .trailing) {
                        blurred(url)
                        PosterImage(url: url, surface: ArtworkHero.surface, headers: title.posterHeaders, rendition: .full, urgent: true)
                            .aspectRatio(2 / 3, contentMode: .fit)
                            .frame(height: height)
                            .clipShape(.rect(cornerRadius: 12, style: .continuous))
                            .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
                            .padding(.trailing, size.width * 0.08)
                    }
                }
            } else {
                LinearGradient(colors: [Color.accentColor.opacity(0.7), Color.accentColor.opacity(0.25)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .background(.black)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: size.height)
        .clipped()
        .accessibilityHidden(true)
        .task(id: request) { await loader.load(request, urgent: true) }
    }

    /// Cut, when it has to be, at the bottom: faces are in the upper half.
    private func image(_ url: String) -> some View {
        PosterImage(url: url, alignment: .top, placeholderIcon: nil, surface: ArtworkHero.surface, headers: title.posterHeaders, rendition: .full, urgent: true)
            .frame(maxWidth: .infinity)
            .frame(height: size.height)
            .clipped()
    }

    private func blurred(_ url: String) -> some View {
        image(url)
            .blur(radius: 40, opaque: true)
            .opacity(0.7)
            .background(.black)
            .clipped()
    }
}
