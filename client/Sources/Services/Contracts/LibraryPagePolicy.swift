import CryptoKit
import Foundation

/// Shared page rules for persistence and portable backups, without SwiftData.
enum LibraryPagePolicy {
    static let maxNameLength = 60
    static let maxDescriptionLength = 500

    /// Trimmed and bounded; empty when nothing usable is left.
    static func normalizedDescription(_ raw: String) -> String {
        String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxDescriptionLength))
    }

    /// Trimmed, single-line and bounded; nil when nothing usable is left.
    static func normalizedName(_ raw: String) -> String? {
        let singleLine = raw.components(separatedBy: .newlines).joined(separator: " ")
        let trimmed = singleLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        // Trimmed again: the cut can end in a space, and a name must be its
        // own normalised form.
        return String(trimmed.prefix(maxNameLength)).trimmingCharacters(in: .whitespaces)
    }

    /// Hash multi-KB episode data to keep the unique index small.
    static func entryKey(pageID: String, itemID: String, episodeData: String?) -> String {
        guard let episodeData else { return pageID + "|" + itemID }
        let digest = SHA256.hash(data: Data(episodeData.utf8))
        return pageID + "|" + itemID + "|" + digest.hexString
    }
}
