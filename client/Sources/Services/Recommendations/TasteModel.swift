import Foundation

/// How much the user likes a title, from everything they did with it.
enum Engagement {
    /// Older likes still count, for less: half the extra after a year,
    /// never under this share.
    static let floor = 0.35
    static let halfLife: TimeInterval = 365 * 24 * 60 * 60
    /// A film left this early, or a show after one episode, for this long
    /// was not for them.
    static let abandonedAfter: TimeInterval = 45 * 24 * 60 * 60

    /// About -1 (dropped, rated 1) to 1.5 (finished, favorite, five stars).
    static func weight(_ title: RecommendationTitle, now: Date) -> Double {
        var value = 0.0
        switch title.status {
        case .completed: value += 0.45
        case .watching: value += 0.35
        case .planToWatch: value += 0.12
        case .onHold: value += 0.02
        case .dropped: value -= 0.8
        case nil: break
        }
        if title.isFavorite { value += 0.5 }
        switch title.rating {
        case 1: value -= 0.8
        case 2: value -= 0.4
        case 3: value += 0.1
        case 4: value += 0.5
        case 5: value += 0.8
        default: break
        }
        if title.filmWatched { value += 0.25 }
        if title.watchedEpisodes > 0 { value += min(0.35, 0.08 * log2(1 + Double(title.watchedEpisodes))) }
        if isAbandoned(title, now: now) { value -= 0.25 }
        if title.hasNote { value += 0.08 }
        value += min(0.2, 0.06 * Double(title.stills))
        if title.hasCustomPoster { value += 0.06 }
        if !title.pages.isEmpty { value += 0.1 }
        if title.isDownloaded { value += 0.1 }
        value += min(0.1, 0.03 * Double(title.opens))
        if title.isDismissed { value -= 0.25 }

        let latest = [title.lastActivity, title.savedAt, title.lastOpened].compactMap { $0 }.max()
        let age = max(0, latest.map { now.timeIntervalSince($0) } ?? halfLife)
        return min(1.5, max(-1, value * (floor + (1 - floor) * pow(0.5, age / halfLife))))
    }

    static func isAbandoned(_ title: RecommendationTitle, now: Date) -> Bool {
        guard title.status == nil || title.status == .onHold, !title.isFavorite, title.rating < 3,
              let last = title.lastActivity, now.timeIntervalSince(last) > abandonedAfter else { return false }
        if title.isFilm { return !title.filmWatched && title.hasResumePoint && (title.progress ?? 1) < 0.25 }
        return title.watchedEpisodes == 0 && title.startedEpisodes == 1
    }

    /// Whether the title can be named in "Because you liked…".
    static func isLiked(_ title: RecommendationTitle) -> Bool {
        guard title.status != .dropped, title.rating == 0 || title.rating >= 4 else { return false }
        return title.isFavorite && (title.filmWatched || title.watchedEpisodes > 0 || title.status == .completed)
            || title.rating >= 4 || title.status == .completed || title.filmWatched
            || (title.watchedEpisodes >= 4 && title.status != .onHold)
    }
}

/// When the user watches films and when shows, learned from their history.
struct ViewingHabits: Sendable, Equatable {
    struct Play: Sendable, Equatable {
        let date: Date
        let isFilm: Bool
    }

    private var films = [Double](repeating: 0, count: 4)
    private var total = [Double](repeating: 0, count: 4)

    init(plays: [Play] = [], calendar: Calendar = .current) {
        for play in plays {
            let slot = Self.slot(play.date, calendar: calendar)
            total[slot] += 1
            if play.isFilm { films[slot] += 1 }
        }
    }

    /// Weekday or weekend, day or evening (from 18:00 until 04:00).
    static func slot(_ date: Date, calendar: Calendar) -> Int {
        let hour = calendar.component(.hour, from: date)
        return (calendar.isDateInWeekend(date) ? 2 : 0) + (hour >= 18 || hour < 4 ? 1 : 0)
    }

