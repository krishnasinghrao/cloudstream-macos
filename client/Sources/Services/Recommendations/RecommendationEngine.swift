import Foundation

/// Chooses what Home and title pages suggest, from a `TasteModel` alone:
/// no network, no clock of its own, the same answer for the same input.
struct RecommendationEngine: Sendable {
    let model: TasteModel
    let habits: ViewingHabits
    let calendar: Calendar
    /// Titles Continue Watching shows first; suggesting them again next to it
    /// would say nothing new.
    let continuing: Set<String>

    static let heroLimit = 5
    static let themeLimit = 2
    static let rowLimit = 14
    /// Fewer than this many own titles to suggest, and provider homepages help out.
    static let smallLibrary = 6
    /// A started title counts as left behind after this long.
    static let leftBehindDays = 21.0

    init(model: TasteModel, habits: ViewingHabits = ViewingHabits(), calendar: Calendar = .current, continuing: Set<String> = []) {
        self.model = model
        self.habits = habits
        self.calendar = calendar
        self.continuing = continuing
    }

    private var now: Date { model.now }

    /// Days since a date, never negative; nil for none.
    private func days(since date: Date?) -> Double? {
        date.map { max(0, now.timeIntervalSince($0) / 86_400) }
    }

    static func minimumRow(_ kind: HomeRow.Kind) -> Int {
        switch kind {
        case .newEpisodes: 2
        case .topPicks, .pickUpAgain: 4
        default: 5
        }
    }

    // MARK: What may be suggested

    /// The title can be opened, can still be enjoyed, and wasn't turned down.
    func isSuggestable(_ index: Int) -> Bool {
        let title = model.titles[index]
        guard !title.sources.isEmpty, !title.isDismissed, title.status != .dropped, title.key.isUsable,
              TitleKey.family(of: title.mediaType) != nil else { return false }
        // Not out yet.
        if let release = title.releaseDate, release > now { return false }
        if title.rating == 1 || title.rating == 2 { return false }
        return true
    }

    /// Something of it is left to watch and the user isn't on it already.
    func isWaiting(_ index: Int) -> Bool {
        let title = model.titles[index]
        guard isSuggestable(index), !continuing.contains(title.id) else { return false }
        if title.newEpisodes > 0 { return true }
        if title.isFinished { return false }
        let started = title.status == .watching || title.hasResumePoint || title.watchedEpisodes > 0
        if started, let idle = days(since: title.lastActivity), idle < Self.leftBehindDays { return false }
        return title.status != nil || title.isFavorite || !title.pages.isEmpty || title.isDownloaded
            || title.opens > 0 || started || title.origin == .homepage || title.stills > 0 || title.hasNote
    }

    private func isLeftBehind(_ title: RecommendationTitle) -> Bool {
        !title.isFinished && (title.hasResumePoint || title.watchedEpisodes > 0 || title.status == .onHold || title.status == .watching)
    }

    /// Left behind after something of it was played.
    private func isStarted(_ title: RecommendationTitle) -> Bool {
        isLeftBehind(title) && (title.hasResumePoint || title.watchedEpisodes > 0)
    }

    // MARK: Scores

    /// How much the user already said they want it, 0 to 1.
    static func intent(_ title: RecommendationTitle) -> Double {
        var missing = 1.0
        func add(_ value: Double) { missing *= 1 - value }
        switch title.status {
        case .planToWatch: add(0.5)
        case .watching: add(0.5)
        case .onHold: add(0.3)
        default: break
        }
        if title.isFavorite { add(0.5) }
        if !title.pages.isEmpty { add(0.3 + 0.05 * Double(min(3, title.pages.count))) }
        if title.isDownloaded { add(0.4) }
        if title.opens > 0 { add(title.opens > 1 ? 0.25 : 0.12) }
        if title.hasNote || title.stills > 0 { add(0.15) }
        return 1 - missing
    }

    /// Provider score, 0 to 1; an unknown one counts as ordinary.
    static func quality(_ title: RecommendationTitle) -> Double {
        guard let score = title.score, score > 0 else { return 0.4 }
        return min(1, max(0, (Double(score) - 45) / 40))
    }

