import Foundation

/// Genre names as one vocabulary: providers write "Sci-Fi", "Science
/// Fiction" and "Sci-Fi & Fantasy" for overlapping things.
enum GenreNames {
    private static let synonyms: [String: [String]] = [
        "sci-fi": ["science fiction"], "scifi": ["science fiction"], "sci fi": ["science fiction"], "sf": ["science fiction"],
        "science-fiction": ["science fiction"], "sci-fi & fantasy": ["science fiction", "fantasy"],
        "sci-fi and fantasy": ["science fiction", "fantasy"], "action & adventure": ["action", "adventure"],
        "action and adventure": ["action", "adventure"], "war & politics": ["war", "politics"],
        "kids": ["family"], "children": ["family"], "kids & family": ["family"], "family film": ["family"],
        "animated": ["animation"], "cartoon": ["animation"], "cartoons": ["animation"],
        "biopic": ["biography"], "biographical": ["biography"], "historical": ["history"],
        "musical": ["music"], "romcom": ["romance", "comedy"], "rom-com": ["romance", "comedy"],
        "romantic comedy": ["romance", "comedy"], "romantic": ["romance"], "suspense": ["thriller"],
        "thrillers": ["thriller"], "comedies": ["comedy"], "dramas": ["drama"], "documentaries": ["documentary"],
        "docuseries": ["documentary"], "reality-tv": ["reality"], "reality tv": ["reality"], "sports": ["sport"],
        "super power": ["superhero"], "superheroes": ["superhero"], "k-drama": ["korean drama", "drama"],
        "kdrama": ["korean drama", "drama"], "slice-of-life": ["slice of life"],
    ]

    /// Site labels that say nothing about what a title is like.
    private static let noise: Set<String> = [
        "movie", "movies", "film", "films", "series", "tv", "tv series", "tv show", "tv shows", "tv movie", "show", "episode",
        "hd", "full hd", "4k", "uhd", "cam", "bluray", "web-dl", "webrip", "hdrip", "720p", "1080p", "2160p", "480p",
        "new", "latest", "popular", "trending", "featured", "top", "all", "other", "others", "unknown", "n/a", "none",
        "sub", "dub", "subbed", "dubbed", "completed", "ongoing", "uncategorized", "dual audio", "english", "vod",
    ]

    static let maximumPerTitle = 8

    static func normalized(_ raw: [String]) -> [String] {
        var result: [String] = []
        func add(_ name: String) {
            if !result.contains(name), result.count < maximumPerTitle { result.append(name) }
        }
        for tag in raw {
            let whole = clean(tag)
            if let known = synonyms[whole] { known.forEach(add); continue }
            for part in whole.split(whereSeparator: { $0 == "," || $0 == "/" || $0 == "|" || $0 == ";" }) {
                let name = clean(String(part))
                if let known = synonyms[name] { known.forEach(add); continue }
                guard (2...32).contains(name.count), !noise.contains(name),
                      !name.contains(where: \.isNumber), name.contains(where: \.isLetter) else { continue }
                add(name)
            }
        }
        return result
    }

