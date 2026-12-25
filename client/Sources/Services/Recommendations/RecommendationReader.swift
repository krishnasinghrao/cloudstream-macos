import Foundation
import SwiftData

/// Reads everything the recommender uses out of the profile's store, off the
/// main thread, as plain values (ADR-0027). Nothing here is sent anywhere.
enum RecommendationReader {
    struct Stores: Sendable {
        /// The active profile's library.
        let library: ModelContainer
        /// The Mac's downloads.
        let downloads: ModelContainer
    }

    struct Input: Sendable {
        var titles: [RecommendationTitle] = []
        var plays: [ViewingHabits.Play] = []
        /// Titles Continue Watching starts with.
        var continuing: Set<String> = []
    }

    /// Continue Watching's first titles, when used lately, need no second place.
    static let continuingCount = 10
    static let continuingDays: TimeInterval = 14 * 24 * 60 * 60
    /// Homepage titles considered while the library is small.
    static let homepageLimit = 200

    /// - Parameter installed: IDs and names of installed providers; nil while
    ///   unknown, when every title counts as playable.
    static func read(_ stores: Stores, installed: Set<String>?, homepage: [SearchResultDto], now: Date,
                     calendar: Calendar = .current) throws -> Input {
        let context = ModelContext(stores.library)
        context.autosaveEnabled = false
        let downloads = ModelContext(stores.downloads)
        downloads.autosaveEnabled = false

        let rows = try context.fetch(FetchDescriptor<StoredMediaItem>())
        let ids = Set(rows.map(\.id))
        let primaries = rows.filter { row in row.mergedIntoID.map { !ids.contains($0) } ?? true }
        let sources = Dictionary(grouping: rows.filter { row in row.mergedIntoID.map { ids.contains($0) } ?? false }) { $0.mergedIntoID ?? "" }
        let facts = Dictionary(try context.fetch(FetchDescriptor<TitleFacts>()).map { ($0.itemID, $0) }, uniquingKeysWith: { first, _ in first })
        let signals = Dictionary(try context.fetch(FetchDescriptor<TitleSignal>()).map { ($0.itemID, $0) }, uniquingKeysWith: { first, _ in first })
        let history = try readHistory(context)
        let pages = try readPages(context)
        var stills: [String: Int] = [:]
        for still in try context.fetch(FetchDescriptor<GalleryStill>()) where still.localDownloadID == nil && !still.providerURL.isEmpty {
            stills[LibraryIdentity.key(providerID: still.providerID, providerName: still.providerName, url: still.providerURL), default: 0] += 1
        }
        // Names alone would take one "Dune" for another: the provider has to
        // agree too, and a film's file is not one of a show's.
        func fileKey(_ name: String) -> TitleKey { TitleKey(name: name, mediaType: "", year: nil) }
        let files = Dictionary(grouping: try downloads.fetch(FetchDescriptor<DownloadRecord>()).filter { $0.statusRaw == 4 }) { fileKey($0.title).text }
        func isFile(_ record: DownloadRecord, of row: StoredMediaItem) -> Bool {
            let type = row.mediaType.lowercased()
            let isShow = row.knownEpisodeCount > 0 || type == "tvseries" || type == "asiandrama"
            let isMovie = row.knownEpisodeCount == 0 && TitleKey.family(of: type) == "movie"
            guard fileKey(record.title).matches(fileKey(row.title)), !(record.isFilm ? isShow : isMovie) else { return false }
            guard let id = record.providerID, !id.isEmpty, let own = row.providerID, !own.isEmpty else { return record.provider == row.providerName }
            return id == own
        }
        let today = RecommendationEngine.day(of: now, calendar: calendar)

        func isInstalled(_ id: String?, _ name: String) -> Bool {
            guard let installed else { return true }
            guard let id, !id.isEmpty else { return installed.contains(name) }
            return installed.contains(id)
        }

        var input = Input()
        input.plays = history.plays
        let continuing = primaries.filter(LibraryStore.isInProgress).sorted { $0.lastUpdated > $1.lastUpdated }.prefix(continuingCount)
        input.continuing = Set(continuing.filter { now.timeIntervalSince($0.lastUpdated) < continuingDays }.map(\.id))

        var known: [String: [TitleKey]] = [:]
        func add(_ title: RecommendationTitle) {
            input.titles.append(title)
            known[title.key.text, default: []].append(title.key)
        }
        func isKnown(_ key: TitleKey) -> Bool { known[key.text]?.contains { $0.matches(key) } ?? false }

        for primary in primaries where PlaybackKind.catalogue(primary.mediaType) != .live && primary.mediaType != "Download" {
            let all = [primary] + (sources[primary.id] ?? [])
            var title = RecommendationTitle(id: primary.id, name: primary.title, mediaType: primary.mediaType)
            title.sources = all.filter { isInstalled($0.providerID, $0.providerName) }.map {
                .init(id: $0.id, providerName: $0.providerName, providerID: $0.providerID, url: $0.providerURL)
            }
            title.year = all.lazy.compactMap(\.releaseYear).first
            title.releaseDate = all.lazy.compactMap(\.releaseDate).first
            title.runtimeMinutes = all.lazy.compactMap(\.runtimeMinutes).first
            title.posterURL = primary.displayPosterURL ?? all.lazy.compactMap(\.displayPosterURL).first
            describe(&title, facts: all.compactMap { facts[$0.id] })
            if title.backdropURL == nil {
                title.backdropURL = all.lazy.compactMap { row in row.bannerURL.flatMap { $0 != row.posterURL && !$0.isEmpty ? $0 : nil } }.first
            }

            title.status = primary.watchType
            title.isFavorite = primary.isFavorite
            title.rating = primary.userRating
            var listed = Set<String>()
            title.pages = all.flatMap { pages[$0.id] ?? [] }.sorted { $0.addedAt < $1.addedAt }.filter { listed.insert($0.id).inserted }
            title.savedAt = savedAt(primary, pages: title.pages)
            title.hasNote = !(primary.userNote ?? "").isEmpty || !primary.sceneNotesData.isEmpty
            title.hasCustomPoster = primary.customPosterRef != nil
            title.newEpisodes = primary.newEpisodeCount

            var last = [primary.watchTypeUpdatedAt, primary.ratingUpdatedAt, primary.noteUpdatedAt, primary.favoriteUpdatedAt].compactMap { $0 }
            for row in all {
                let played = history.byItem[row.id]
                title.watchedEpisodes = max(title.watchedEpisodes, played?.watched ?? 0)
                title.startedEpisodes = max(title.startedEpisodes, played?.started ?? 0)
                title.filmWatched = title.filmWatched || played?.filmWatched == true
                if let date = played?.last { last.append(date) }
                for file in files.isEmpty ? [] : files[fileKey(row.title).text] ?? [] where isFile(file, of: row) {
                    title.isDownloaded = true
                    // Played from Downloads, it has a history of its own.
                    guard let played = history.byItem[LibraryIdentity.localDownload(file.id)] else { continue }
                    title.playedElsewhere = true
                    title.filmWatched = title.filmWatched || (file.isFilm && played.filmWatched)
                    if let date = played.last { last.append(date) }
                }
                title.stills += stills[row.id] ?? 0
                if row.knownEpisodeCount > 0, let watched = played?.watched, watched >= row.knownEpisodeCount { title.isCaughtUp = true }
            }
            // Play starts the first source that can be opened, at that one's
            // own position: another's would promise a place it doesn't know.
            let opened = all.first { isInstalled($0.providerID, $0.providerName) }
            let latest = all.filter { $0.progressSeconds > 10 }.max { ($0.progressUpdatedAt ?? $0.lastUpdated) < ($1.progressUpdatedAt ?? $1.lastUpdated) }
            if let latest {
                last.append(latest.progressUpdatedAt ?? latest.lastUpdated)
                if let opened, opened.id != latest.id { title.playedElsewhere = true }
            }
            if let row = opened ?? latest {
                title.positionLabel = row.episodePositionLabel
                if row.progressSeconds > 10 {
                    title.progress = row.displayProgress
                    title.hasResumePoint = !WatchProgressPolicy.isWatched(position: row.progressSeconds, duration: row.totalDurationSeconds)
                }
            }
            title.lastActivity = last.max()

            for row in all {
                guard let signal = signals[row.id] else { continue }
                title.exposure = max(title.exposure, signal.exposure(day: today, now: now))
                title.isDismissed = title.isDismissed || signal.dismissedAt != nil
                // Looked at, then taken out of the library: that was the answer.
                if primary.watchType == nil, let removed = primary.watchTypeUpdatedAt, let opened = signal.lastOpened, opened < removed { continue }
                title.opens += signal.opens
                title.lastOpened = [title.lastOpened, signal.lastOpened].compactMap { $0 }.max()
            }
            add(title)
        }

        // Pages the user opened and never saved.
        for signal in signals.values.sorted(by: { $0.itemID < $1.itemID }) where !ids.contains(signal.itemID) && !signal.name.isEmpty {
            var title = RecommendationTitle(id: signal.itemID, name: signal.name, mediaType: signal.mediaType, origin: .visit)
            title.year = signal.year
            guard !isKnown(title.key) else { continue }
            if isInstalled(signal.providerID, signal.providerName) {
                title.sources = [.init(id: signal.itemID, providerName: signal.providerName, providerID: signal.providerID, url: signal.url)]
            }
            title.runtimeMinutes = signal.runtimeMinutes
            title.posterURL = signal.posterURL
            title.posterHeaders = signal.posterHeaders
            describe(&title, facts: [facts[signal.itemID]].compactMap { $0 })
            title.stills = stills[signal.itemID] ?? 0
            title.opens = signal.opens
            title.lastOpened = signal.lastOpened
            title.exposure = signal.exposure(day: today, now: now)
            title.isDismissed = signal.dismissedAt != nil
            add(title)
        }

        for result in homepage.prefix(homepageLimit) {
            var title = RecommendationTitle(id: result.id, name: result.name, mediaType: result.type, origin: .homepage)
            title.year = result.year
            guard !ids.contains(result.id), title.key.isUsable, !isKnown(title.key), isInstalled(result.providerId, result.provider) else { continue }
            title.sources = [.init(id: result.id, providerName: result.provider, providerID: result.providerId, url: result.url)]
            title.posterURL = result.posterUrl
            title.posterHeaders = result.posterHeaders
            title.score = result.score
            if let signal = signals[result.id] {
                title.exposure = signal.exposure(day: today, now: now)
                title.isDismissed = signal.dismissedAt != nil
            }
            add(title)
        }
        return input
    }

