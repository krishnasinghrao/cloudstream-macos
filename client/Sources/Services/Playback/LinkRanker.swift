import Foundation

// MARK: - Source & quality priority

/// Android `source_priority` parity: users rank extractor sources and cap
/// quality, and say which sound they want; the ranked order is both the
/// autoplay choice and the failover order. Nothing is ever dropped — avoided
/// sources just go last, so a ranking can never leave the user with no stream
/// at all.
struct SourcePreferences: Sendable, Equatable {
    /// The entry of `audio` that stands for the original voices.
    static let originalAudio = "original"

    /// Preferred sources, most preferred first (normalised keys).
    var priority: [String] = []
    /// Sources to use only after everything else failed.
    var avoided: Set<String> = []
    /// Highest quality to pick automatically; 0 = best available.
    var maxQuality: Int = 0
    /// Wanted sound, most wanted first: `originalAudio` or a language code.
    /// Empty: whatever comes.
    var audio: [String] = []
    /// The user picked the sound that plays: no other one takes its place unasked.
    var keepsSound = false
    /// The playing title's name, whose words say nothing about a link.
    var title = ""

    static let none = SourcePreferences()
}

/// The mirror a user picked for one title (`TitlePlaybackPrefs`).
struct RememberedSource: Sendable, Equatable {
    /// `LinkRanker.sourceKey`.
    var key: String
    /// Quality of the picked link; nil = any.
    var quality: Int?
}

enum LinkRanker {
    /// Stable, case-insensitive identity of a link's source (extractor name).
    static func sourceKey(_ link: StreamLinkDto) -> String {
        sourceKey(link.source.isEmpty ? link.name : link.source)
    }

    static func sourceKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// A link's learning key: its source and its quality, as "source@quality"
    /// (0 when the quality is unknown). Learned scores are kept by it.
    static func learningKey(_ link: StreamLinkDto) -> String {
        "\(sourceKey(link))@\(max(0, link.quality))"
    }

    /// 0 = preferred sources (by list position), then unranked, then avoided.
    /// A source is known by its full name or, when it puts language and
    /// format into its links' names, by what is left without them.
    static func sourceTier(_ link: StreamLinkDto, _ prefs: SourcePreferences, family: String? = nil) -> (Int, Int) {
        guard !prefs.avoided.isEmpty || !prefs.priority.isEmpty else { return (1, 0) }
        let key = sourceKey(link)
        let family = family ?? LinkFacts(link, title: prefs.title).familyKey
        if prefs.avoided.contains(key) || prefs.avoided.contains(family) { return (2, 0) }
        if let index = prefs.priority.firstIndex(where: { $0 == key || $0 == family }) { return (0, index) }
        return (1, 0)
    }

    // MARK: Sound

    /// How well a link's sound fits what the user wants, 0 the best. Three
    /// steps for each wish: the sound itself, the language as another region
    /// speaks it, and either with words burned into the picture.
    ///
    /// Most links that say nothing have the original voices, so they stand
    /// where "original" does. Without that wish they come after every link
    /// that names a wanted language.
    static func audioGroup(_ facts: LinkFacts, _ wishes: [String]) -> Int {
        guard !wishes.isEmpty else { return 0 }
        let unknown = wishes.firstIndex(of: SourcePreferences.originalAudio) ?? wishes.count
        func position(of code: String) -> Int? {
            wishes.firstIndex(of: code) ?? wishes.firstIndex { LanguageMatcher.matches(code, $0) }
        }
        let wish: Int? = switch facts.audio {
        case .unknown, .original: unknown
        case .language(let code): position(of: code)
        // The original is most likely one of them.
        case .several(let codes): (codes.compactMap(position) + [unknown]).min()
        case .dubbed: nil
        }
        guard let wish else { return 3 * (wishes.count + 1) + (facts.audio == .dubbed ? 0 : 1) }
        if facts.burnedSubtitles != nil { return 3 * wish + 2 }
        if case .language(let code) = facts.audio, wishes[wish] != code, wishes[wish].contains("-"), code.contains("-") { return 3 * wish + 1 }
        return 3 * wish
    }

    /// Whether going from one link to the other leaves the user with a sound
    /// that fits at least as well: the same one, or another they asked for no
    /// less. A sound they picked by hand is only itself.
    static func keepsAudio(from old: StreamLinkDto, to new: StreamLinkDto, _ prefs: SourcePreferences) -> Bool {
        let (before, after) = (LinkFacts(old, title: prefs.title), LinkFacts(new, title: prefs.title))
        if before.version == after.version { return true }
        func isOriginal(_ facts: LinkFacts) -> Bool { facts.burnedSubtitles == nil && (facts.audio == .unknown || facts.audio == .original) }
        if isOriginal(before), isOriginal(after) { return true }
        guard !prefs.keepsSound, !prefs.audio.isEmpty else { return false }
        let (from, to) = (audioGroup(before, prefs.audio), audioGroup(after, prefs.audio))
        return to < from || to == from && to < 3 * (prefs.audio.count + 1)
    }

    /// What makes one link plainly better than another, whichever source it is
    /// from: its sound, then its quality. The lower, the better.
    struct Merit: Comparable, Sendable {
        var audio: Int
        var quality: (Int, Int)

        static func == (lhs: Merit, rhs: Merit) -> Bool { lhs.audio == rhs.audio && lhs.quality == rhs.quality }
        static func < (lhs: Merit, rhs: Merit) -> Bool {
            lhs.audio != rhs.audio ? lhs.audio < rhs.audio : lhs.quality < rhs.quality
        }
    }

    static func merit(_ link: StreamLinkDto, _ prefs: SourcePreferences) -> Merit {
        let facts = LinkFacts(link, title: prefs.title)
        return Merit(audio: audioGroup(facts, prefs.audio), quality: qualityRank(facts.quality, cap: prefs.maxQuality))
    }

