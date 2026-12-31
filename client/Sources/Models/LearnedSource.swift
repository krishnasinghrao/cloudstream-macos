import Foundation
import SwiftData

/// What versions up to 1.7 learned about a title's sources. Empty since
/// (`LibraryStore.clearLegacyLearnedSources`); the model stays, so that
/// a library opens in an older version too (ADR-0039).
@Model
final class LearnedSource {
    @Attribute(.unique) var id: String = ""
    var itemID: String = ""
    var providerKey: String = ""
    var sourceKey: String = ""
    var host: String?
    var quality: Int?
    var score: Double = 0
    var events: Int = 0
    var updatedAt: Date = Date()

    init(itemID: String, sourceKey: String) {
        id = "\(itemID)|\(sourceKey)"
        self.itemID = itemID
        self.sourceKey = sourceKey
    }
}