    /// 0.5 when nothing is known; above it for the kind this hour is used for.
    func fit(isFilm: Bool, at date: Date, calendar: Calendar = .current) -> Double {
        let slot = Self.slot(date, calendar: calendar)
        let share = (films[slot] + 2) / (total[slot] + 4)
        return isFilm ? share : 1 - share
    }
}

/// Every known title as comparable features, and how well each fits the
/// user's taste. Built off the main thread in one go, then only read.
struct TasteModel: Sendable {
    let titles: [RecommendationTitle]
    let now: Date
    /// Engagement per title.
    let engagement: [Double]
    /// How well each title fits, 0 to 1, spread over this library.
    let affinity: [Double]
    /// For each title, the liked one it is most like, when it is like one.
    let because: [Int32]
    /// How much of the user's liking goes to each genre, 0 to 1.
    let genreTaste: [String: Double]

    /// Feature numbers and shares per title, one title after another.
    private let offsets: [Int32]
    private let features: [Int32]
    private let values: [Float]
    /// The same the other way round: the titles that have a feature.
    private let postingOffsets: [Int32]
    private let postingTitles: [Int32]
    private let postingValues: [Float]
    private let vocabulary: [String: Int32]
    private let rarity: [Float]
    private let byKey: [String: [Int32]]
    /// Titles each title's provider lists as similar, both ways round.
    private let similar: [Int: Set<Int32>]
    private let franchises: [String?]
    private let vectors: PlotVectorSpace

    /// How many titles speak for the user's taste: the strongest likes.
    static let maximumLikes = 150
    static let maximumDislikes = 40
    static let maximumVectorLikes = 40
    /// A title this much like a liked one may be explained by it.
    static let becauseThreshold: Float = 0.36

