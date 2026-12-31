import Foundation

/// What TMDB knows about one title, as the library keeps it.
struct TMDbFacts: Equatable, Sendable {
    let tmdbID: Int
    let releaseDate: Date?
    let runtimeMinutes: Int?
    let imdbID: String?
    /// TMDB's main poster, as a file path; fills a title the provider gave
    /// no poster (ADR-0025).
    var posterPath: String? = nil
    /// The title's best liked logo in a language that was asked for, as a
    /// file path; only when logos were asked for (`TitleLogos`).
    var logoPath: String? = nil
}

/// One saved title as the TMDB lookup sees it.
struct TMDbTitleQuery: Equatable, Sendable {
    enum Kind: String, Sendable { case movie, tv }

    let title: String
    let kind: Kind
    /// The provider's year; a name search only accepts a match from it.
    let year: Int?
    let tmdbID: Int?
    let imdbID: String?

    /// nil for media TMDB does not catalogue (live TV, music, torrents…).
    /// - Parameter hasEpisodes: false when the title's page is known to list
    ///   none. A documentary, cartoon or anime is then a film; its type alone
    ///   doesn't say.
    init?(title: String, mediaType: String, year: Int?, tmdbID: Int?, imdbID: String?, hasEpisodes: Bool? = nil) {
        switch LibraryStore.typeFamily(mediaType) {
        case "movie": kind = .movie
        case "series":
            let canBeFilm = ["documentary", "cartoon", "anime", "ova"].contains(mediaType.lowercased())
            kind = hasEpisodes == false && canBeFilm ? .movie : .tv
        default: return nil
        }
        self.title = title
        self.year = year
        self.tmdbID = tmdbID
        self.imdbID = imdbID
    }
}

enum TMDbLookupError: Error, Equatable {
    /// The API key was refused; no further lookup can succeed.
    case unauthorized
    /// Too many requests; try again later.
    case rateLimited
    /// No answer at all: no connection, or a network that blocks TMDB.
    case unreachable
    /// A server error or an unreadable answer.
    case unavailable
}

/// Release date, runtime and IDs from TMDB for titles the provider left
/// incomplete. A title is matched by the IMDb or TMDB ID its provider gave
/// when there is one; otherwise only by a name search with exactly one
/// result of the same normalized title and type from the provider's year
/// (or, with no year known, one such result in total). Anything less certain
/// is left unmatched rather than guessed.
///
/// Off when the build carries no API key (`TMDbApiKey` in Info.plist, from
/// the `TMDB_API_KEY` build setting).
struct TMDbMetadataClient: Sendable {
    typealias Fetch = @Sendable (URL) async throws -> (Data, Int)

    let apiKey: String
    let fetch: Fetch

