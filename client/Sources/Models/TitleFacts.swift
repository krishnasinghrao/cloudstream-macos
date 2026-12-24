import Foundation
import SwiftData

/// What a title's provider page says it is: genres, cast, plot and the titles
/// it lists as similar. Kept so recommendations can compare titles without
/// loading a page (ADR-0027). Additive schema: every field has a default, so
/// existing stores migrate lightweight. Not part of backups: opening a title,
/// or the background fill, collects it again.
@Model
final class TitleFacts {
    /// `StoredMediaItem.id`, or the identity key of a title that was opened
    /// and never saved (`TitleSignal`).
    @Attribute(.unique) var itemID: String = ""
    /// One name per line.
    var genreList: String = ""
    var peopleList: String = ""
    var plot: String?
    /// 0 to 100.
    var score: Int?
    var contentRating: String?
    var backdropURL: String?
    var logoURL: String?
    /// The logo TMDB has, as a file path (`TitleLogos`); empty when it had
    /// none at `tmdbLogoAt`, nil when it was not asked.
    var tmdbLogoPath: String?
    var tmdbLogoAt: Date?
    /// The provider's word: "Ongoing" or "Completed".
    var showStatus: String?
    /// `TitleKey.storage` of each title the provider lists as similar.
    var similarList: String = ""
    /// The plot as a sentence vector, one signed byte per number
    /// (`PlotEmbedder`); nil until made, empty when it can't be.
    var plotVector: Data?
    var updatedAt: Date = Date()

    init(itemID: String) { self.itemID = itemID }

    var genres: [String] { Self.lines(genreList) }
    var people: [String] { Self.lines(peopleList) }
    var similar: [String] { Self.lines(similarList) }

    static func lines(_ text: String) -> [String] { text.split(separator: "\n").map(String.init) }

    static func list(_ values: [String], limit: Int) -> String {
        values.lazy.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.count <= 200 }.prefix(limit).joined(separator: "\n")
    }
}

/// The parts of a provider page `TitleFacts` keeps, cut to size.
struct ProviderFacts: Equatable, Sendable {
    var genreList = ""
    var peopleList = ""
    var plot: String?
    var score: Int?
    var contentRating: String?
    var backdropURL: String?
    var logoURL: String?
    var showStatus: String?
    var similarList = ""

    static let maximumSimilar = 24
    static let maximumPlot = 1000

    /// nil for a preview made from a card or a saved row, which knows none of this.
    init?(_ details: DetailsDto) {
        guard details.type != "Download", !details.tags.isEmpty || !details.actors.isEmpty || !(details.plot ?? "").isEmpty else { return nil }
        func text(_ raw: String?, limit: Int) -> String? {
            guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return String(value.prefix(limit))
        }
        genreList = TitleFacts.list(details.tags, limit: 16)
        peopleList = TitleFacts.list(details.actors.map(\.name), limit: TitleFeatures.maximumPeople)
        plot = text(HTMLStringSanitizer.sanitize(details.plot), limit: Self.maximumPlot)
        score = details.score.flatMap { (1...100).contains($0) ? $0 : nil }
        contentRating = text(details.contentRating, limit: 40)
        backdropURL = details.backgroundPosterUrl == details.posterUrl ? nil : text(details.backgroundPosterUrl, limit: 4000)
        logoURL = text(details.logoUrl, limit: 4000)
        showStatus = text(details.showStatus, limit: 40)
        similarList = TitleFacts.list((details.recommendations ?? []).map {
            TitleKey(name: $0.name, mediaType: $0.type, year: $0.year).storage
        }, limit: Self.maximumSimilar)
    }

    /// Writes what changed; a fact the page left out this time stays. Returns
    /// whether anything did.
    @discardableResult
    func apply(to row: TitleFacts, at date: Date) -> Bool {
        var changed = false
        func set(_ field: ReferenceWritableKeyPath<TitleFacts, String>, _ value: String) {
            if !value.isEmpty, row[keyPath: field] != value { row[keyPath: field] = value; changed = true }
        }
        func set<T: Equatable>(_ field: ReferenceWritableKeyPath<TitleFacts, T?>, _ value: T?) {
            if let value, row[keyPath: field] != value { row[keyPath: field] = value; changed = true }
        }
        set(\.genreList, genreList)
        set(\.peopleList, peopleList)
        set(\.similarList, similarList)
        if let plot, row.plot != plot {
            row.plot = plot
            // The vector was made from the old words.
            row.plotVector = nil
            changed = true
        }
        set(\.score, score)
        set(\.contentRating, contentRating)
        set(\.backdropURL, backdropURL)
        set(\.logoURL, logoURL)
        set(\.showStatus, showStatus)
        if changed { row.updatedAt = date }
        return changed
    }
}

/// What the user did around a title that its library row does not hold: how
/// often its page was opened, how often it was suggested, and that they don't
/// want it suggested. Local only, not in backups (ADR-0027).
@Model
final class TitleSignal {
    /// `StoredMediaItem.id`, or the identity key of a title never saved.
    @Attribute(.unique) var itemID: String = ""
    var opens: Int = 0
    var lastOpened: Date?
    /// Days it was suggested, older ones fading; `shownDay` is the last
    /// (`RecommendationEngine.day`) and counts for one in full.
    var shownScore: Double = 0
    var shownDay: Int = 0
    var shownAt: Date?
    var dismissedAt: Date?
    // Enough to show the title again when it was never saved.
    var name: String = ""
    var mediaType: String = ""
    var year: Int?
    var runtimeMinutes: Int?
    var posterURL: String?
    /// JSON object of the headers its poster needs; empty when none.
    var posterHeadersData: String = ""
    var providerName: String = ""
    var providerID: String?
    var url: String = ""

    init(itemID: String) { self.itemID = itemID }

    /// Half of a past suggestion is forgotten after two weeks.
    static let shownHalfLife: TimeInterval = 14 * 24 * 60 * 60

    static func faded(_ score: Double, since date: Date?, now: Date) -> Double {
        guard let date else { return 0 }
        return score * pow(0.5, max(0, now.timeIntervalSince(date)) / shownHalfLife)
    }

    /// Suggestions on days before `day`: today's never change today's order.
    func exposure(day: Int, now: Date) -> Double {
        shownDay == day ? max(0, shownScore - 1) : Self.faded(shownScore, since: shownAt, now: now)
    }

    /// Counts a day's first showing; false when today was counted already.
    func markShown(day: Int, now: Date) -> Bool {
        guard shownDay != day else { return false }
        shownScore = Self.faded(shownScore, since: shownAt, now: now) + 1
        shownDay = day
        shownAt = now
        return true
    }

    var posterHeaders: [String: String]? {
        guard !posterHeadersData.isEmpty else { return nil }
        return try? JSONDecoder().decode([String: String].self, from: Data(posterHeadersData.utf8))
    }

    static func encodedHeaders(_ headers: [String: String]?) -> String {
        guard let headers, !headers.isEmpty, let data = try? JSONEncoder().encode(headers) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