    init(titles: [RecommendationTitle], now: Date) {
        self.titles = titles
        self.now = now
        let count = titles.count

        // Features, numbered.
        var vocabulary: [String: Int32] = [:]
        var groups: [FeatureGroup] = []
        var extracted: [[(group: FeatureGroup, id: Int32, value: Float)]] = []
        extracted.reserveCapacity(count)
        var frequency: [Float] = []
        for title in titles {
            var own: [(FeatureGroup, Int32, Float)] = []
            for (group, entries) in TitleFeatures.extract(title) {
                for (name, value) in entries {
                    let key = "\(group.rawValue):\(name)"
                    let id: Int32
                    if let known = vocabulary[key] { id = known } else {
                        id = Int32(vocabulary.count)
                        vocabulary[key] = id
                        groups.append(group)
                        frequency.append(0)
                    }
                    frequency[Int(id)] += 1
                    own.append((group, id, value))
                }
            }
            extracted.append(own.map { (group: $0.0, id: $0.1, value: $0.2) })
        }
        let rarity = zip(groups, frequency).map { group, seen in
            group.usesRarity ? log(1 + Float(count) / (1 + seen)) + 0.2 : 1
        }

        var offsets: [Int32] = [0]
        var features: [Int32] = [], values: [Float] = []
        offsets.reserveCapacity(count + 1)
        for own in extracted {
            for (id, value) in Self.weighted(own, rarity: rarity) {
                features.append(id)
                values.append(value)
            }
            offsets.append(Int32(features.count))
        }

        // The titles behind each feature.
        var postingOffsets = [Int32](repeating: 0, count: vocabulary.count + 1)
        for id in features { postingOffsets[Int(id) + 1] += 1 }
        for index in 1..<max(1, postingOffsets.count) { postingOffsets[index] += postingOffsets[index - 1] }
        var next = postingOffsets
        var postingTitles = [Int32](repeating: 0, count: features.count)
        var postingValues = [Float](repeating: 0, count: features.count)
        for title in 0..<count {
            for position in Int(offsets[title])..<Int(offsets[title + 1]) {
                let id = Int(features[position])
                postingTitles[Int(next[id])] = Int32(title)
                postingValues[Int(next[id])] = values[position]
                next[id] += 1
            }
        }

        var byKey: [String: [Int32]] = [:]
        for (index, title) in titles.enumerated() where title.key.isUsable {
            byKey[title.key.text, default: []].append(Int32(index))
        }
        var similar: [Int: Set<Int32>] = [:]
        for (index, title) in titles.enumerated() where !title.similar.isEmpty {
            for key in title.similar.compactMap(TitleKey.init(storage:)) {
                for other in byKey[key.text] ?? [] where Int(other) != index && titles[Int(other)].key.matches(key) {
                    similar[index, default: []].insert(other)
                    similar[Int(other), default: []].insert(Int32(index))
                }
            }
        }

        self.vocabulary = vocabulary
        self.rarity = rarity
        self.offsets = offsets
        self.features = features
        self.values = values
        self.postingOffsets = postingOffsets
        self.postingTitles = postingTitles
        self.postingValues = postingValues
        self.byKey = byKey
        self.similar = similar
        franchises = titles.map { TitleKey.franchise(of: $0.name) }
        let vectors = PlotVectorSpace(titles.map(\.vector))
        self.vectors = vectors
        let engagement = titles.map { $0.origin == .homepage ? 0 : Engagement.weight($0, now: now) }
        self.engagement = engagement

        // Taste: each title against the ones the user cared about most.
        let ranked = engagement.indices.sorted { engagement[$0] != engagement[$1] ? engagement[$0] > engagement[$1] : $0 < $1 }
        let likes = ranked.prefix { engagement[$0] > 0.05 }.prefix(Self.maximumLikes)
        let dislikes = ranked.reversed().prefix { engagement[$0] < -0.1 }.prefix(Self.maximumDislikes)
        var genreTaste: [String: Double] = [:]
        for like in likes where Engagement.isLiked(titles[like]) || titles[like].status == .watching {
            for genre in GenreNames.normalized(titles[like].genres) { genreTaste[genre, default: 0] += engagement[like] }
        }
        let largest = genreTaste.values.max() ?? 1
        self.genreTaste = genreTaste.mapValues { $0 / largest }
        var best = [(Float, Float, Float)](repeating: (0, 0, 0), count: count)
        var overall = [Float](repeating: 0, count: count)
        var strongest = [Float](repeating: 0, count: count)
        var because = [Int32](repeating: -1, count: count)
        var worst = [Float](repeating: 0, count: count)
        var likeTotal: Float = 0
        var similarity = [Float](repeating: 0, count: count)

        func compare(_ index: Int, usesVectors: Bool) {
            for other in similarity.indices { similarity[other] = 0 }
            for position in Int(offsets[index])..<Int(offsets[index + 1]) {
                let id = Int(features[position]), value = values[position]
                for posting in Int(postingOffsets[id])..<Int(postingOffsets[id + 1]) {
                    similarity[Int(postingTitles[posting])] += value * postingValues[posting]
                }
            }
            if usesVectors { vectors.blend(index, into: &similarity) }
            for other in similar[index] ?? [] { similarity[Int(other)] = min(1, similarity[Int(other)] + Self.providerListBonus) }
            similarity[index] = 0
        }

        for (rank, like) in likes.enumerated() {
            compare(like, usesVectors: rank < Self.maximumVectorLikes)
            let weight = Float(min(1.2, engagement[like]))
            likeTotal += weight
            let explains = Engagement.isLiked(titles[like])
            for index in 0..<count {
                let value = similarity[index]
                guard value > 0 else { continue }
                let weightedValue = value * weight
                overall[index] += weightedValue
                if weightedValue > best[index].0 { best[index] = (weightedValue, best[index].0, best[index].1) }
                else if weightedValue > best[index].1 { best[index] = (best[index].0, weightedValue, best[index].1) }
                else if weightedValue > best[index].2 { best[index].2 = weightedValue }
                if explains, value >= Self.becauseThreshold, weightedValue > strongest[index] {
                    strongest[index] = weightedValue
                    because[index] = Int32(like)
                }
            }
        }
        for dislike in dislikes {
            compare(dislike, usesVectors: false)
            let weight = Float(-engagement[dislike])
            for index in 0..<count { worst[index] = max(worst[index], similarity[index] * weight) }
        }
        self.because = because

        let raw = (0..<count).map { index -> Float in
            let near = (best[index].0 * 3 + best[index].1 * 2 + best[index].2) / 6
            let wide = likeTotal > 0 ? overall[index] / likeTotal : 0
            return 0.65 * near + 0.35 * wide - 0.45 * max(0, worst[index] - 0.5 * best[index].0)
        }
        // A title nothing is known about sits in the middle, not at the bottom.
        let known = extracted.map { own in own.contains { $0.group == .genre } ? Float(1) : own.contains { $0.group == .word || $0.group == .person } ? 0.7 : 0.35 }
        let sorted = zip(raw, known).filter { $0.1 >= 0.7 }.map(\.0).sorted()
        let low = sorted.isEmpty ? 0 : sorted[sorted.count / 10]
        let high = sorted.isEmpty ? 1 : sorted[min(sorted.count - 1, sorted.count * 97 / 100)]
        affinity = zip(raw, known).map { value, certainty in
            let scaled = high > low ? Double(min(1, max(0, (value - low) / (high - low)))) : 0.5
            return scaled * Double(certainty) + 0.4 * Double(1 - certainty)
        }
    }