    init(apiKey: String, fetch: @escaping Fetch = TMDbMetadataClient.urlSessionFetch) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fetch = fetch
    }

    static var live: TMDbMetadataClient {
        TMDbMetadataClient(apiKey: Bundle.main.object(forInfoDictionaryKey: "TMDbApiKey") as? String ?? "")
    }

    /// An unexpanded `$(TMDB_API_KEY)` counts as no key.
    var isEnabled: Bool { !apiKey.isEmpty && !apiKey.contains("$(") }

    /// Through the engine's resolver or macOS's own networking, whichever
    /// answers (`TMDbTransport`).
    static let urlSessionFetch: Fetch = { url in
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await TMDbTransport.shared.fetch(request)
    }

    /// nil when TMDB has no certain match.
    /// - Parameter logoLanguages: also asks for the title's logos, in the
    ///   same request; the earlier language is preferred.
    func lookup(_ query: TMDbTitleQuery, logoLanguages: [String] = []) async throws -> TMDbFacts? {
        guard isEnabled else { return nil }
        if let id = query.tmdbID, let facts = try await details(kind: query.kind, id: id, expectedYear: query.year, logoLanguages: logoLanguages) {
            return facts
        }
        if let imdb = query.imdbID, let id = try await find(imdb: imdb, kind: query.kind),
           let facts = try await details(kind: query.kind, id: id, expectedYear: query.year, logoLanguages: logoLanguages) {
            return facts
        }
        guard let id = try await search(query) else { return nil }
        return try await details(kind: query.kind, id: id, expectedYear: query.year, logoLanguages: logoLanguages)
    }

    /// The title's logo; nil without a certain match or a logo in `languages`.
    func logoPath(_ query: TMDbTitleQuery, languages: [String]) async throws -> String? {
        try await lookup(query, logoLanguages: languages)?.logoPath
    }

    // MARK: Requests

    private func details(kind: TMDbTitleQuery.Kind, id: Int, expectedYear: Int?, logoLanguages: [String]) async throws -> TMDbFacts? {
        let path = kind == .movie ? "movie/\(id)" : "tv/\(id)"
        let appended = (kind == .tv ? ["external_ids"] : []) + (logoLanguages.isEmpty ? [] : ["images"])
        var extra = appended.isEmpty ? [] : [URLQueryItem(name: "append_to_response", value: appended.joined(separator: ","))]
        if !logoLanguages.isEmpty {
            extra.append(URLQueryItem(name: "include_image_language", value: (logoLanguages + ["null"]).joined(separator: ",")))
        }
        guard let json = try await get(path, extra) else { return nil }
        let date: Date?
        let runtime: Int?
        let imdb: String?
        switch kind {
        case .movie:
            date = TitleMetadata.day(fromISO: json["release_date"] as? String)
            runtime = (json["runtime"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            imdb = (json["imdb_id"] as? String).flatMap(TitleMetadata.imdbID)
        case .tv:
            date = TitleMetadata.day(fromISO: json["first_air_date"] as? String)
            runtime = (json["episode_run_time"] as? [Int])?.first { $0 > 0 }
            imdb = ((json["external_ids"] as? [String: Any])?["imdb_id"] as? String).flatMap(TitleMetadata.imdbID)
        }
        // An ID that points at a title from another era is a provider mistake;
        // keep its IDs out and its date off the library.
        if let expectedYear, let date, abs(TitleMetadata.year(of: date) - expectedYear) > 1 { return nil }
        let poster = (json["poster_path"] as? String).flatMap { TMDbPosterOption.isPlainPath($0) ? $0 : nil }
        return TMDbFacts(tmdbID: id, releaseDate: date, runtimeMinutes: runtime, imdbID: imdb, posterPath: poster,
                         logoPath: (json["images"] as? [String: Any]).flatMap { Self.logoPath(fromImages: $0, languages: logoLanguages) })
    }

    /// By language in the order given, one with no language last; the most
    /// liked of the first that has any.
    static func logoPath(fromImages json: [String: Any], languages: [String]) -> String? {
        let logos = TMDbPosterOption.options(fromImages: json, key: "logos")
        return (languages.map(Optional.some) + [nil]).lazy.compactMap { language in logos.first { $0.language == language } }.first?.path
    }

    private func find(imdb: String, kind: TMDbTitleQuery.Kind) async throws -> Int? {
        guard let json = try await get("find/\(imdb)", [URLQueryItem(name: "external_source", value: "imdb_id")]) else { return nil }
        let results = json[kind == .movie ? "movie_results" : "tv_results"] as? [[String: Any]] ?? []
        return results.count == 1 ? results[0]["id"] as? Int : nil
    }

    private func search(_ query: TMDbTitleQuery) async throws -> Int? {
        let wanted = LibraryStore.normalizedTitle(query.title)
        guard !wanted.isEmpty else { return nil }
        let path = query.kind == .movie ? "search/movie" : "search/tv"
        guard let json = try await get(path, [
            URLQueryItem(name: "query", value: wanted),
            URLQueryItem(name: "include_adult", value: "false"),
            URLQueryItem(name: "page", value: "1"),
        ]) else { return nil }
        let results = json["results"] as? [[String: Any]] ?? []
        let dateKey = query.kind == .movie ? "release_date" : "first_air_date"
        let titleKeys = query.kind == .movie ? ["title", "original_title"] : ["name", "original_name"]
        let candidates: [(id: Int, year: Int?)] = results.compactMap { result in
            guard let id = result["id"] as? Int else { return nil }
            let names = titleKeys.compactMap { result[$0] as? String }.map(LibraryStore.normalizedTitle)
            guard names.contains(wanted) else { return nil }
            return (id, TitleMetadata.day(fromISO: result[dateKey] as? String).map(TitleMetadata.year(of:)))
        }
        return Self.pick(candidates, year: query.year)
    }

    /// One clear match or none: the only same-name result from the year,
    /// else the only one a year off; with no year, the only same-name result.
    static func pick(_ candidates: [(id: Int, year: Int?)], year: Int?) -> Int? {
        guard let year else { return candidates.count == 1 ? candidates[0].id : nil }
        let exact = candidates.filter { $0.year == year }
        if exact.count == 1 { return exact[0].id }
        guard exact.isEmpty else { return nil }
        let near = candidates.filter { $0.year.map { abs($0 - year) == 1 } ?? false }
        return near.count == 1 ? near[0].id : nil
    }

    /// The decoded object, or nil for 404.
    private func get(_ path: String, _ items: [URLQueryItem]) async throws -> [String: Any]? {
        guard var components = URLComponents(string: "https://api.themoviedb.org/3/\(path)") else { return nil }
        components.setQueryItems([URLQueryItem(name: "api_key", value: apiKey)] + items)
        guard let url = components.url else { return nil }
        let data: Data
        let status: Int
        do { (data, status) = try await fetch(url) } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw TMDbLookupError.unreachable
        }
        switch status {
        case 200: break
        case 404: return nil
        case 401: throw TMDbLookupError.unauthorized
        case 429: throw TMDbLookupError.rateLimited
        default: throw TMDbLookupError.unavailable
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TMDbLookupError.unavailable
        }
        return json
    }
}