    /// How long it has been out of sight, 0 to 1.
    func buried(_ title: RecommendationTitle) -> Double {
        let seen = [title.savedAt, title.lastActivity, title.lastOpened].compactMap { $0 }.max()
        guard let away = days(since: seen) else { return 0.3 }
        return 1 - exp(-away / 90)
    }

    private func news(_ title: RecommendationTitle) -> Double {
        if title.newEpisodes > 0 { return 1 }
        guard let release = title.releaseDate, release <= now, let age = days(since: release) else { return 0 }
        return age < 60 ? 0.8 : 0
    }

    /// Everything together. `seed` moves scores a little, differently each
    /// day, so close calls take turns.
    func score(_ index: Int, seed: UInt64) -> Double {
        let title = model.titles[index]
        let fit = habits.fit(isFilm: title.isFilm, at: now, calendar: calendar)
        var score = 0.50 * model.affinity[index]
        score += 0.14 * Self.intent(title)
        score += 0.12 * Self.quality(title)
        score += 0.13 * buried(title)
        score += 0.06 * news(title)
        score += 0.05 * fit
        score -= min(0.3, 0.06 * title.exposure)
        score += 0.10 * (Self.unit(seed, title.id) - 0.5)
        return score
    }

    /// A steady number from 0 to 1 for this seed and text (FNV-1a, then
    /// mixed): the same on every Mac and launch, unlike `Hasher`.
    static func unit(_ seed: UInt64, _ text: String) -> Double {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325 ^ (seed &* 0x9e37_79b9_7f4a_7c15)
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        hash = (hash ^ (hash >> 30)) &* 0xbf58_476d_1ce4_e5b9
        hash = (hash ^ (hash >> 27)) &* 0x94d0_49bb_1331_11eb
        return Double((hash ^ (hash >> 31)) >> 11) / Double(UInt64(1) << 53)
    }

    // MARK: Reasons

    /// What can truthfully be said about a suggestion, the most telling first.
    func reasons(_ index: Int) -> [PickReason] {
        let title = model.titles[index]
        var reasons: [PickReason] = []
        if title.newEpisodes > 0 { reasons.append(.newEpisodes(title.newEpisodes)) }
        if title.origin == .homepage { return [.homepage(title.sources.first?.providerName ?? "")] }
        if isStarted(title) { reasons.append(.leftOff(title.positionLabel)) }
        if let because = becauseTitle(index) { reasons.append(.becauseOf(because.name)) }
        if title.isDownloaded, title.isUntouched { reasons.append(.downloaded) }
        if let saved = title.savedAt, title.status != nil || title.isFavorite, days(since: saved) ?? 0 > 60 {
            reasons.append(.savedLongAgo(saved))
        }
        if let page = title.pages.first { reasons.append(.onPage(page.name)) }
        if title.isFavorite, title.isUntouched { reasons.append(.favorite) }
        if title.origin == .visit, let opened = title.lastOpened { reasons.append(.openedBefore(opened)) }
        if let genre = GenreNames.normalized(title.genres).first { reasons.append(.genre(GenreNames.display(genre))) }
        return reasons
    }

    private func becauseTitle(_ index: Int) -> RecommendationTitle? {
        let because = Int(model.because[index])
        guard because >= 0, model.franchise(because) != model.franchise(index) || model.franchise(index) == nil else { return nil }
        return model.titles[because]
    }

    private func pick(_ index: Int, avoiding used: [Int: Int] = [:]) -> HomePick {
        let all = reasons(index)
        let reason = all.min { (used[$0.kind] ?? 0) < (used[$1.kind] ?? 0) }
        return HomePick(title: model.titles[index], reason: used.isEmpty ? all.first : reason)
    }

    /// The up-to-date pick for a title Home shows, while it still belongs there.
    func current(_ id: String) -> HomePick? {
        guard let index = indexByID(id), isWaiting(index) || isRewatch(index) else { return nil }
        return isWaiting(index) ? pick(index) : HomePick(title: model.titles[index], reason: .watchAgain)
    }

