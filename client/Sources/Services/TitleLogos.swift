import Foundation

/// Finds the logo artwork of a title whose provider gives none, or whose own
/// logo doesn't load: most providers list no logo, so Home's hero and title
/// pages fell back to plain text.
///
/// TMDB is asked, over the same routes and by the same certain match as
/// release dates (`TMDbMetadataClient`), and only for a title that is on
/// screen or about to be. The answer, also "there is none", is kept with the
/// title, so it is asked once. Nothing waits for it: the name shows as text
/// until a logo is there.
@MainActor
final class TitleLogos {
    static let shared = TitleLogos()

    /// A title as a screen shows it.
    struct Title: Hashable, Sendable {
        /// `StoredMediaItem.id`, or the identity key of a title never saved.
        let id: String
        let name: String
        let mediaType: String
        let year: Int?
        var externalIDs = TitleMetadata.ExternalIDs()
    }

    /// TMDB had no logo: people add them, so it is asked again after this.
    static let recheckInterval: TimeInterval = 30 * 24 * 60 * 60
    /// How a stored answer says that there is no logo.
    nonisolated static let noLogo = ""

    private let library: LibraryStore
    private let tmdb: TMDbMetadataClient
    private let languages: [String]
    private let now: () -> Date
    /// Answers read or found since launch, as TMDB file paths. A title whose
    /// year or IDs were learned since is another question.
    private var known: [Title: String] = [:]
    private var lookups: [Title: Task<String?, Never>] = [:]
    /// TMDB refused, or can't be reached; the hero doesn't try each title.
    private var pausedUntil = Date.distantPast

    init(library: LibraryStore = .shared, tmdb: TMDbMetadataClient = .live,
         languages: [String] = Locale.preferredLanguages, now: @escaping () -> Date = Date.init) {
        self.library = library
        self.tmdb = tmdb
        self.languages = Self.readable(languages)
        self.now = now
    }

    /// English first, as titles are named, then the user's own languages.
    nonisolated static func readable(_ preferred: [String]) -> [String] {
        var seen = Set<String>()
        return (["en"] + preferred.compactMap { Locale(identifier: $0).language.languageCode?.identifier }).filter { seen.insert($0).inserted }
    }

    /// The request for a logo. TMDB serves its SVG logos, which macOS's image
    /// decoder can't read, as PNG under the same name.
    nonisolated static func request(_ url: String?, headers: [String: String]? = nil) -> ArtworkRequest? {
        guard var url, url.hasPrefix(imageHost), url.lowercased().hasSuffix(".svg") else { return ArtworkRequest(url: url, headers: headers) }
        url = url.dropLast(4) + ".png"
        return ArtworkRequest(url: url.replacingOccurrences(of: "/original/", with: "/w500/"), headers: headers)
    }

    nonisolated private static let imageHost = "https://image.tmdb.org/"

    nonisolated private static func request(path: String) -> ArtworkRequest? {
        path == noLogo ? nil : request(imageHost + "t/p/w500" + path)
    }

    /// The logo found earlier, at once.
    func found(for title: Title) -> ArtworkRequest? { answer(for: title).flatMap(Self.request(path:)) }

    private func answer(for title: Title) -> String? {
        if let path = known[title] { return path }
        guard let stored = try? library.tmdbLogo(itemID: title.id),
              stored.path != Self.noLogo || now().timeIntervalSince(stored.checkedAt) < Self.recheckInterval else { return nil }
        known[title] = stored.path
        return stored.path
    }

    /// The logo, asked of TMDB when it was not before. nil when there is
    /// none, or no answer now; the next time the title shows asks again.
    func find(for title: Title) async -> ArtworkRequest? {
        if let path = answer(for: title) { return Self.request(path: path) }
        // Two screens can show one title; a lookup outlives the view that
        // began it, so leaving a page early doesn't waste it.
        if let running = lookups[title] { return await running.value.flatMap(Self.request(path:)) }
        let lookup = Task {
            let path = await ask(title)
            lookups[title] = nil
            return path
        }
        lookups[title] = lookup
        return await lookup.value.flatMap(Self.request(path:))
    }

    private func ask(_ title: Title) async -> String? {
        guard tmdb.isEnabled, now() >= pausedUntil, let owner = try? library.captureProfileOperation(),
              // The saved title knows IDs that a card or a page may not.
              let query = (try? library.tmdbQuery(itemID: title.id))
                ?? TMDbTitleQuery(title: title.name, mediaType: title.mediaType, year: title.year,
                                  tmdbID: title.externalIDs.tmdb, imdbID: title.externalIDs.imdb) else { return nil }
        do {
            let path = try await tmdb.logoPath(query, languages: languages) ?? Self.noLogo
            guard library.owns(owner) else { return nil }
            known[title] = path
            try? library.recordTMDbLogo(path, itemID: title.id)
            return path
        } catch TMDbLookupError.unauthorized {
            pausedUntil = .distantFuture
        } catch TMDbLookupError.rateLimited {
            pausedUntil = now().addingTimeInterval(LibraryMetadataHydrator.tmdbRateLimitPause)
        } catch TMDbLookupError.unreachable {
            pausedUntil = now().addingTimeInterval(LibraryMetadataHydrator.tmdbUnreachablePause)
        } catch {}
        return nil
    }
}