    /// The first source that knows a fact gives it.
    private static func describe(_ title: inout RecommendationTitle, facts: [TitleFacts]) {
        title.genres = facts.lazy.map(\.genres).first { !$0.isEmpty } ?? []
        title.people = facts.lazy.map(\.people).first { !$0.isEmpty } ?? []
        title.plot = facts.lazy.compactMap(\.plot).first
        title.score = facts.lazy.compactMap(\.score).first
        title.contentRating = facts.lazy.compactMap(\.contentRating).first
        title.backdropURL = facts.lazy.compactMap(\.backdropURL).first
        title.logoURL = facts.lazy.compactMap(\.logoURL).first
        title.similar = facts.lazy.map(\.similar).first { !$0.isEmpty } ?? []
        title.vector = facts.lazy.compactMap(\.plotVector).first { !$0.isEmpty }?.map { Int8(bitPattern: $0) } ?? []
    }

    /// When the title was put where it is kept; older rows know only when
    /// they were created.
    private static func savedAt(_ row: StoredMediaItem, pages: [RecommendationTitle.Page]) -> Date? {
        guard row.watchType != nil || row.isFavorite || !pages.isEmpty else { return nil }
        let dates = [row.watchType == nil ? nil : row.watchTypeUpdatedAt, row.isFavorite ? row.favoriteUpdatedAt : nil, pages.first?.addedAt]
        return dates.compactMap { $0 }.min() ?? row.createdAt
    }

