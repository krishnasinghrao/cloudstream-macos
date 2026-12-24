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
                .padding(.horizontal, 28)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(row.picks) { pick in
                        Button { openSuggestion(pick.title, in: windowSession) } label: { card(pick) }
                            .buttonStyle(.plain)
                            .contextMenu { SuggestionMenu(title: pick.title) }
                            .onAppear { onShown(pick.id) }
                    }
                }
                .padding(.horizontal, 28)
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

/// Home's opening picture: up to five suggestions, one at a time, with the
/// title page's own artwork, title and buttons. It turns by itself once
/// through, and never while it is pointed at, in the background or with
/// Reduce Motion.
struct HomeHero: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var windowSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.appearsActive) private var appearsActive
    let picks: [HomePick]
    var onShown: (String) -> Void = { _ in }

    @State private var selectedID: String?
    @State private var hovering = false
    @State private var onScreen = true
    /// Turns made without being asked; one time round is enough.
    @State private var turns = 0

    static let height: CGFloat = 420
    static let interval: Duration = .seconds(9)

    private var index: Int { selectedID.flatMap { id in picks.firstIndex { $0.id == id } } ?? 0 }
    private var turnsByItself: Bool {
        picks.count > 1 && turns < picks.count && appearsActive && onScreen && !hovering && !reduceMotion && !voiceOver
    }

    var body: some View {
        if picks.indices.contains(index) {
            let pick = picks[index]
            ZStack(alignment: .bottomLeading) {
                HeroBackdrop(title: pick.title)
                    .id(pick.id)
                    .transition(.opacity)
                shade
                content(pick)
                    .id("content-\(pick.id)")
                    .transition(.opacity)
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.height)
            .overlay(alignment: .bottomTrailing) { if picks.count > 1 { pager.padding(20) } }
            .clipShape(.rect(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.cardBorder, lineWidth: 1))
            .contentShape(.rect(cornerRadius: 14, style: .continuous))
            .contextMenu { SuggestionMenu(title: pick.title) }
            .padding(.horizontal, 28)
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
        let requests = [ArtworkRequest(url: next.backdropURL ?? next.posterURL, headers: next.posterHeaders, rendition: .full),
                        ArtworkRequest(url: next.logoURL, headers: next.posterHeaders)].compactMap { $0 }
        await ImageCache.shared.prefetch(requests)
    }

    /// White text stays readable on any artwork, in light and dark appearance.
    private var shade: some View {
        ZStack {
            LinearGradient(stops: [.init(color: .black.opacity(0.72), location: 0), .init(color: .black.opacity(0.35), location: 0.42),
                                   .init(color: .clear, location: 0.75)], startPoint: .leading, endPoint: .trailing)
            LinearGradient(stops: [.init(color: .clear, location: 0.35), .init(color: .black.opacity(0.62), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func content(_ pick: HomePick) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let reason = pick.reason?.text(now: Date()) {
                Text(reason)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.5), radius: 4)
            }
            HeroTitle(name: pick.title.name, logoURL: pick.title.logoURL, headers: pick.title.posterHeaders, keepsHeight: false)
            facts(pick)
            if let plot = pick.title.plot, !plot.isEmpty {
                Text(plot)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(2)
                    .frame(maxWidth: 560, alignment: .leading)
            }
            HStack(spacing: 10) {
                Button {
                    LibraryStore.shared.playSuggestion(pick.title, appState: appState)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                        Text(pick.title.playLabel)
                    }
                }
                .buttonStyle(HeroPillButtonStyle(prominent: true))
                .help("\(pick.title.playLabel) \(pick.title.name)")

                Button {
                    openSuggestion(pick.title, in: windowSession)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                        Text("More Info")
                    }
                }
                .buttonStyle(HeroPillButtonStyle())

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
            .padding(.top, 4)
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 24)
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
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.white.opacity(0.85))
    }

    private var pager: some View {
        HStack(spacing: 10) {
            pagerArrow("chevron.left", label: "Previous suggestion") { turn(to: index - 1) }
            HStack(spacing: 7) {
                ForEach(Array(picks.enumerated()), id: \.element.id) { position, pick in
                    Button { turn(to: position) } label: {
                        Circle()
                            .fill(.white.opacity(position == index ? 1 : 0.4))
                            .frame(width: 7, height: 7)
                            .padding(3)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help(pick.title.name)
                    .accessibilityLabel(pick.title.name)
                    .accessibilityAddTraits(position == index ? .isSelected : [])
                }
            }
            pagerArrow("chevron.right", label: "Next suggestion") { turn(to: index + 1) }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(.black.opacity(0.35), in: Capsule())
    }

    private func pagerArrow(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 20, height: 20)
                .contentShape(.rect)
        }
        .buttonStyle(PressFeedbackButtonStyle())
        .help(label)
        .accessibilityLabel(label)
    }
}

/// The hero's artwork, by the title page's rules: a backdrop or a landscape
/// poster fills it; a lone poster stands at the side over a blurred copy.
private struct HeroBackdrop: View {
    let title: RecommendationTitle
    @State private var loader = ArtworkLoader()

    var body: some View {
        let poster = ArtworkRequest(url: title.backdropURL == nil ? title.posterURL : nil, headers: title.posterHeaders, rendition: .full)
        let shape = poster.flatMap { loader.phase(for: $0).asset?.geometry ?? ImageCache.shared.geometry(for: $0) }
        Group {
            if let backdrop = title.backdropURL {
                image(backdrop, alignment: .top)
            } else if let url = title.posterURL {
                if shape?.isLandscape == true { image(url, alignment: .center) } else { lonePoster(url) }
            } else {
                LinearGradient(colors: [Color.accentColor.opacity(0.7), Color.accentColor.opacity(0.25)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .background(.black)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: HomeHero.height)
        .clipped()
        .accessibilityHidden(true)
        .task(id: poster) { await loader.load(poster, urgent: true) }
    }

    private func image(_ url: String, alignment: Alignment) -> some View {
        PosterImage(url: url, alignment: alignment, headers: title.posterHeaders, rendition: .full, urgent: true)
            .frame(maxWidth: .infinity)
            .frame(height: HomeHero.height)
            .clipped()
    }

    private func lonePoster(_ url: String) -> some View {
        ZStack {
            image(url, alignment: .center)
                .blur(radius: 40, opaque: true)
                .opacity(0.7)
                .background(.black)
            PosterImage(url: url, headers: title.posterHeaders, rendition: .full, urgent: true)
                .aspectRatio(2 / 3, contentMode: .fit)
                .frame(height: HomeHero.height - 100)
                .clipShape(.rect(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, 64)
                .padding(.bottom, 24)
        }
    }
}
