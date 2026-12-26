import Foundation

/// What to look for: a film, or one episode of a series.
struct SubtitleQuery: Equatable, Sendable {
    var title: String
    var year: Int? = nil
    /// The film's or the series' IDs, never an episode's.
    var imdbID: String? = nil
    var tmdbID: Int? = nil
    var isSeries = false
    var season: Int? = nil
    var episode: Int? = nil

    var hasID: Bool { imdbID != nil || tmdbID != nil }

    /// The search as OpenSubtitles wants it: lowercase, in alphabetical
    /// order, nothing empty (anything else costs a redirect). An ID is more
    /// certain than a name, so a search uses one or the other.
    func items(languages: [String], byID: Bool) -> [(name: String, value: String)] {
        var items: [(name: String, value: String)] = [("order_by", "download_count"), ("order_direction", "desc")]
        if !languages.isEmpty { items.append(("languages", Set(languages.map { $0.lowercased() }).sorted().joined(separator: ","))) }
        if byID, let imdbID {
            // Without "tt" and without leading zeros.
            items.append((isSeries ? "parent_imdb_id" : "imdb_id", String(imdbID.dropFirst(2).drop { $0 == "0" })))
        } else if byID, let tmdbID {
            items.append((isSeries ? "parent_tmdb_id" : "tmdb_id", String(tmdbID)))
        } else {
            items.append(("query", title.lowercased()))
            items.append(("type", isSeries ? "episode" : "movie"))
            // A series' year is when it began, an episode's when it aired.
            if !isSeries, let year { items.append(("year", String(year))) }
        }
        if isSeries, let episode {
            items.append(("episode_number", String(episode)))
            items.append(("season_number", String(season ?? 1)))
        }
        return items.sorted { $0.name < $1.name }
    }
}

/// One subtitle file OpenSubtitles offers.
struct FoundSubtitle: Identifiable, Equatable, Sendable {
    let fileID: Int
    /// OpenSubtitles' code: "en", "pt-br".
    let language: String
    /// The video release it was made for.
    let release: String
    var downloads = 0
    var isTrusted = false
    /// Translated by a machine, not a person.
    var isMachineMade = false
    var isHearingImpaired = false
    /// Only the lines spoken in another language.
    var isForeignPartsOnly = false
    /// The film's name, or the series' for an episode.
    var title = ""
    var year: Int? = nil
    var season: Int? = nil
    var episode: Int? = nil

    var id: Int { fileID }

    /// nil for an entry without a file, or one split over several.
    init?(json: [String: Any]) {
        guard let attributes = json["attributes"] as? [String: Any],
              let files = attributes["files"] as? [[String: Any]], files.count == 1,
              let fileID = files[0]["file_id"] as? Int,
              let language = attributes["language"] as? String, !language.isEmpty else { return nil }
        self.fileID = fileID
        self.language = language.lowercased()
        let names = [attributes["release"], files[0]["file_name"]].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
        // Other people's text: one line of a sensible length.
        release = String((names.first { !$0.isEmpty } ?? "Subtitle \(fileID)").split(whereSeparator: \.isNewline).joined(separator: " ").prefix(200))
        downloads = attributes["download_count"] as? Int ?? 0
        isTrusted = attributes["from_trusted"] as? Bool ?? false
        isMachineMade = (attributes["ai_translated"] as? Bool ?? false) || (attributes["machine_translated"] as? Bool ?? false)
        isHearingImpaired = attributes["hearing_impaired"] as? Bool ?? false
        isForeignPartsOnly = attributes["foreign_parts_only"] as? Bool ?? false
        let feature = attributes["feature_details"] as? [String: Any] ?? [:]
        title = feature["parent_title"] as? String ?? feature["title"] as? String ?? ""
        year = feature["year"] as? Int
        season = feature["season_number"] as? Int
        episode = feature["episode_number"] as? Int
    }

    init(fileID: Int, language: String, release: String) {
        self.fileID = fileID
        self.language = language
        self.release = release
    }
}

/// How many files may still be fetched today.
struct SubtitleAllowance: Equatable, Sendable {
    var remaining: Int
    var allowed: Int? = nil
    var resetsAt: Date? = nil

    /// Nothing is left, and the time it starts again hasn't come.
    func isUsedUp(now: Date = Date()) -> Bool { remaining <= 0 && (resetsAt.map { $0 > now } ?? false) }
}

enum OpenSubtitlesError: LocalizedError, Equatable {
    /// The build has no key.
    case unavailable
    case unreachable
    /// Too many requests at once.
    case busy
    case limitReached(resetsAt: Date?, signedIn: Bool)
    case wrongPassword
    /// The saved account isn't accepted any more.
    case signInAgain
    case keychainLocked
    /// OpenSubtitles doesn't accept the token, or the app.
    case refused
    case server(Int)
    /// An answer that isn't what was asked for.
    case unreadable
    case notASubtitle