    private struct Played {
        var watched = 0
        var started = 0
        var filmWatched = false
        var last: Date?
    }

    private static func readHistory(_ context: ModelContext) throws -> (byItem: [String: Played], plays: [ViewingHabits.Play]) {
        var descriptor = FetchDescriptor<EpisodeProgress>(predicate: #Predicate { $0.positionSeconds > 0 || $0.watched })
        // Episode data strings can be long, and none of them are used.
        descriptor.propertiesToFetch = [\.itemID, \.season, \.episode, \.audio, \.positionSeconds, \.watched, \.updatedAt, \.kind]
        // One episode may have a row for each way its provider wrote it.
        var counted = Set<String>()
        func isFirst(_ row: EpisodeProgress, as count: String) -> Bool {
            guard let season = row.season, let episode = row.episode else { return true }
            return counted.insert("\(row.itemID)|\(season)|\(episode)|\(row.audio ?? "")|\(count)").inserted
        }
        var byItem: [String: Played] = [:]
        var plays: [ViewingHabits.Play] = []
        for row in try context.fetch(descriptor) {
            var played = byItem[row.itemID] ?? Played()
            if row.isMovie { played.filmWatched = played.filmWatched || row.watched } else {
                if row.watched, isFirst(row, as: "watched") { played.watched += 1 }
                if isFirst(row, as: "started") { played.started += 1 }
            }
            // A row marked watched by hand was not played then.
            if row.positionSeconds > 0 { plays.append(.init(date: row.updatedAt, isFilm: row.isMovie)) }
            played.last = max(played.last ?? row.updatedAt, row.updatedAt)
            byItem[row.itemID] = played
        }
        return (byItem, plays)
    }

    private static func readPages(_ context: ModelContext) throws -> [String: [RecommendationTitle.Page]] {
        let names = Dictionary(try context.fetch(FetchDescriptor<LibraryPage>()).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var pages: [String: [RecommendationTitle.Page]] = [:]
        for entry in try context.fetch(FetchDescriptor<LibraryPageEntry>()) {
            guard let name = names[entry.pageID] else { continue }
            pages[entry.itemID, default: []].append(.init(id: entry.pageID, name: name, addedAt: entry.addedAt))
        }
        return pages
    }
}
