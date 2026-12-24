import Foundation

/// One title as the recommender sees it: plain values read off the main
/// thread, never a SwiftData model (ADR-0027). Everything here comes from the
/// profile's own store or from pages providers already sent.
struct RecommendationTitle: Sendable, Equatable, Identifiable {
    /// Where the title is known from.
    enum Origin: Sendable, Equatable {
        /// Saved, on a page, played, noted or rated.
        case library
        /// Its page was opened, but it was never saved.
        case visit
        /// On a provider homepage Home has shown; fills in for a small library only.
        case homepage
    }

    /// A place the title can be opened from.
    struct Source: Sendable, Equatable, Hashable {
        let id: String
        let providerName: String
        let providerID: String?
        let url: String
    }

    /// `StoredMediaItem.id` of the title's primary source, or the identity
    /// key of a title that has no saved row.
    let id: String
    var name: String
    var mediaType: String
    var origin: Origin = .library
    /// Sources whose extension is installed, the title's primary first.
    /// Empty: nothing can open it now, so it is never suggested, and still
    /// tells what the user likes.
    var sources: [Source] = []

    // What the title is.
    var year: Int?
    var releaseDate: Date?
    var runtimeMinutes: Int?
    var genres: [String] = []
    var people: [String] = []
    var plot: String?
    /// 0 to 100, as providers report it.
    var score: Int?
    var contentRating: String?
    var posterURL: String?
    var posterHeaders: [String: String]?
    var backdropURL: String?
    var logoURL: String?
    /// `TitleKey.storage` of the titles its provider lists as similar.
    var similar: [String] = []
    /// The plot's sentence vector (`PlotVectors`); empty when there is none.
    var vector: [Int8] = []

    // What the user did with it.
    var status: WatchType?
    var isFavorite = false
    /// 1 to 5; 0 is unrated.
    var rating = 0
    var savedAt: Date?
    /// Last play, status, rating or note change.
    var lastActivity: Date?
    var watchedEpisodes = 0
    var startedEpisodes = 0
    var filmWatched = false
    /// How far the current film or episode is, when its length is known.
    var progress: Double?
    var hasResumePoint = false
    var positionLabel: String?
    var newEpisodes = 0
    /// Every episode its provider lists has been watched.
    var isCaughtUp = false
    var pages: [Page] = []
    var hasNote = false
    var stills = 0
    var hasCustomPoster = false
    var isDownloaded = false
    var opens = 0
    var lastOpened: Date?
    /// How often it was suggested on days before today, fading over two weeks.
    var exposure: Double = 0
    var isDismissed = false

    struct Page: Sendable, Equatable, Hashable {
        let id: String
        let name: String
        let addedAt: Date
    }

    var isFilm: Bool { TitleKey.family(of: mediaType) == "movie" }
    var key: TitleKey { TitleKey(name: name, mediaType: mediaType, year: year) }
    var logoTitle: TitleLogos.Title { TitleLogos.Title(id: id, name: name, mediaType: mediaType, year: year) }

    /// Nothing left to watch: a film seen, a show filed as Completed or
    /// watched to its last episode.
    var isFinished: Bool { status == .completed || (isFilm ? filmWatched : isCaughtUp) }
}

/// Tells one title from another across providers: the same normalised name
/// and kind, and a year that agrees within one when both are known.
struct TitleKey: Hashable, Sendable {
    /// "normalised name|family"
    let text: String
    let year: Int?

    init(name: String, mediaType: String, year: Int?) {
        text = Self.normalized(name) + "|" + (Self.family(of: mediaType) ?? "other")
        self.year = year.flatMap { $0 > 0 ? $0 : nil }
    }

    /// "name|family|year", or "name|family|" without a year.
    init?(storage: String) {
        let parts = storage.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty else { return nil }
        text = parts[0] + "|" + parts[1]
        year = Int(parts[2])
    }

    var storage: String { "\(text)|\(year.map(String.init) ?? "")" }
    var isUsable: Bool { !text.hasPrefix("|") }
    /// The normalised name alone.
    var name: String { String(text.prefix { $0 != "|" }) }

    func matches(_ other: TitleKey) -> Bool {
        guard text == other.text, isUsable else { return false }
        guard let year, let otherYear = other.year else { return true }
        return abs(year - otherYear) <= 1
    }