    var errorDescription: String? {
        switch self {
        case .unavailable: return "This build of CloudStream can’t search OpenSubtitles."
        case .unreachable: return "OpenSubtitles didn’t answer. Check your connection and try again."
        case .busy: return "OpenSubtitles is busy. Try again in a moment."
        case let .limitReached(resetsAt, signedIn):
            let when = resetsAt.map { " It starts again \(Self.time($0))." } ?? ""
            return "Today’s downloads from OpenSubtitles are used up.\(when)"
                + (signedIn ? "" : " With a free OpenSubtitles account you get more: sign in under Settings ▸ Subtitles.")
        case .wrongPassword: return "OpenSubtitles doesn’t know this user name and password."
        case .signInAgain: return "OpenSubtitles no longer accepts your sign-in. Sign in again under Settings ▸ Subtitles."
        case .keychainLocked: return "CloudStream couldn’t read your OpenSubtitles account from the keychain."
        case .refused: return "OpenSubtitles refused the request."
        case let .server(status): return "OpenSubtitles has a problem right now (\(status)). Try again later."
        case .unreadable: return "OpenSubtitles sent an answer that CloudStream can’t read. Try again later."
        case .notASubtitle: return "This file isn’t a readable subtitle. Choose another one."
        }
    }

    static func time(_ date: Date, now: Date = Date()) -> String {
        let clock = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDate(date, inSameDayAs: now) { return "at \(clock)" }
        if let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now), Calendar.current.isDate(date, inSameDayAs: tomorrow) {
            return "tomorrow at \(clock)"
        }
        return "on \(date.formatted(date: .abbreviated, time: .shortened))"
    }
}

/// A signed-in user, as the requests need it.
struct OpenSubtitlesSession: Equatable, Sendable {
    let token: String
    /// The server for this account; paying members have their own.
    var host = OpenSubtitlesClient.defaultHost
}

/// OpenSubtitles.com's API (ADR-0032). The key belongs to the app, never to a
/// user; without one (`OpenSubtitlesApiKey` in Info.plist, from the
/// `OPENSUBTITLES_API_KEY` build setting) the feature isn't shown.
struct OpenSubtitlesClient: Sendable {
    struct Response: Sendable {
        let status: Int
        let data: Data
        /// Seconds the server asks to wait.
        var retryAfter: Double? = nil
    }
    /// Sends one request and takes in at most so many bytes. Throws
    /// `OpenSubtitlesError.unreachable` when no answer came.
    typealias Send = @Sendable (URLRequest, _ maxBytes: Int) async throws -> Response

    static let defaultHost = "api.opensubtitles.com"
    static let website = URL(string: "https://www.opensubtitles.com")!
    static let answerBytes = 4 * 1_048_576

    let apiKey: String
    let userAgent: String
    let send: Send
    private let pace: RequestPace

