import Foundation

/// Where a found subtitle goes: a film or an episode, as the player or the
/// Downloads list has it.
struct SubtitleTarget: Equatable, Sendable {
    var query: SubtitleQuery
    /// Names the film or episode for saved files.
    var key: String
    /// What is known about the video's release: file and source names.
    var source = ""
    /// The downloaded video the file belongs beside.
    var video: URL? = nil
    /// "Title — S1, E2", for the window.
    var label: String
}

extension SubtitleTarget {
    /// The same for a title whatever source plays it.
    @MainActor
    static func key(_ session: PlayerViewModel.Session) -> String {
        LibraryStore.itemID(for: session.details) + "|" + session.episodeLabel
    }

    @MainActor
    init(_ session: PlayerViewModel.Session) {
        let link = session.links.indices.contains(session.selectedLinkIndex) ? session.links[session.selectedLinkIndex] : nil
        let video = session.localResource.map { URL(fileURLWithPath: $0.url) }
        self.init(query: Self.query(details: session.details, season: session.episode?.season, episode: session.episode?.episode,
                                    label: session.episodeLabel, facts: LibraryStore.shared.subtitleFacts(for: session.details)),
                  key: Self.key(session),
                  source: video?.lastPathComponent ?? [link?.name, link.flatMap { URL(string: $0.url)?.lastPathComponent }].compactMap { $0 }.joined(separator: " "),
                  video: video,
                  label: Self.label(session.details.name, session.episodeLabel))
    }

    @MainActor
    init(_ record: DownloadRecord) {
        let details = LibraryStore.details(ofDownload: record)
        self.init(query: Self.query(details: details, season: nil, episode: nil, label: record.episodeLabel,
                                    facts: LibraryStore.shared.subtitleFacts(for: details)),
                  key: LibraryStore.itemID(for: details) + "|" + record.episodeLabel,
                  source: record.destinationURL.lastPathComponent, video: record.destinationURL,
                  label: Self.label(record.title, record.episodeLabel))
    }

    static func label(_ title: String, _ episode: String) -> String {
        episode.isEmpty || episode == "Movie" ? title : "\(title) — \(episode)"
    }

    /// What the library and the provider know about a title.
    struct Facts: Equatable, Sendable {
        var mediaType: String
        var year: Int? = nil
        var tmdbID: Int? = nil
        var imdbID: String? = nil
    }

    static func query(details: DetailsDto, season: Int?, episode: Int?, label: String, facts: Facts) -> SubtitleQuery {
        let numbers = Self.numbers(label)
        let name = Self.searchName(details.name)
        let isSeries = LibraryStore.typeFamily(facts.mediaType) != "movie" && (episode ?? numbers.episode) != nil
        return SubtitleQuery(title: name.title, year: facts.year, imdbID: facts.imdbID, tmdbID: facts.tmdbID, isSeries: isSeries,
                             season: isSeries ? season ?? numbers.season ?? name.season : nil,
                             episode: isSeries ? episode ?? numbers.episode : nil)
    }

    /// "S1, E2" and "Episode 2", as the app writes them (`PlayerViewModel.episodeLabel`).
    static func numbers(_ label: String) -> (season: Int?, episode: Int?) {
        if let match = label.wholeMatch(of: /S(\d+), E(\d+)/) { return (Int(match.1), Int(match.2)) }
        if let match = label.wholeMatch(of: /Episode (\d+)/) { return (nil, Int(match.1)) }
        return (nil, nil)
    }

    /// A provider's title without what it adds: "Name (Dub) Season 2" is
    /// "Name", season 2.
    static func searchName(_ raw: String) -> (title: String, season: Int?) {
        var title = raw.replacing(/[\(\[][^\)\]]*[\)\]]/, with: " ")
        var season: Int?
        if let match = title.firstMatch(of: /\b[Ss]eason (\d{1,2})\b/), match.range.lowerBound > title.startIndex {
            season = Int(match.1)
            title.removeSubrange(match.range)
        }
        title = title.split(whereSeparator: \.isWhitespace).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " -–:|"))
        return (title.isEmpty ? raw : title, season)
    }
}

extension PlayerViewModel {
    /// The subtitle languages that should be on by now and that no track has:
    /// what the automatic search looks for. Empty when subtitles are off.
    var missingSubtitleLanguages: [String] {
        let preferences = UserPreferences.shared
        let wanted = TrackSelectionPolicy.languages(remembered: titlePrefs, preferredSubtitleLanguages: preferences.preferredSubtitleLanguages,
                                                    autoSelectSubtitles: preferences.autoSelectSubtitles).subtitles
        let isThere = wanted.contains { language in
            subtitleTracks.contains { LanguageMatcher.matches($0.lang, language) || LanguageMatcher.matches($0.title, language) }
        }
        return isThere ? [] : wanted
    }
}