    static func family(of mediaType: String) -> String? {
        switch mediaType.lowercased() {
        case "movie", "animemovie", "anime movie": return "movie"
        case "tvseries", "series", "anime", "ova", "cartoon", "asiandrama", "documentary": return "series"
        default: return nil
        }
    }

    /// Case, accents, punctuation and a trailing "(2009)" do not tell titles apart.
    static func normalized(_ title: String) -> String {
        let folded = title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
        var words = folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        if words.count > 1, let last = words.last, last.count == 4, let year = Int(last), (1900...2100).contains(year) {
            words.removeLast()
        }
        return words.joined(separator: " ")
    }

    /// What the parts of a series of films share: "dune" for "Dune: Part
    /// Two", "john wick" for "John Wick 4". nil when the name is too short to
    /// tell, so two unrelated "It" titles are not taken for one.
    static func franchise(of name: String) -> String? {
        let head = name.split(whereSeparator: { $0 == ":" || $0 == "–" || $0 == "—" }).first.map(String.init) ?? name
        var words = normalized(head).split(separator: " ").map(String.init)
        while let last = words.last, words.count > 1,
              Int(last) != nil || ["ii", "iii", "iv", "v", "vi", "vii", "viii", "ix", "x"].contains(last)
                || ["part", "chapter", "volume", "vol", "season"].contains(last) {
            words.removeLast()
        }
        let joined = words.joined(separator: " ")
        return joined.count >= 4 ? joined : nil
    }
}

/// Why a title is suggested, in the words a card shows.
enum PickReason: Sendable, Hashable {
    case newEpisodes(Int)
    /// Started and left; the label is where, when known.
    case leftOff(String?)
    case becauseOf(String)
    case downloaded
    case savedLongAgo(Date)
    case onPage(String)
    case favorite
    case openedBefore(Date)
    case genre(String)
    case watchAgain
    case homepage(String)

    /// Reasons of one kind count as the same when a hero is put together.
    var kind: Int {
        switch self {
        case .newEpisodes: 0
        case .leftOff: 1
        case .becauseOf: 2
        case .downloaded: 3
        case .savedLongAgo: 4
        case .onPage: 5
        case .favorite: 6
        case .openedBefore: 7
        case .genre: 8
        case .watchAgain: 9
        case .homepage: 10
        }
    }

    func text(now: Date, calendar: Calendar = .current) -> String {
        switch self {
        case .newEpisodes(let count): count == 1 ? "1 new episode" : "\(count) new episodes"
        case .leftOff(let label): label.map { "You left off at \($0)" } ?? "You started this"
        case .becauseOf(let name): "Because you liked \(name)"
        case .downloaded: "Downloaded, not watched yet"
        case .savedLongAgo(let date): "Saved \(Self.ago(date, now: now, calendar: calendar))"
        case .onPage(let name): "On your \(name) page"
        case .favorite: "A favorite you haven't watched"
        case .openedBefore(let date): "You looked at this \(Self.ago(date, now: now, calendar: calendar))"
        case .genre(let name): "\(name) from your library"
        case .watchAgain: "Worth another watch"
        case .homepage(let provider): "On \(provider)"
        }
    }

    /// "5 days ago", "3 months ago", "2 years ago": whole units, never "0".
    static func ago(_ date: Date, now: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date, to: now)
        func phrase(_ count: Int, _ unit: String) -> String { count == 1 ? "a \(unit) ago" : "\(count) \(unit)s ago" }
        if let years = parts.year, years > 0 { return phrase(years, "year") }
        if let months = parts.month, months > 0 { return phrase(months, "month") }
        let days = parts.day ?? 0
        if days >= 14 { return phrase(days / 7, "week") }
        return days < 1 ? "today" : phrase(days, "day")
    }
}

/// One suggested title with the reason shown for it.
struct HomePick: Sendable, Equatable, Identifiable {
    let title: RecommendationTitle
    let reason: PickReason?
    var id: String { title.id }

