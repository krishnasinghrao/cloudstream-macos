import Foundation

/// A note on one episode, one moment or both (a craft or scene note). The
/// title's own note stays in `StoredMediaItem.userNote`.
struct SceneNote: Codable, Sendable, Equatable {
    var season: Int?
    var episode: Int?
    /// Seconds into the film or episode; nil for the whole episode.
    var timestampSeconds: Double?
    var text: String
    var updatedAt: Date

    /// Where the note sits: one note per episode and moment.
    var key: String { SceneNotes.key(season: season, episode: episode, timestampSeconds: timestampSeconds) }
}

/// Reads and writes `StoredMediaItem.sceneNotesData`. Bounded so one title's
/// notes stay small: a note is at most `maxTextLength` characters and a title
/// keeps at most `maxNotes`, the newest.
enum SceneNotes {
    static let maxNotes = 500
    static let maxTextLength = 4_000

    /// Moments are kept to a tenth of a second.
    static func roundedTimestamp(_ seconds: Double?) -> Double? {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        return (seconds * 10).rounded() / 10
    }

    static func key(season: Int?, episode: Int?, timestampSeconds: Double?) -> String {
        let time = roundedTimestamp(timestampSeconds).map { String(format: "%.1f", $0) } ?? "-"
        return "\(season.map(String.init) ?? "-")|\(episode.map(String.init) ?? "-")|\(time)"
    }

    static func decode(_ data: String) -> [SceneNote] {
        guard !data.isEmpty, let bytes = data.data(using: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return (try? decoder.decode([SceneNote].self, from: bytes)) ?? []
    }

    static func encode(_ notes: [SceneNote]) -> String {
        guard !notes.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(sorted(notes))).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    /// Season, episode, then moment; notes without one come first.
    static func sorted(_ notes: [SceneNote]) -> [SceneNote] {
        notes.sorted { a, b in
            let seasons: (Int, Int) = (a.season ?? -1, b.season ?? -1)
            if seasons.0 != seasons.1 { return seasons.0 < seasons.1 }
            let episodes: (Int, Int) = (a.episode ?? -1, b.episode ?? -1)
            if episodes.0 != episodes.1 { return episodes.0 < episodes.1 }
            let times: (Double, Double) = (a.timestampSeconds ?? -1, b.timestampSeconds ?? -1)
            if times.0 != times.1 { return times.0 < times.1 }
            return a.updatedAt < b.updatedAt
        }
    }

    /// Replaces the note at its key, or removes it when `text` is empty.
    static func setting(_ notes: [SceneNote], season: Int?, episode: Int?, timestampSeconds: Double?,
                        text: String?, at date: Date = Date()) -> [SceneNote] {
        let time = roundedTimestamp(timestampSeconds)
        let key = key(season: season, episode: episode, timestampSeconds: time)
        var result = notes.filter { $0.key != key }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty {
            result.append(SceneNote(season: season, episode: episode, timestampSeconds: time,
                                    text: String(trimmed.prefix(maxTextLength)), updatedAt: date))
        }
        return bounded(result)
    }

    /// Both sides' notes; where both have a note at the same place the newer one wins.
    /// Incoming notes come from backup files, so each is held to the rules a
    /// note made in the app follows: trimmed, not empty, bounded, and a
    /// moment that is a finite, non-negative time.
    static func merged(_ local: [SceneNote], _ incoming: [SceneNote]) -> [SceneNote] {
        var byKey: [String: SceneNote] = [:]
        for note in local + incoming.compactMap(normalized) {
            if let kept = byKey[note.key], kept.updatedAt >= note.updatedAt { continue }
            byKey[note.key] = note
        }
        return bounded(Array(byKey.values))
    }

    /// A note as the app would store it, or nil when it has no text.
    static func normalized(_ note: SceneNote) -> SceneNote? {
        let text = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var result = note
        result.text = String(text.prefix(maxTextLength))
        result.timestampSeconds = roundedTimestamp(note.timestampSeconds)
        result.season = note.season.flatMap { $0 >= 0 ? $0 : nil }
        result.episode = note.episode.flatMap { $0 >= 0 ? $0 : nil }
        return result
    }

    private static func bounded(_ notes: [SceneNote]) -> [SceneNote] {
        guard notes.count > maxNotes else { return notes }
        return Array(notes.sorted { $0.updatedAt > $1.updatedAt }.prefix(maxNotes))
    }
}