/// Who directed and who shot a film or one episode, from TMDB's crew list.
struct TMDbCrew: Equatable, Sendable {
    let directors: [String]
    let cinematographers: [String]
}

extension TMDbMetadataClient {
    /// The directors and directors of photography of a film, or of one
    /// episode of a series. nil when TMDB has no certain match for the
    /// title, or a series still has no episode.
    func crew(_ query: TMDbTitleQuery, season: Int?, episode: Int?) async throws -> TMDbCrew? {
        guard isEnabled, let facts = try await lookup(query) else { return nil }
        let path: String
        switch query.kind {
        case .movie:
            path = "movie/\(facts.tmdbID)/credits"
        case .tv:
            guard let season, let episode else { return nil }
            path = "tv/\(facts.tmdbID)/season/\(season)/episode/\(episode)/credits"
        }
        guard let json = try await get(path, []) else { return nil }
        return Self.crew(fromCredits: json)
    }

    /// Names in TMDB's order, each once.
    static func crew(fromCredits json: [String: Any]) -> TMDbCrew {
        let members = json["crew"] as? [[String: Any]] ?? []
        func names(for jobs: Set<String>) -> [String] {
            var seen = Set<String>()
            return members.compactMap { member -> String? in
                guard let job = member["job"] as? String, jobs.contains(job),
                      let name = (member["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty, seen.insert(name).inserted else { return nil }
                return name
            }
        }
        return TMDbCrew(directors: names(for: ["Director"]),
                        cinematographers: names(for: ["Director of Photography", "Cinematography"]))
    }
}

extension TMDbMetadataClient {
    /// Every poster TMDB has for the title, in any language, most liked
    /// first (ADR-0025). Empty when TMDB has no certain match.
    func posters(_ query: TMDbTitleQuery) async throws -> [TMDbPosterOption] {
        guard isEnabled else { return [] }
        // The provider's own number is checked against its year there too.
        guard let id = try await lookup(query)?.tmdbID else { return [] }
        let path = query.kind == .movie ? "movie/\(id)/images" : "tv/\(id)/images"
        guard let json = try await get(path, []) else { return [] }
        return TMDbPosterOption.options(fromImages: json)
    }
}
