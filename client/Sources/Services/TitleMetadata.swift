import Foundation

/// Pure rules for a saved title's release facts: reading external IDs out of
/// a provider's sync data, dating a series from its episode list, the key the
/// Release Date sort orders by, and the retry schedule after failed lookups.
enum TitleMetadata {
    // MARK: External IDs

    struct ExternalIDs: Equatable, Sendable {
        var imdb: String?
        var tmdb: Int?
    }

    /// IMDb and TMDB IDs from `DetailsDto.syncIds`. Providers fill that map
    /// two ways: a plain key (`"imdb": "tt0111161"`), or, through
    /// CloudStream's `addImdbId`/`addTMDbId`, a JSON object stored under one
    /// shared key (`"": "{\"Imdb\":\"tt0111161\",\"Tmdb\":\"278\"}"`). Both
    /// are read; anything that does not look like a real ID is ignored.
    static func externalIDs(from syncIds: [String: String]?) -> ExternalIDs {
        var ids = ExternalIDs()
        guard let syncIds else { return ids }
        func take(key: String, value: String) {
            switch key.lowercased() {
            case "imdb", "imdbid", "imdb_id":
                if ids.imdb == nil { ids.imdb = imdbID(value) }
            case "tmdb", "tmdbid", "tmdb_id":
                if ids.tmdb == nil { ids.tmdb = tmdbID(value) }
            default:
                break
            }
        }
        for (key, value) in syncIds.sorted(by: { $0.key < $1.key }) {
            take(key: key, value: value)
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            for (inner, raw) in object.sorted(by: { $0.key < $1.key }) {
                if let text = raw as? String {
                    take(key: inner, value: text)
                } else if let number = raw as? NSNumber {
                    take(key: inner, value: number.stringValue)
                }
            }
        }
        return ids
    }

    /// "tt" and 5 to 10 digits, else nil.
    static func imdbID(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard value.hasPrefix("tt") else { return nil }
        let digits = value.dropFirst(2)
        guard (5...10).contains(digits.count), digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return value
    }

    static func tmdbID(_ raw: String) -> Int? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...9).contains(value.count), value.allSatisfy({ $0.isASCII && $0.isNumber }),
              let id = Int(value), id > 0 else { return nil }
        return id
    }

    // MARK: Dates

    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    static func date(year: Int, month: Int = 1, day: Int = 1) -> Date? {
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        let components = DateComponents(year: year, month: month, day: day)
        guard let date = calendar.date(from: components),
              calendar.component(.day, from: date) == day else { return nil }
        return date
    }

    static func year(of date: Date) -> Int { calendar.component(.year, from: date) }

    /// "2024-03-08" (TMDB's format) as midnight UTC; nil for anything else.
    static func day(fromISO raw: String?) -> Date? {
        guard let raw else { return nil }
        let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              plausible(year: year) else { return nil }
        return date(year: year, month: month, day: day)
    }

    /// Release years outside this range are typos or placeholders.
    static func plausible(year: Int, now: Date = Date()) -> Bool {
        (1880...(self.year(of: now) + 10)).contains(year)
    }

    /// CloudStream episode dates are Unix milliseconds; some older plugins
    /// put seconds. Anything implausible is dropped.
    static func episodeDate(_ timestamp: Int?) -> Date? {
        guard let timestamp, timestamp > 0 else { return nil }
        let seconds = timestamp > 100_000_000_000 ? Double(timestamp) / 1000 : Double(timestamp)
        let date = Date(timeIntervalSince1970: seconds)
        return plausible(year: year(of: date)) ? date : nil
    }

    /// When a series first aired, read from the first episode the provider
    /// lists (lowest regular season, then episode number), only when that episode is
    /// dated and the date agrees with the provider's year (±1). A later
    /// episode's date is never used, so a list that dates only recent
    /// episodes cannot move the series forward.
    static func firstAired(_ episodes: [EpisodeDto], year: Int?) -> Date? {
        // Specials (season 0) often air out of order; ignore them when the
        // list has regular episodes.
        let regular = episodes.filter { $0.season != 0 }
        let first = (regular.isEmpty ? episodes : regular).min { a, b in
            let lhs = (a.season ?? 1, a.episode ?? Int.max)
            let rhs = (b.season ?? 1, b.episode ?? Int.max)
            return lhs < rhs
        }
        guard let date = episodeDate(first?.date) else { return nil }
        let day = calendar.startOfDay(for: date)
        if let year, abs(self.year(of: day) - year) > 1 { return nil }
        return day
    }

    // MARK: Sorting

    /// What the Release Date sort orders by: the day when known, else the
    /// first of January of the year; nil when neither is known.
    static func releaseKey(date: Date?, year: Int?) -> Date? {
        if let date { return date }
        if let year, year > 0 { return self.date(year: year) }
        return nil
    }

    /// Release Date order: newest first (oldest first when `reversed`),
    /// titles of the same day by name, and titles with neither a date nor a
    /// year last, by name, in either direction. Keys are read once per item.
    static func sortedByRelease<Item>(_ items: [Item], reversed: Bool, key: (Item) -> Date?, title: (Item) -> String,
                                      tieBreak: (Item, Item) -> Bool) -> [Item] {
        items.map { (item: $0, key: key($0), title: title($0)) }
            .sorted { lhs, rhs in
                switch (lhs.key, rhs.key) {
                case let (left?, right?) where left != right: return reversed ? left < right : left > right
                case (.some, nil): return true
                case (nil, .some): return false
                default:
                    let byName = lhs.title.localizedStandardCompare(rhs.title)
                    if byName != .orderedSame { return byName == .orderedAscending }
                    return tieBreak(lhs.item, rhs.item)
                }
            }
            .map(\.item)
    }

    // MARK: Retries

    /// How long a title waits after its `failures`-th failed attempt:
    /// 10 minutes, an hour, 6 hours, a day, then every 3 days.
    static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        switch failures {
        case ...1: return 10 * 60
        case 2: return 60 * 60
        case 3: return 6 * 60 * 60
        case 4: return 24 * 60 * 60
        default: return 3 * 24 * 60 * 60
        }
    }
}