    /// Being on a provider's list of similar titles, on top of likeness.
    private static let providerListBonus: Float = 0.22

    /// Each group scaled to its share, rare features first; a plot keeps its
    /// most telling words.
    private static func weighted(_ own: [(group: FeatureGroup, id: Int32, value: Float)], rarity: [Float]) -> [(Int32, Float)] {
        var result: [(Int32, Float)] = []
        for group in FeatureGroup.allCases {
            var entries = own.filter { $0.group == group }.map { ($0.id, $0.value * rarity[Int($0.id)]) }
            guard !entries.isEmpty else { continue }
            if group == .word, entries.count > PlotWords.maximumPerTitle {
                entries.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
                entries = Array(entries.prefix(PlotWords.maximumPerTitle))
            }
            let length = entries.reduce(Float(0)) { $0 + $1.1 * $1.1 }.squareRoot()
            guard length > 0 else { continue }
            let scale = group.weight.squareRoot() / length
            result += entries.map { ($0.0, $0.1 * scale) }
        }
        return result
    }

    // MARK: Lookups

    /// The known title this key names, if any.
    func index(of key: TitleKey) -> Int? {
        byKey[key.text]?.lazy.map(Int.init).first { titles[$0].key.matches(key) }
    }

    func franchise(_ index: Int) -> String? { franchises[index] }

    /// How alike two known titles are, 0 to 1.
    func likeness(_ first: Int, _ second: Int) -> Double {
        var left = Int(offsets[first]), right = Int(offsets[second])
        let leftEnd = Int(offsets[first + 1]), rightEnd = Int(offsets[second + 1])
        // A handful of features each: compare directly.
        var sum: Float = 0
        while left < leftEnd {
            right = Int(offsets[second])
            while right < rightEnd {
                if features[left] == features[right] { sum += values[left] * values[right] }
                right += 1
            }
            left += 1
        }
        return Double(sum)
    }