    /// "Movie · Science Fiction · Drama · 2h 35m", for the hero.
    var facts: [String] {
        var parts = [MediaTypeDisplay.name(for: title.mediaType)]
        if let year = title.year { parts.append(String(year)) }
        parts += title.genres.prefix(2).map(GenreNames.display)
        if title.isFilm, let minutes = title.runtimeMinutes { parts.append(MediaTypeDisplay.duration(minutes: minutes)) }
        return parts
    }
}

/// A row of suggestions on Home.
struct HomeRow: Sendable, Equatable, Identifiable {
    enum Kind: Sendable, Hashable {
        case topPicks
        case newEpisodes
        case pickUpAgain
        case becauseYouLiked(id: String, name: String)
        case page(id: String, name: String)
        case genre(String)
        case savedLongAgo
        case shortFilms
        case watchAgain

        var title: String {
            switch self {
            case .topPicks: "Picked for You"
            case .newEpisodes: "New Episodes"
            case .pickUpAgain: "Pick Up Again"
            case .becauseYouLiked(_, let name): "Because You Liked \(name)"
            case .page(_, let name): "Waiting on \(name)"
            case .genre(let name): "\(GenreNames.display(name)) from Your Library"
            case .savedLongAgo: "Saved a While Ago"
            case .shortFilms: "Under 100 Minutes"
            case .watchAgain: "Worth Another Watch"
            }
        }
    }

    let kind: Kind
    var picks: [HomePick]
    var id: Kind { kind }
}

/// What Home shows above and below Continue Watching.
struct HomePlan: Sendable, Equatable {
    /// Local day the plan was made for: it keeps its order until the next one.
    var day = 0
    var hero: [HomePick] = []
    var rows: [HomeRow] = []

    var isEmpty: Bool { hero.isEmpty && rows.isEmpty }
    var ids: Set<String> { Set(hero.map(\.id)).union(rows.flatMap { $0.picks.map(\.id) }) }

    /// This plan arranged so that what `shown` already had stays in its
    /// place: during a day only titles that no longer qualify leave (watched,
    /// removed, dismissed), and new ones fill the gaps at the end. Home never
    /// reshuffles under the pointer because a rating or a background check
    /// moved a score.
    /// - Parameter current: the up-to-date pick of a title that still
    ///   qualifies, else nil.
    func settled(after shown: HomePlan, heroLimit: Int, themeLimit: Int, minimumRow: (HomeRow.Kind) -> Int,
                 current: (String) -> HomePick?) -> HomePlan {
        guard shown.day == day, !shown.isEmpty else { return self }
        var used = Set<String>()
        func kept(_ picks: [HomePick]) -> [HomePick] {
            picks.compactMap { pick in
                guard let fresh = current(pick.id), !used.contains(pick.id) else { return nil }
                used.insert(pick.id)
                // The reason stays too, unless it stopped being true.
                return HomePick(title: fresh.title, reason: pick.reason?.kind == fresh.reason?.kind ? fresh.reason : pick.reason)
            }
        }
        var result = HomePlan(day: day)
        result.hero = kept(shown.hero)
        var rows = shown.rows.map { HomeRow(kind: $0.kind, picks: kept($0.picks)) }
        for pick in hero where result.hero.count < min(heroLimit, hero.count) && !used.contains(pick.id) {
            used.insert(pick.id)
            result.hero.append(pick)
        }
        for index in rows.indices {
            guard let fresh = self.rows.first(where: { $0.kind == rows[index].kind }) else { continue }
            let room = max(0, fresh.picks.count - rows[index].picks.count)
            let added = fresh.picks.filter { !used.contains($0.id) }.prefix(room)
            used.formUnion(added.map(\.id))
            rows[index].picks += added
        }
        rows.removeAll { $0.picks.count < minimumRow($0.kind) }
        for row in self.rows where !rows.contains(where: { $0.kind == row.kind }) {
            let isTheme = row.kind != .topPicks
            guard !isTheme || rows.filter({ $0.kind != .topPicks }).count < themeLimit else { continue }
            let picks = row.picks.filter { !used.contains($0.id) }
            guard picks.count >= minimumRow(row.kind) else { continue }
            used.formUnion(picks.map(\.id))
            if isTheme { rows.append(HomeRow(kind: row.kind, picks: picks)) } else { rows.insert(HomeRow(kind: row.kind, picks: picks), at: 0) }
        }
        result.rows = rows
        return result
    }
}