    /// The reason a title was shown with, brought up to date; nil once it
    /// isn't true any more. One that tells of the past stays.
    func still(_ id: String, _ reason: PickReason) -> PickReason? {
        guard let index = indexByID(id) else { return nil }
        let title = model.titles[index]
        switch reason {
        case .newEpisodes: return title.newEpisodes > 0 ? .newEpisodes(title.newEpisodes) : nil
        case .leftOff: return isStarted(title) ? .leftOff(title.positionLabel) : nil
        case .downloaded: return title.isDownloaded && title.isUntouched ? reason : nil
        case .favorite: return title.isFavorite && title.isUntouched ? reason : nil
        case .onPage(let name): return title.pages.contains { $0.name == name } ? reason : nil
        case .watchAgain: return isRewatch(index) ? reason : nil
        case .becauseOf, .savedLongAgo, .openedBefore, .genre, .homepage: return reason
        }
    }

    /// Whether a title is still what a row says of it. The other rows go by
    /// taste, which may have moved without making them untrue.
    func holds(_ id: String, _ kind: HomeRow.Kind) -> Bool {
        guard let index = indexByID(id) else { return false }
        let title = model.titles[index]
        switch kind {
        case .newEpisodes: return title.newEpisodes > 0
        case .pickUpAgain: return isLeftBehind(title)
        case .page(let page, _): return title.pages.contains { $0.id == page }
        case .watchAgain: return isRewatch(index)
        case .topPicks, .becauseYouLiked, .genre, .savedLongAgo, .shortFilms: return true
        }
    }

    private func indexByID(_ id: String) -> Int? { model.titles.firstIndex { $0.id == id } }

    // MARK: Variety

    /// Takes the best first, then prefers what is unlike the ones taken, so a
    /// row is not eight films of one kind. Films of one series appear once.
    func varied(_ candidates: [(index: Int, score: Double)], limit: Int, trade: Double, franchiseLimit: Int = 1,
                taken: [Int] = []) -> [Int] {
        // Only the best few times `limit` can win; the rest are not compared.
        var pool = Array(candidates.sorted { $0.score != $1.score ? $0.score > $1.score : model.titles[$0.index].id < model.titles[$1.index].id }
            .prefix(limit * 6 + 20))
        var chosen: [Int] = []
        var closest = [Double](repeating: 0, count: pool.count)
        var franchises: [String: Int] = [:]
        for index in taken {
            for position in pool.indices { closest[position] = max(closest[position], model.likeness(pool[position].index, index)) }
        }
        while chosen.count < limit, !pool.isEmpty {
            var best = 0, bestValue = -Double.infinity
            for position in pool.indices {
                let value = pool[position].score - trade * closest[position]
                if value > bestValue { best = position; bestValue = value }
            }
            let winner = pool.remove(at: best).index
            closest.remove(at: best)
            if let franchise = model.franchise(winner) {
                guard franchises[franchise, default: 0] < franchiseLimit else { continue }
                franchises[franchise, default: 0] += 1
            }
            chosen.append(winner)
            for position in pool.indices { closest[position] = max(closest[position], model.likeness(pool[position].index, winner)) }
        }
        return chosen
    }

    // MARK: Home

    static func day(of date: Date, calendar: Calendar) -> Int {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return (parts.year ?? 0) * 10_000 + (parts.month ?? 0) * 100 + (parts.day ?? 0)
    }

