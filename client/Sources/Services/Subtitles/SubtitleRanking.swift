import Foundation

/// OpenSubtitles' language codes for the app's own.
enum SubtitleLanguage {
    /// Languages it splits into written variants, or names differently.
    private static let codes: [String: [String]] = [
        "pt": ["pt-br", "pt-pt"],
        "zh": ["zh-cn", "zh-tw", "ze"],
        "nb": ["no"], "nn": ["no"],
        "fil": ["tl"],
    ]

    static func codes(for languages: [String]) -> [String] {
        var seen = Set<String>()
        return languages.compactMap(LanguageMatcher.code)
            .flatMap { codes[$0] ?? [$0] }
            .filter { seen.insert($0).inserted }
    }

    static func name(_ code: String) -> String {
        if code == "ze" { return "Chinese and English" }
        return Locale.current.localizedString(forIdentifier: code) ?? code.uppercased()
    }

    /// The part of a code a file name carries: two or three letters.
    static func fileTag(_ code: String) -> String {
        let head = code.lowercased().prefix { $0.isASCII && $0.isLetter }
        if head == "ze" { return "zh" }
        return (2...3).contains(head.count) ? String(head) : "und"
    }
}

/// The order in which found subtitles are offered: the user's languages first,
/// then those made for a release like the one playing, then the ones people
/// trust. Subtitles made by a machine come last whatever their language.
enum SubtitleRanking {
    static func sorted(_ found: [FoundSubtitle], languages: [String], source: String, title: String) -> [FoundSubtitle] {
        var seen = Set<Int>()
        let order = SubtitleLanguage.codes(for: languages)
        let playing = Release(source, title: title)
        return found.filter { seen.insert($0.fileID).inserted }.enumerated().map { offset, subtitle in
            (subtitle: subtitle, offset: offset,
             language: order.firstIndex(of: subtitle.language) ?? order.count,
             likeness: Release(subtitle.release, title: title).likeness(to: playing))
        }.sorted { a, b in
            if a.subtitle.isMachineMade != b.subtitle.isMachineMade { return !a.subtitle.isMachineMade }
            if a.language != b.language { return a.language < b.language }
            if a.subtitle.isForeignPartsOnly != b.subtitle.isForeignPartsOnly { return !a.subtitle.isForeignPartsOnly }
            if a.likeness != b.likeness { return a.likeness > b.likeness }
            if a.subtitle.isTrusted != b.subtitle.isTrusted { return a.subtitle.isTrusted }
            if a.subtitle.downloads != b.subtitle.downloads { return a.subtitle.downloads > b.subtitle.downloads }
            return a.offset < b.offset
        }.map(\.subtitle)
    }

    /// Whether a subtitle is for this very title, for a search that only had
    /// a name. A search by ID can't be wrong about that.
    static func isSure(_ subtitle: FoundSubtitle, for query: SubtitleQuery) -> Bool {
        guard LibraryStore.normalizedTitle(subtitle.title) == LibraryStore.normalizedTitle(query.title) else { return false }
        if query.isSeries { return subtitle.season == (query.season ?? 1) && subtitle.episode == query.episode && query.episode != nil }
        guard let wanted = query.year, let year = subtitle.year else { return false }
        return abs(wanted - year) <= 1
    }

    /// What a release name says about the picture it was timed to.
    struct Release: Equatable {
        private(set) var origin: String?
        private(set) var height: String?
        private(set) var editions: Set<String> = []
        private(set) var others: Set<String> = []

        private static let origins: [String: String] = [
            "bluray": "disc", "bdrip": "disc", "brrip": "disc", "remux": "disc", "bdremux": "disc", "bd": "disc",
            "web": "web", "webdl": "web", "webrip": "web", "hdrip": "web",
            "hdtv": "tv", "pdtv": "tv", "tvrip": "tv",
            "dvdrip": "dvd", "dvd": "dvd", "dvdscr": "dvd",
            "cam": "cinema", "hdcam": "cinema", "telesync": "cinema", "hdts": "cinema",
        ]
        private static let heights: Set<String> = ["480p", "576p", "720p", "1080p", "1440p", "2160p", "4k"]
        private static let editionWords: Set<String> = ["extended", "unrated", "uncut", "theatrical", "directors", "remastered", "imax", "redux"]

        init(_ name: String, title: String) {
            var text = name.removingPercentEncoding ?? name
            text = text.lowercased().replacingOccurrences(of: "blu-ray", with: "bluray").replacingOccurrences(of: "web-dl", with: "webdl")
                .replacingOccurrences(of: "director's", with: "directors")
            let titleWords = Set(LibraryStore.normalizedTitle(title).split(separator: " ").map(String.init))
            for word in text.components(separatedBy: CharacterSet.alphanumerics.inverted) where word.count > 1 && !titleWords.contains(word) {
                if let found = Self.origins[word] { origin = origin ?? found }
                else if Self.heights.contains(word) { height = height ?? (word == "4k" ? "2160p" : word) }
                else if Self.editionWords.contains(word) { editions.insert(word) }
                else if Int(word) == nil { others.insert(word) }
            }
        }

        /// Higher is more alike. The origin decides most: a disc and a web
        /// release often start at different moments.
        func likeness(to playing: Release) -> Int {
            var score = 0
            if let origin, let theirs = playing.origin { score += origin == theirs ? 8 : -4 }
            if let height, height == playing.height { score += 2 }
            // Another cut has other scenes. Known only when the source says something of itself.
            if playing.origin != nil || playing.height != nil || !playing.editions.isEmpty {
                score -= 3 * editions.symmetricDifference(playing.editions).count
            }
            return score + min(4, others.intersection(playing.others).count)
        }
    }
}
