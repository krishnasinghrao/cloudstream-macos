import Foundation

/// The rows of the player's audio and quality menus, made from the links a
/// title has and the tracks of the file that plays.
///
/// A source may offer one link for each language and quality. Every sound is
/// listed once under Audio, wherever it comes from, and every quality once
/// under Quality, for the sound that plays.
struct LinkMenu: Equatable {
    enum Sound: Hashable, Sendable {
        /// A track of the file that plays.
        case track(Int64)
        /// Other links: hearing it takes another source.
        case version(LinkFacts.Version)
    }

    struct SoundRow: Identifiable, Equatable {
        let id: Sound
        let title: String
    }

    enum Quality: Hashable, Sendable {
        case automatic
        /// The links of this height; 0 for those that don't say.
        case link(Int)
        /// A quality inside the stream that plays, by its bandwidth.
        case stream(Int)
    }

    struct QualityRow: Identifiable, Equatable {
        let id: Quality
        let title: String
    }

    struct SourceRow: Identifiable, Equatable {
        /// The index of the link it stands for, in the session.
        let id: Int
        let title: String
    }

    var sounds: [SoundRow] = []
    var sound: Sound?
    /// Empty when there is nothing to choose.
    var qualities: [QualityRow] = []
    /// Nil when the source was picked by hand and no row stands for it.
    var quality: Quality? = .automatic
    var sources: [SourceRow] = []
    var source = 0

    /// What the player knows besides its links.
    struct Playing {
        var tracks: [MpvTrack] = []
        var activeTrack: Int64?
        /// The qualities inside the stream, the best first, as (bandwidth, name).
        var streamQualities: [(bandwidth: Int, label: String)] = []
        var streamQuality: Int?
        var pickedStreamQuality: Int?
        /// The user chose this source by hand.
        var isPicked = false
    }

    init(links: [StreamLinkDto], selected: Int, playing: Playing, preferences: SourcePreferences, note: (StreamLinkDto) -> String? = { _ in nil }) {
        guard links.indices.contains(selected) else { return }
        let facts = links.map { LinkFacts($0, title: preferences.title) }
        readSounds(facts, selected, playing, preferences)
        let same = links.indices.filter { facts[$0].version == facts[selected].version }
        readQualities(facts, same, selected, playing)
        // Under Audio the open file's own tracks stand for these.
        let inFile = Self.languages(in: playing)
        let alsoSame = links.indices.filter { facts[$0].version != facts[selected].version && Self.isInFile(facts[$0], inFile) }
        readSources(links, facts, same + alsoSame, selected, note)
    }

    // MARK: Audio

    private mutating func readSounds(_ facts: [LinkFacts], _ selected: Int, _ playing: Playing, _ preferences: SourcePreferences) {
        let current = facts[selected]
        let isOneTrack = playing.tracks.count < 2
        if isOneTrack, current.audio != .unknown {
            // One nameless track: the link says what it is.
            sounds = [SoundRow(id: .version(current.version), title: Self.title(of: current.version))]
            sound = .version(current.version)
        } else {
            sounds = playing.tracks.map { SoundRow(id: .track($0.id), title: $0.label) }
            sound = playing.activeTrack.map(Sound.track)
        }
        let inFile = Self.languages(in: playing)
        var best: [LinkFacts.Version: Int] = [:], groups: [LinkFacts.Version: Int] = [:], hasSameQuality: Set<LinkFacts.Version> = []
        for link in facts where link.version != current.version {
            if Self.isInFile(link, inFile) { continue }
            best[link.version] = max(best[link.version] ?? 0, link.quality)
            groups[link.version] = LinkRanker.audioGroup(link, preferences.audio)
            if link.quality == current.quality { hasSameQuality.insert(link.version) }
        }
        let others = best.map { version, quality in
            // A quality stands beside it only where the one that plays can't be had.
            let isLower = !hasSameQuality.contains(version) && quality > 0 && quality < current.quality
            return (group: groups[version] ?? 0, row: SoundRow(id: .version(version), title: Self.title(of: version) + (isLower ? " (\(Self.name(ofQuality: quality)))" : "")))
        }
        sounds += others.sorted { ($0.group, $0.row.title) < ($1.group, $1.row.title) }.map(\.row)
        // Nothing but the file's own sound, and it says nothing about itself.
        if sounds.isEmpty { sound = nil }
    }

    /// The languages of a file with more than one track.
    private static func languages(in playing: Playing) -> Set<String> {
        playing.tracks.count < 2 ? [] : Set(playing.tracks.compactMap { LanguageMatcher.code($0.lang) })
    }

    private static func isInFile(_ link: LinkFacts, _ languages: Set<String>) -> Bool {
        guard case .language(let code) = link.audio, link.burnedSubtitles == nil, let base = LanguageMatcher.code(code) else { return false }
        return languages.contains(base)
    }