    func home() -> HomePlan {
        let day = Self.day(of: now, calendar: calendar)
        let seed = UInt64(day)
        var plan = HomePlan(day: day)
        let waiting = model.titles.indices.filter { isWaiting($0) }
        let own = waiting.filter { model.titles[$0].origin != .homepage }
        // Provider homepages only stand in while the library is too small to
        // suggest from; Discover shows them anyway.
        let usable = own.count >= Self.smallLibrary ? own : waiting
        guard !usable.isEmpty else { return plan }
        let scored = usable.map { (index: $0, score: score($0, seed: seed) - (model.titles[$0].origin == .homepage ? 0.25 : 0)) }
        let scores = Dictionary(scored.map { ($0.index, $0.score) }, uniquingKeysWith: { first, _ in first })
        var used = Set<Int>()

        // Hero: worth a large picture, and each for its own reason.
        let showable = scored.filter { entry in
            let title = model.titles[entry.index]
            return title.backdropURL != nil || title.posterURL != nil
        }.map { entry -> (index: Int, score: Double) in
            let title = model.titles[entry.index]
            return (entry.index, entry.score + (title.backdropURL != nil ? 0.12 : 0) + (title.plot != nil ? 0.04 : 0)
                + (title.newEpisodes > 0 ? 0.08 : 0))
        }
        // A small library keeps most of its titles for the row below; too few
        // for a row all go here.
        let heroLimit = usable.count <= Self.heroLimit ? usable.count : min(Self.heroLimit, max(2, usable.count / 3))
        let hero = varied(showable, limit: heroLimit, trade: 0.45)
        var told: [Int: Int] = [:]
        for index in hero {
            let pick = pick(index, avoiding: told)
            if let kind = pick.reason?.kind { told[kind, default: 0] += 1 }
            plan.hero.append(pick)
        }
        used.formUnion(hero)

        // Themes: the strongest two, taking turns from day to day.
        let themes = themes(usable, scores: scores, seed: seed)
        func strongestTheme(excluding families: Set<String>) -> (theme: Theme, members: [(index: Int, score: Double)])? {
            var best: (theme: Theme, members: [(index: Int, score: Double)], value: Double)?
            for theme in themes where !families.contains(theme.family) {
                let members = theme.members.filter { !used.contains($0) }.map { (index: $0, score: theme.value(scores[$0] ?? 0.3, $0)) }
                    .sorted { $0.score != $1.score ? $0.score > $1.score : model.titles[$0.index].id < model.titles[$1.index].id }
                guard members.count >= Self.minimumRow(theme.kind) else { continue }
                let strongest = members.prefix(6).map(\.score)
                let mean = strongest.reduce(0, +) / Double(strongest.count)
                let value = 0.5 * mean + theme.base + 0.16 * Self.unit(seed, theme.name)
                if let best, best.value > value || (best.value == value && best.theme.name < theme.name) { continue }
                best = (theme, members, value)
            }
            return best.map { ($0.theme, $0.members) }
        }
        // What the user put together themselves (a page, a show left behind)
        // is kept for its own row, or Picked for You would empty it.
        var reserved = Set<Int>(), families = Set<String>()
        while families.count < Self.themeLimit, let next = strongestTheme(excluding: families) {
            families.insert(next.theme.family)
            if next.theme.isTheUsers { reserved.formUnion(next.members.prefix(6).map(\.index)) }
        }

        // Picked for You: a third of what is left, so themed rows have some too.
        // Variety picks among good fits, not from the bottom of the library.
        var rest = scored.filter { !used.contains($0.index) && !reserved.contains($0.index) }.sorted { $0.score > $1.score }
        let fitting = rest.filter { model.affinity[$0.index] >= 0.25 }
        if fitting.count >= 8 { rest = fitting }
        let topLimit = min(Self.rowLimit, rest.count <= 12 ? rest.count : max(8, rest.count / 3))
        let top = varied(Array(rest.prefix(max(topLimit + 4, rest.count * 2 / 5))), limit: topLimit, trade: 0.22, taken: Array(hero.prefix(2)))
        if top.count >= Self.minimumRow(.topPicks) {
            plan.rows.append(HomeRow(kind: .topPicks, picks: top.map { pick($0) }))
            used.formUnion(top)
        }

        families = []
        var chosen: [HomeRow] = []
        while chosen.count < Self.themeLimit, let next = strongestTheme(excluding: families) {
            families.insert(next.theme.family)
            let members = varied(next.members, limit: Self.rowLimit, trade: next.theme.trade, franchiseLimit: 2)
            guard members.count >= Self.minimumRow(next.theme.kind) else { continue }
            used.formUnion(members)
            let picks = members.map { index in HomePick(title: model.titles[index], reason: next.theme.reason(index) ?? pick(index).reason) }
            chosen.append(HomeRow(kind: next.theme.kind, picks: picks))
        }
        // New episodes are the one thing that is news today: they lead.
        plan.rows = chosen.filter { $0.kind == .newEpisodes } + plan.rows + chosen.filter { $0.kind != .newEpisodes }
        return plan
    }

    private struct Theme {
        let kind: HomeRow.Kind
        /// Only one row of a family shows at a time.
        let family: String
        let base: Double
        var trade = 0.2
        let members: [Int]
        var value: (Double, Int) -> Double = { score, _ in score }
        var reason: (Int) -> PickReason? = { _ in nil }
        var name: String { kind.title }
        var isTheUsers: Bool { ["new", "left", "page"].contains(family) }
    }

