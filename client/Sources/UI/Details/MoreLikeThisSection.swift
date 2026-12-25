import SwiftUI

/// "More Like This" under a title (ADR-0027): what its provider lists and the
/// user's own titles that are like it, as one row. A provider that lists
/// nothing leaves the row to the library. Shown only when there is something.
struct MoreLikeThisSection: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var windowSession
    let details: DetailsDto
    var service: RecommendationService = .shared

    /// nil until ours are worked out: the provider's list shows meanwhile.
    @State private var entries: [RecommendationEngine.RelatedEntry]?

    /// On its own, a shorter row than this says little.
    static let minimumOwn = 3

    private var listed: [SearchResultDto] { details.recommendations ?? [] }

    private struct Input: Equatable {
        let id: String
        let listed: [String]
        let enabled: Bool
        let profile: UInt64
        /// Home, or a page in another window, worked the library out again.
        let answer: Int
    }

    var body: some View {
        let enabled = appState.preferences.showSuggestions
        let shown = Self.shown(enabled ? entries : nil, listed: listed.count, hidden: service.hidden)
        VStack(alignment: .leading, spacing: 14) {
            if !shown.isEmpty {
                Divider()
                    .padding(.top, 8)
                Text("More Like This")
                    .font(.title3.weight(.semibold))
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(shown) { entry in
                            switch entry {
                            case .provider(let position):
                                if listed.indices.contains(position) { providerCard(listed[position]) }
                            case .own(let pick, _):
                                ownCard(pick)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(.horizontal, 36)
        .padding(.top, shown.isEmpty ? 0 : 24)
        .task(id: Input(id: details.id, listed: listed.map(\.id), enabled: enabled, profile: LibraryStore.shared.profileGeneration,
                        answer: service.computations)) {
            guard enabled else { return }
            // Home usually has them ready and they show at once. A title
            // dropped or saved since then is caught up with behind them.
            var answered: Int?
            if service.isReady {
                answered = service.computations
                await loadEntries()
            }
            await service.refreshIfLibraryChanged(service.trigger(appState: appState))
            if answered != service.computations { await loadEntries() }
        }
    }

    private func loadEntries() async {
        let related = await service.related(to: details)
        if !Task.isCancelled, related != entries { entries = related }
    }

    /// The row as it stands: the provider's list alone until ours are known.
    static func shown(_ entries: [RecommendationEngine.RelatedEntry]?, listed: Int,
                      hidden: Set<String> = []) -> [RecommendationEngine.RelatedEntry] {
        guard let entries else { return (0..<listed).map(RecommendationEngine.RelatedEntry.provider) }
        guard listed > 0 || entries.count >= minimumOwn else { return [] }
        return hidden.isEmpty ? entries : entries.filter { !hidden.contains($0.id) }
    }

    private func providerCard(_ item: SearchResultDto) -> some View {
        Button {
            windowSession.openDetails(item)
        } label: {
            PosterCard(
                title: item.name,
                subtitle: [item.year.map(String.init), MediaTypeDisplay.name(for: item.type)].compactMap { $0 }.first,
                posterURL: LibraryStore.shared.displayPosterURL(for: item),
                posterHeaders: item.posterHeaders,
                layout: .shelf(posterWidth: 150),
                onRest: { await appState.prefetchDetails(for: .result(item)) },
            )
        }
        .buttonStyle(.plain)
        .help(item.name)
    }

    /// A title of the user's own says where it waits.
    private func ownCard(_ pick: HomePick) -> some View {
        Button {
            openSuggestion(pick.title, in: windowSession)
        } label: {
            PosterCard(
                title: pick.title.name,
                subtitle: Self.subtitle(pick),
                posterURL: pick.title.posterURL ?? pick.title.backdropURL,
                progressFraction: pick.title.hasResumePoint ? pick.title.progress : nil,
                posterHeaders: pick.title.posterHeaders,
                layout: .shelf(posterWidth: 150),
                onRest: { if let coordinate = pick.title.coordinate { await appState.prefetchDetails(for: coordinate) } },
            )
        }
        .buttonStyle(.plain)
        .contextMenu { SuggestionMenu(title: pick.title) }
    }

    static func subtitle(_ pick: HomePick, now: Date = Date()) -> String? {
        if let status = pick.title.status { return status.label }
        if let reason = pick.reason { return reason.text(now: now) }
        if pick.title.isFavorite { return "Favorite" }
        return pick.title.year.map(String.init) ?? MediaTypeDisplay.name(for: pick.title.mediaType)
    }
}