    /// How alike `seed` and every known title are. The seed need not be known.
    func likeness(to seed: RecommendationTitle) -> [Float] {
        var similarity = [Float](repeating: 0, count: titles.count)
        var own: [(group: FeatureGroup, id: Int32, value: Float)] = []
        for (group, entries) in TitleFeatures.extract(seed) {
            for (name, value) in entries {
                // Unknown features match nothing but still take their share.
                own.append((group, vocabulary["\(group.rawValue):\(name)"] ?? -1, value))
            }
        }
        let common = Float(titles.count)
        var weightedOwn: [(Int32, Float)] = []
        for group in FeatureGroup.allCases {
            let entries = own.filter { $0.group == group }.map { entry -> (Int32, Float) in
                (entry.id, entry.value * (entry.id >= 0 ? rarity[Int(entry.id)] : group == .word ? 0 : group.usesRarity ? log(1 + common) * 0.5 : 1))
            }
            let kept = group == .word ? Array(entries.sorted { $0.1 > $1.1 }.prefix(PlotWords.maximumPerTitle)) : entries
            let length = kept.reduce(Float(0)) { $0 + $1.1 * $1.1 }.squareRoot()
            guard length > 0 else { continue }
            weightedOwn += kept.map { ($0.0, $0.1 * group.weight.squareRoot() / length) }
        }
        for (id, value) in weightedOwn where id >= 0 {
            for posting in Int(postingOffsets[Int(id)])..<Int(postingOffsets[Int(id) + 1]) {
                similarity[Int(postingTitles[posting])] += value * postingValues[posting]
            }
        }
        vectors.blend(seed.vector, into: &similarity)
        let listed = seed.similar.compactMap(TitleKey.init(storage:))
        for key in listed {
            if let known = index(of: key) { similarity[known] = min(1, similarity[known] + Self.providerListBonus) }
        }
        let seedKey = seed.key
        if let known = index(of: seedKey) {
            for other in similar[known] ?? [] where !listed.contains(where: { titles[Int(other)].key.matches($0) }) {
                similarity[Int(other)] = min(1, similarity[Int(other)] + Self.providerListBonus)
            }
        }
        if let franchise = TitleKey.franchise(of: seed.name) {
            for index in similarity.indices where franchises[index] == franchise {
                similarity[index] = min(1, similarity[index] + 0.3)
            }
        }
        return similarity
    }
}

/// Plot sentence vectors compared after taking out what every plot shares
/// (raw sentence vectors are all rather alike).
struct PlotVectorSpace: Sendable {
    static let share: Float = 0.22
    /// Fewer vectors than this say nothing about what is common.
    static let minimumCount = 20

    private let dimension: Int
    private let mean: [Float]
    /// Centred unit vectors, one after another; a zero vector for none.
    private let unit: [Float]
    private let has: [Bool]

    init(_ vectors: [[Int8]]) {
        let dimension = vectors.first { !$0.isEmpty }?.count ?? 0
        let has = vectors.map { $0.count == dimension && dimension > 0 }
        let count = has.count(where: { $0 })
        guard count >= Self.minimumCount else {
            self.dimension = 0
            mean = []
            unit = []
            self.has = []
            return
        }
        var mean = [Float](repeating: 0, count: dimension)
        for (vector, usable) in zip(vectors, has) where usable {
            for index in 0..<dimension { mean[index] += Float(vector[index]) }
        }
        for index in 0..<dimension { mean[index] /= Float(count) }
        var unit = [Float](repeating: 0, count: vectors.count * dimension)
        for (row, vector) in vectors.enumerated() where has[row] {
            Self.centre(vector, mean: mean).enumerated().forEach { unit[row * dimension + $0.offset] = $0.element }
        }
        self.dimension = dimension
        self.mean = mean
        self.unit = unit
        self.has = has
    }

    private static func centre(_ vector: [Int8], mean: [Float]) -> [Float] {
        let centred = zip(vector, mean).map { Float($0) - $1 }
        let length = centred.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        return length > 0 ? centred.map { $0 / length } : centred
    }

    /// Mixes a known title's plot likeness into feature likeness.
    func blend(_ index: Int, into similarity: inout [Float]) {
        guard dimension > 0, has[index] else { return }
        blend(unitVector: Array(unit[index * dimension..<(index + 1) * dimension]), into: &similarity)
    }

    func blend(_ vector: [Int8], into similarity: inout [Float]) {
        guard dimension > 0, vector.count == dimension else { return }
        blend(unitVector: Self.centre(vector, mean: mean), into: &similarity)
    }

    private func blend(unitVector: [Float], into similarity: inout [Float]) {
        unit.withUnsafeBufferPointer { unit in
            unitVector.withUnsafeBufferPointer { own in
                for row in similarity.indices where has[row] {
                    var dot: Float = 0
                    let start = row * dimension
                    for index in 0..<dimension { dot += unit[start + index] * own[index] }
                    similarity[row] = (1 - Self.share) * similarity[row] + Self.share * max(0, dot)
                }
            }
        }
    }
}