    private func themes(_ usable: [Int], scores: [Int: Double], seed: UInt64) -> [Theme] {
        let titles = model.titles
        let own = usable.filter { titles[$0].origin != .homepage }
        var themes: [Theme] = []
        themes.append(Theme(kind: .newEpisodes, family: "new", base: 0.45, trade: 0, members: own.filter { titles[$0].newEpisodes > 0 },
                            value: { score, _ in score }, reason: { .newEpisodes(titles[$0].newEpisodes) }))
        themes.append(Theme(kind: .pickUpAgain, family: "left", base: 0.20, trade: 0.1,
                            members: own.filter { isStarted(titles[$0]) && titles[$0].newEpisodes == 0
                                && !Engagement.isAbandoned(titles[$0], now: now) },
                            reason: { .leftOff(titles[$0].positionLabel) }))

        // The liked title most of the waiting ones are like, a different one each day.
        var followers: [Int: [Int]] = [:]
        for index in own where model.because[index] >= 0 { followers[Int(model.because[index]), default: []].append(index) }
        for (liked, members) in followers where members.count >= Self.minimumRow(.becauseYouLiked(id: "", name: "")) {
            let recency: Double = days(since: titles[liked].lastActivity).map { exp(-$0 / 120) } ?? 0
            themes.append(Theme(kind: .becauseYouLiked(id: titles[liked].id, name: titles[liked].name), family: "because",
                                base: 0.16 + 0.08 * recency, members: members,
                                value: { score, index in score + 0.4 * model.likeness(index, liked) }))
        }

        var pages: [RecommendationTitle.Page: [Int]] = [:]
        for index in own {
            for page in titles[index].pages {
                pages[RecommendationTitle.Page(id: page.id, name: page.name, addedAt: .distantPast), default: []].append(index)
            }
        }
        for (page, members) in pages {
            // A page still being filled is not forgotten.
            let settled = members.filter { index in
                titles[index].pages.contains { $0.id == page.id && days(since: $0.addedAt) ?? 0 > 14 }
            }
            themes.append(Theme(kind: .page(id: page.id, name: page.name), family: "page", base: 0.22, members: settled))
        }

        var genres: [String: [Int]] = [:]
        for index in own { for genre in GenreNames.normalized(titles[index].genres).prefix(4) { genres[genre, default: []].append(index) } }
        for (genre, members) in genres where members.count >= 6 && members.count < max(12, own.count * 2 / 3) {
            // Only genres the user has shown a liking for, once they have.
            let taste = model.genreTaste.isEmpty ? 0.5 : model.genreTaste[genre] ?? 0
            guard taste >= 0.4 else { continue }
            // "Drama" fits half of everything; a narrower genre says more.
            let narrow = 1 - Double(members.count) / Double(own.count)
            themes.append(Theme(kind: .genre(genre), family: "genre", base: 0.05 + 0.12 * taste * narrow, trade: 0.05, members: members))
        }

        themes.append(Theme(kind: .savedLongAgo, family: "saved", base: 0.18, members: own.filter { index in
            guard let saved = titles[index].savedAt, titles[index].status != nil || titles[index].isFavorite,
                  !titles[index].hasResumePoint, titles[index].watchedEpisodes == 0 else { return false }
            return days(since: saved) ?? 0 > 120
        }, value: { score, index in score + 0.15 * buried(titles[index]) }, reason: { index in titles[index].savedAt.map { .savedLongAgo($0) } }))

        let slot = ViewingHabits.slot(now, calendar: calendar)
        themes.append(Theme(kind: .shortFilms, family: "short", base: slot == 1 ? 0.12 : 0.04, members: own.filter { index in
            titles[index].isFilm && (titles[index].runtimeMinutes.map { (40..<100).contains($0) } ?? false)
        }))

        let rewatch: (Double, Int) -> Double = { _, index in
            let title = titles[index]
            let worth = 0.35 + 0.3 * buried(title) + 0.05 * Double(title.rating)
            return worth + 0.10 * Self.unit(seed, title.id)
        }
        themes.append(Theme(kind: .watchAgain, family: "again", base: 0.02, members: titles.indices.filter { isRewatch($0) },
                            value: rewatch, reason: { _ in .watchAgain }))
        return themes
    }