    static func title(of version: LinkFacts.Version) -> String {
        let sound = switch version.audio {
        case .unknown: "Language Not Given"
        case .original: "Original"
        case .language(let code): name(ofLanguage: code)
        case .several(let codes): codes.isEmpty ? "Several Languages" : codes.map(name(ofLanguage:)).joined(separator: ", ")
        case .dubbed: "Dubbed"
        }
        return version.burnedSubtitles.map { "\(sound), \(name(ofLanguage: $0)) text in the picture" } ?? sound
    }

    static func name(ofLanguage code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code
    }

    // MARK: Quality

    private mutating func readQualities(_ facts: [LinkFacts], _ same: [Int], _ selected: Int, _ playing: Playing) {
        let inStream = playing.streamQualities.count > 1 ? playing.streamQualities : []
        let heights = Set(same.map { facts[$0].quality }).sorted(by: >)
        var rows = inStream.map { QualityRow(id: .stream($0.bandwidth), title: $0.label) }
        rows += heights.map { QualityRow(id: .link($0), title: $0 > 0 ? Self.name(ofQuality: $0) : "Unknown Quality") }
            .filter { row in !inStream.contains { $0.label == row.title } && !(inStream.count > 1 && row.id == .link(facts[selected].quality)) }
        // A pick by hand can always be given back.
        guard rows.count > 1 || playing.isPicked && !rows.isEmpty else { return }
        let now = playing.streamQualities.first { $0.bandwidth == playing.streamQuality }?.label
            ?? (facts[selected].quality > 0 ? Self.name(ofQuality: facts[selected].quality) : nil)
        qualities = [QualityRow(id: .automatic, title: now.map { "Automatic (\($0))" } ?? "Automatic")] + rows
        if let picked = playing.pickedStreamQuality {
            quality = .stream(picked)
        } else if playing.isPicked {
            quality = rows.contains { $0.id == .link(facts[selected].quality) } ? .link(facts[selected].quality) : nil
        }
    }

    static func name(ofQuality height: Int) -> String { height == 2160 ? "4K" : "\(height)p" }

    // MARK: Sources

    private mutating func readSources(_ links: [StreamLinkDto], _ facts: [LinkFacts], _ same: [Int], _ selected: Int, _ note: (StreamLinkDto) -> String?) {
        func title(_ index: Int) -> String {
            let quality = facts[index].quality
            let sound = facts[index].version == facts[selected].version ? "" : " · \(Self.title(of: facts[index].version))"
            // What this title learned about the source.
            return (quality > 0 ? "\(Self.name(ofQuality: quality)) — " : "") + facts[index].label + sound + (note(links[index]).map { " · \($0)" } ?? "")
        }
        // Two sources may give their links the same name.
        var families: [String: Set<String>] = [:]
        for index in same { families[title(index), default: []].insert(facts[index].familyKey) }
        var titles: [String: Int] = [:]
        // The best quality first; the order within one is the ranking's.
        for index in same.sorted(by: { (facts[$1].quality, $0) < (facts[$0].quality, $1) }) {
            let plain = title(index)
            let title = (families[plain]?.count ?? 0) > 1 ? "\(plain) · \(facts[index].family)" : plain
            if let row = titles[title] {
                // Links nobody could tell apart are one row; the others stay as reserves.
                if index == selected { sources[row] = SourceRow(id: index, title: title) }
            } else {
                titles[title] = sources.count
                sources.append(SourceRow(id: index, title: title))
            }
        }
        source = selected
    }

    // MARK: What a pick plays

    /// The link for another sound: at the quality that plays, else the nearest
    /// lower one, else the nearest higher; from the same source where it can be.
    static func link(for version: LinkFacts.Version, in links: [StreamLinkDto], selected: Int, failed: Set<String>, title: String) -> Int? {
        guard links.indices.contains(selected) else { return nil }
        let current = LinkFacts(links[selected], title: title)
        return best(in: links, failed: failed, title: title) { facts in
            guard facts.version == version else { return nil }
            let distance = facts.quality - current.quality
            return (distance == 0 ? 0 : distance < 0 ? -distance : 10_000 + distance, facts.familyKey == current.familyKey ? 0 : 1)
        }
    }

    /// The link for another quality of the sound that plays.
    static func link(ofQuality quality: Int, in links: [StreamLinkDto], selected: Int, failed: Set<String>, title: String) -> Int? {
        guard links.indices.contains(selected) else { return nil }
        let current = LinkFacts(links[selected], title: title)
        return best(in: links, failed: failed, title: title) { facts in
            facts.version == current.version && facts.quality == quality ? (0, facts.familyKey == current.familyKey ? 0 : 1) : nil
        }
    }

    /// One that failed is still better than none: the user asked for it.
    private static func best(in links: [StreamLinkDto], failed: Set<String>, title: String, cost: (LinkFacts) -> (Int, Int)?) -> Int? {
        links.indices.compactMap { index in
            cost(LinkFacts(links[index], title: title)).map { (key: (failed.contains(links[index].url) ? 1 : 0, $0.0, $0.1, index), index: index) }
        }.min { $0.key < $1.key }?.index
    }
}