    private static func clean(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// "Science Fiction" for "science fiction".
    static func display(_ name: String) -> String {
        name.split(separator: " ").map { word in
            ["of", "and", "the"].contains(word) ? String(word) : word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }
}

/// The words of a plot that can tell titles apart.
enum PlotWords {
    static let maximumPerTitle = 14
    /// Enough of a plot to know what it is about.
    static let maximumLength = 700

    private static let common: Set<String> = Set("""
    about above across after again against almost alone along already also although always among another anyone anything \
    around away back based became because become becomes been before begin begins behind being below best better between beyond \
    both bring brings called came cannot come comes could days decides despite different does doing done down during each \
    early either else embarks ends enough episode even ever every everyone everything face faces falls film final finally find \
    finds first five follow following follows force forced forces former found four friend friends from gets give given gives \
    goes going good great group have having help helps here hers herself himself home however inside instead into itself journey \
    just keep know known last late later lead leading leads learn learns leave leaves left life like little live lives living \
    long look looking lose made make makes making many meet meets might more most mother movie much must named need needs never \
    next night nothing once only onto other others over part people person place plans plot point quickly real really remain \
    right same season seems sees seen series several shall she should show shows since single some somehow someone something \
    soon sets start starts still stop story struggle such sudden suddenly take taken takes taking tell tells than that their \
    them themselves then there these they thing things this those though three through time together took toward towards tries \
    true trying turn turned turns under unexpected unless until upon very want wants watch ways well were what when where \
    whether which while whole whom whose will with within without woman women work works world would year years young your
    """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// Words of at least four letters, lowercased and without accents, with
    /// how often each occurs.
    static func counts(_ plot: String?) -> [String: Int] {
        guard let plot, !plot.isEmpty else { return [:] }
        let folded = plot.prefix(maximumLength).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
        var counts: [String: Int] = [:]
        for raw in folded.split(whereSeparator: { !$0.isLetter }) where raw.count >= 4 {
            var word = String(raw)
            if word.count > 4, word.hasSuffix("s"), !word.hasSuffix("ss") { word.removeLast() }
            guard !common.contains(word), !common.contains(String(raw)) else { continue }
            counts[word, default: 0] += 1
        }
        return counts
    }
}

/// How two titles are compared: named features in groups, each group a unit
/// vector worth a fixed share, so a long plot never drowns out the genre.
enum FeatureGroup: Int, CaseIterable, Sendable {
    case genre, word, person, kind, decade, length

    var weight: Float {
        switch self {
        case .genre: 0.50
        case .word: 0.18
        case .person: 0.14
        case .kind: 0.08
        case .decade: 0.07
        case .length: 0.03
        }
    }

    /// Rare shared things say more than common ones; these groups are too
    /// coarse for that.
    var usesRarity: Bool { self == .genre || self == .word || self == .person }
}

enum TitleFeatures {
    static let maximumPeople = 10

    /// The features of a title by group, before weighting.
    static func extract(_ title: RecommendationTitle) -> [FeatureGroup: [(String, Float)]] {
        var features: [FeatureGroup: [(String, Float)]] = [:]
        let genres = GenreNames.normalized(title.genres)
        if !genres.isEmpty { features[.genre] = genres.map { ($0, 1) } }
        let people = title.people.prefix(maximumPeople).enumerated().compactMap { index, name -> (String, Float)? in
            let key = TitleKey.normalized(name)
            // The first names on a bill count for more than the last.
            return key.isEmpty ? nil : (key, 1 / Float(1 + index / 3))
        }
        if !people.isEmpty { features[.person] = people }
        let words = PlotWords.counts(title.plot).map { ($0.key, 1 + log(Float($0.value))) }
        if !words.isEmpty { features[.word] = words }
        let kind = title.mediaType.lowercased().replacingOccurrences(of: " ", with: "")
        var kinds: [(String, Float)] = []
        if let family = TitleKey.family(of: title.mediaType) { kinds.append((family, 1)) }
        if ["anime", "animemovie", "ova"].contains(kind) { kinds.append(("japanese animation", 1.4)) }
        else if ["asiandrama", "documentary", "cartoon"].contains(kind) { kinds.append((kind, 1.2)) }
        if !kinds.isEmpty { features[.kind] = kinds }
        if let year = title.year, year > 1880 {
            // Neighbouring decades overlap: 1999 and 2001 are close.
            let position = Float(year) / 10
            let lower = floor(position), share = position - lower
            features[.decade] = [("\(Int(lower))", 1 - share), ("\(Int(lower) + 1)", share)].filter { $0.1 > 0 }
        }
        if title.isFilm, let minutes = title.runtimeMinutes, minutes > 0 {
            features[.length] = [(minutes < 95 ? "short" : minutes < 130 ? "medium" : "long", 1)]
        }
        return features
    }
}