    /// A favorite or highly rated title finished at least half a year ago.
    func isRewatch(_ index: Int) -> Bool {
        let title = model.titles[index]
        guard title.isFinished, title.newEpisodes == 0, isSuggestable(index), !continuing.contains(title.id),
              title.isFavorite || title.rating >= 4 else { return false }
        return days(since: title.lastActivity) ?? .infinity > 180
    }

    // MARK: Title pages

    /// How alike a title must be to stand under another on its page.
    static let relatedThreshold: Float = 0.34
    static let relatedLimit = 24

    /// Waiting titles like `seed`, best first. Likeness decides; the user's
    /// taste and wish to watch order the close ones.
    func related(to seed: RecommendationTitle, limit: Int = relatedLimit) -> [HomePick] {
        let likeness = model.likeness(to: seed)
        let seedKey = seed.key
        let candidates = model.titles.indices.compactMap { index -> (index: Int, score: Double)? in
            let title = model.titles[index]
            guard likeness[index] >= Self.relatedThreshold, isSuggestable(index), !title.isFinished,
                  title.id != seed.id, !title.key.matches(seedKey) else { return nil }
            return (index, 0.84 * Double(likeness[index]) + 0.08 * model.affinity[index] + 0.08 * Self.intent(title))
        }
        return varied(candidates, limit: limit, trade: 0.03, franchiseLimit: 6).map { index in
            HomePick(title: model.titles[index], reason: savedWhere(model.titles[index]))
        }
    }

    /// On a title page the reason is plain (it is like this one), so a card
    /// says where the title waits instead.
    private func savedWhere(_ title: RecommendationTitle) -> PickReason? {
        if title.origin == .homepage { return .homepage(title.sources.first?.providerName ?? "") }
        if let page = title.pages.first, title.status == nil { return .onPage(page.name) }
        if title.origin == .visit { return title.lastOpened.map { .openedBefore($0) } }
        return nil
    }

    /// One entry of a title page's More Like This.
    enum RelatedEntry: Sendable, Equatable, Identifiable {
        /// The provider's own suggestion, by its place in the provider's list.
        case provider(Int)
        /// A title of the user's; `providerIndex` when the provider lists it too.
        case own(HomePick, providerIndex: Int?)

        var id: String {
            switch self {
            case .provider(let position): "provider|\(position)"
            case .own(let pick, _): pick.id
            }
        }
    }

    /// The provider's list and ours as one row. Titles both have come first,
    /// then two of the provider's to one of ours, each in its own order. What
    /// the user dropped or turned down is left out, what they have finished
    /// goes last. Without a provider list, ours stand alone.
    func related(to seed: RecommendationTitle, provider: [TitleKey], limit: Int = relatedLimit) -> [RelatedEntry] {
        let ours = related(to: seed)
        let seedKey = seed.key
        var both: [RelatedEntry] = [], theirs: [RelatedEntry] = [], finished: [RelatedEntry] = []
        var seen: [TitleKey] = []
        var taken = Set<String>()
        for (position, key) in provider.enumerated() {
            guard !key.matches(seedKey), !seen.contains(where: { $0.matches(key) }) else { continue }
            if key.isUsable { seen.append(key) }
            guard let index = model.index(of: key), model.titles[index].origin != .homepage else {
                theirs.append(.provider(position))
                continue
            }
            let title = model.titles[index]
            taken.insert(title.id)
            if title.isDismissed || title.status == .dropped { continue }
            if title.isFinished { finished.append(.own(HomePick(title: title, reason: nil), providerIndex: position)) }
            else { both.append(.own(HomePick(title: title, reason: savedWhere(title)), providerIndex: position)) }
        }
        var added = ours.filter { pick in !taken.contains(pick.id) && !seen.contains { $0.matches(pick.title.key) } }
            .map { RelatedEntry.own($0, providerIndex: nil) }[...]
        var result = both
        var rest = theirs[...]
        while !rest.isEmpty || !added.isEmpty {
            result += rest.prefix(2)
            rest = rest.dropFirst(2)
            result += added.prefix(1)
            added = added.dropFirst()
        }
        return Array((result + finished).prefix(max(limit, provider.count)))
    }
}