    /// Closest quality at-or-below the cap first, then above it (ascending),
    /// unknown qualities last. Cap 0 = highest first.
    static func qualityRank(_ quality: Int, cap: Int) -> (Int, Int) {
        guard StreamFit.isKnownQuality(quality) else { return (2, 0) }
        guard cap > 0 else { return (0, -quality) }
        if quality <= cap { return (0, cap - quality) }
        return (1, quality - cap)
    }

    /// A Dolby Vision stream without an HDR10 base layer (profile 5). The
    /// player's renderer does not apply Dolby Vision reshaping, so these show
    /// green or purple; compatible streams precede them across source tiers.
    /// Recognised by the link name ("DV", "DoVi", "Dolby Vision") without an
    /// HDR/HDR10 marker, since DV releases with an HDR10 base play correctly.
    static func isDolbyVisionOnly(_ link: StreamLinkDto) -> Bool {
        let tokens = Set("\(link.name) \(link.source)".lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "+" }).map(String.init))
        let dolbyVision = tokens.contains("dv") || tokens.contains("dovi")
            || (tokens.contains("dolby") && tokens.contains("vision"))
        let hdrBase = tokens.contains { $0 == "hdr" || $0.hasPrefix("hdr10") }
        return dolbyVision && !hdrBase
    }

    /// Stable: equal links keep provider/arrival order.
    static func rank(_ links: [StreamLinkDto], _ prefs: SourcePreferences) -> [StreamLinkDto] {
        rank(links, prefs, learned: [:])
    }

    /// With a show's learned scores by learning key (`learningKey`,
    /// source and quality): the sound the user wants, their source order and
    /// quality setting come first, and a learned score only orders links they leave equal
    /// (a higher score first; a link without one counts as 0). Learning
    /// never lifts a source above one the user ranked higher, or a lower
    /// quality above a higher one. Avoided sources stay last whatever they
    /// scored, as avoiding one is the user's own choice.
    static func rank(_ links: [StreamLinkDto], _ prefs: SourcePreferences, learned: [String: Double]) -> [StreamLinkDto] {
        // Normalize source names and classify HDR once per link, rather than
        // repeating that work for every comparison in the sort.
        typealias First = (Int, Int, Int)
        typealias Then = (Int, Int, Int, Int, Double, Int)
        let keyed: [(link: StreamLinkDto, first: First, then: Then)] = links.enumerated().map { offset, link in
            let facts = LinkFacts(link, title: prefs.title)
            let tier = sourceTier(link, prefs, family: facts.familyKey)
            let avoided = tier.0 == 2
            let score: Double = avoided ? 0 : -(learned[learningKey(link)] ?? 0)
            let quality = qualityRank(facts.quality, cap: prefs.maxQuality)
            let first: First = (isDolbyVisionOnly(link) ? 1 : 0, avoided ? 1 : 0, audioGroup(facts, prefs.audio))
            let then: Then = (tier.0, tier.1, quality.0, quality.1, score, offset)
            return (link: link, first: first, then: then)
        }
        return keyed.sorted { a, b in
            if a.first != b.first { return a.first < b.first }
            return a.then < b.then
        }.map(\.link)
    }

    /// The ranked order with a title's remembered source moved to the front:
    /// its link of the remembered quality first, then its other links, then
    /// other sources with the sound that it names. An explicit pick for one
    /// title outranks the global order (even an avoided source); when neither
    /// is offered the order is unchanged.
    static func rank(_ links: [StreamLinkDto], _ prefs: SourcePreferences, remembered: RememberedSource?,
                     learned: [String: Double] = [:]) -> [StreamLinkDto] {
        let ranked = rank(links, prefs, learned: learned)
        guard let remembered else { return ranked }
        let wanted = LinkFacts(sourceName: remembered.key)
        // Another of its languages may have the quality that the picked one lacks.
        func sound(_ link: StreamLinkDto) -> Int { audioGroup(LinkFacts(link, title: prefs.title), prefs.audio) }
        let bestSound = ranked.first { isRemembered($0, remembered, wanted, title: prefs.title) }.map(sound)
        var exact: [StreamLinkDto] = []
        var sameSource: [StreamLinkDto] = []
        var sameSound: [StreamLinkDto] = []
        var others: [StreamLinkDto] = []
        for link in ranked {
            if !isRemembered(link, remembered, wanted, title: prefs.title) {
                let hasItsSound = wanted.audio != .unknown && LinkFacts(link, title: prefs.title).version == wanted.version
                if hasItsSound { sameSound.append(link) } else { others.append(link) }
            } else if link.quality == remembered.quality, sound(link) == bestSound { exact.append(link) } else { sameSource.append(link) }
        }
        let rememberedOrder = exact + sameSource + sameSound + others
        return rememberedOrder.filter { !isDolbyVisionOnly($0) } + rememberedOrder.filter(isDolbyVisionOnly)
    }

    /// Whether a link is from the title's remembered source. One that names
    /// the sound in its links is the same source under another spelling when
    /// the sound is the same; its other languages are not what was picked.
    static func isRemembered(_ link: StreamLinkDto, _ remembered: RememberedSource, title: String = "") -> Bool {
        isRemembered(link, remembered, LinkFacts(sourceName: remembered.key), title: title)
    }

    private static func isRemembered(_ link: StreamLinkDto, _ remembered: RememberedSource, _ wanted: LinkFacts, title: String) -> Bool {
        if sourceKey(link) == remembered.key { return true }
        guard wanted.audio != .unknown else { return false }
        let facts = LinkFacts(link, title: title)
        return facts.version == wanted.version && facts.familyKey == wanted.familyKey
    }
}