    init(apiKey: String, version: String, spacing: Duration = .milliseconds(250), send: @escaping Send) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        userAgent = "CloudStream for macOS v\(version)"
        pace = RequestPace(spacing: spacing)
        self.send = send
    }

    static let live = OpenSubtitlesClient(
        apiKey: Bundle.main.object(forInfoDictionaryKey: "OpenSubtitlesApiKey") as? String ?? "",
        version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
        send: { try await OpenSubtitlesTransport.shared.send($0, maxBytes: $1) })

    /// An unexpanded `$(OPENSUBTITLES_API_KEY)` counts as no key.
    var isEnabled: Bool { !apiKey.isEmpty && !apiKey.contains("$(") }

    /// One of their own addresses: an answer never sends the app elsewhere.
    static func isOwn(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return false }
        return host == "opensubtitles.com" || host.hasSuffix(".opensubtitles.com")
    }

    // MARK: Requests

    func search(_ query: SubtitleQuery, languages: [String], byID: Bool, page: Int = 1) async throws -> (found: [FoundSubtitle], pages: Int) {
        var items = query.items(languages: languages, byID: byID)
        if page > 1 { items = (items + [("page", String(page))]).sorted { $0.name < $1.name } }
        let json = try await object(request("subtitles", items: items))
        guard let data = json["data"] as? [Any] else { throw OpenSubtitlesError.unreadable }
        return (data.compactMap { ($0 as? [String: Any]).flatMap(FoundSubtitle.init(json:)) }, json["total_pages"] as? Int ?? 1)
    }

    func logIn(username: String, password: String) async throws -> OpenSubtitlesSession {
        let response = try await answer(request("login", body: ["username": username, "password": password]), maxBytes: Self.answerBytes)
        // Only these two are about the password. A 403 comes from a network
        // that blocks the site or from a turned-away app; taken for a wrong
        // password it would delete the saved account.
        if response.status == 401 || response.status == 400 { throw OpenSubtitlesError.wrongPassword }
        let json = try Self.object(response)
        guard let token = json["token"] as? String, !token.isEmpty else { throw OpenSubtitlesError.unreadable }
        let host = (json["base_url"] as? String)?.lowercased() ?? Self.defaultHost
        let isOwn = URL(string: "https://\(host)/").map { Self.isOwn($0) && $0.host == host } ?? false
        return OpenSubtitlesSession(token: token, host: isOwn ? host : Self.defaultHost)
    }

    func logOut(_ session: OpenSubtitlesSession) async throws {
        _ = try await object(request("logout", method: "DELETE", session: session))
    }

    func allowance(_ session: OpenSubtitlesSession) async throws -> SubtitleAllowance {
        let json = try await object(request("infos/user", session: session))
        guard let data = json["data"] as? [String: Any], let remaining = data["remaining_downloads"] as? Int else {
            throw OpenSubtitlesError.unreadable
        }
        return SubtitleAllowance(remaining: max(0, remaining), allowed: data["allowed_downloads"] as? Int)
    }

    /// Asks for a file's address, which counts as one of today's downloads.
    func link(fileID: Int, session: OpenSubtitlesSession?) async throws -> (link: URL, allowance: SubtitleAllowance?) {
        let request = request("download", body: ["file_id": fileID, "sub_format": "srt"], session: session)
        let response = try await answer(request, maxBytes: Self.answerBytes)
        let json = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any]
        let resetsAt = (json?["reset_time_utc"] as? String).flatMap(Self.date)
        if response.status == 406 || response.status == 407 {
            throw OpenSubtitlesError.limitReached(resetsAt: resetsAt, signedIn: session != nil)
        }
        try Self.check(response.status)
        guard let json else { throw OpenSubtitlesError.unreadable }
        guard let link = (json["link"] as? String).flatMap(URL.init(string:)), Self.isOwn(link) else { throw OpenSubtitlesError.unreadable }
        let allowance = (json["remaining"] as? Int).map { SubtitleAllowance(remaining: max(0, $0), resetsAt: resetsAt) }
        return (link, allowance)
    }

    /// The file itself. Its address needs neither the key nor the account.
    func file(_ link: URL) async throws -> Data {
        guard Self.isOwn(link) else { throw OpenSubtitlesError.unreadable }
        var request = URLRequest(url: link, timeoutInterval: 15)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let response = try await answer(request, maxBytes: BoundedHTTPResource.subtitleBytes)
        try Self.check(response.status)
        return response.data
    }

    // MARK: Plumbing

    private func request(_ path: String, items: [(name: String, value: String)] = [], method: String? = nil,
                         body: [String: Any]? = nil, session: OpenSubtitlesSession? = nil) -> URLRequest {
        var components = URLComponents()
        components.scheme = "https"
        components.host = session?.host ?? Self.defaultHost
        components.path = "/api/v1/\(path)"
        if !items.isEmpty {
            components.percentEncodedQuery = items.map { "\($0.name)=\(Self.encoded($0.value))" }.joined(separator: "&")
        }
        var request = URLRequest(url: components.url!, timeoutInterval: 12)
        request.setValue(apiKey, forHTTPHeaderField: "Api-Key")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let session { request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        return request
    }

    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~,")

    static func encoded(_ value: String) -> String {
        value.split(separator: " ", omittingEmptySubsequences: true)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }
            .joined(separator: "+")
    }

    private func object(_ request: URLRequest) async throws -> [String: Any] {
        try await Self.object(answer(request, maxBytes: Self.answerBytes))
    }

    private static func object(_ response: Response) throws -> [String: Any] {
        try check(response.status)
        guard let json = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any] else { throw OpenSubtitlesError.unreadable }
        return json
    }

    /// One answer, with requests spaced out (they allow five a second). A
    /// "too many requests" wasn't carried out, so it is sent once more.
    private func answer(_ request: URLRequest, maxBytes: Int) async throws -> Response {
        guard isEnabled else { throw OpenSubtitlesError.unavailable }
        try await pace.wait()
        let response = try await send(request, maxBytes)
        guard response.status == 429 else { return response }
        let asked = response.retryAfter.flatMap { $0.isFinite ? $0 : nil } ?? 1
        try await Task.sleep(for: .seconds(min(max(asked, 0), 5)))
        try await pace.wait()
        let second = try await send(request, maxBytes)
        guard second.status != 429 else { throw OpenSubtitlesError.busy }
        return second
    }

    private static func check(_ status: Int) throws {
        switch status {
        case 200..<300: return
        case 401, 403: throw OpenSubtitlesError.refused
        default: throw OpenSubtitlesError.server(status)
        }
    }

    /// "2026-12-26T23:59:59.000Z", with or without the fraction.
    static func date(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}

/// Keeps requests at least so far apart, in the order they came.
private actor RequestPace {
    private let spacing: Duration
    private var next: ContinuousClock.Instant?

    init(spacing: Duration) { self.spacing = spacing }

    func wait() async throws {
        let now = ContinuousClock.now
        let turn = max(now, next ?? now)
        next = turn.advanced(by: spacing)
        if turn > now { try await Task.sleep(until: turn, clock: .continuous) }
    }
}
