import Foundation
import SwiftData

/// One source's learned record for one title (3.5, PLAY-21): a fading
/// score and an event count, updated only on play events. Additive schema:
/// a new model whose every field has a default (ADR-0011), so existing
/// stores migrate lightweight. Not part of backups: it is relearned by use.
@Model
final class LearnedSource {
    /// "itemID|sourceKey".
    @Attribute(.unique) var id: String = ""
    /// `StoredMediaItem.id` ("provider|url").
    var itemID: String = ""
    /// The extension (`providerKey`), for the head start across its shows.
    var providerKey: String = ""
    /// `SourceLearning.key`: the source and its quality ("source@1080").
    /// Records from before that held the source alone and are cleared once.
    var sourceKey: String = ""
    var host: String?
    var quality: Int?
    var score: Double = 0
    var events: Int = 0
    var updatedAt: Date = Date()

    init(itemID: String, providerKey: String, sourceKey: String) {
        id = "\(itemID)|\(sourceKey)"
        self.itemID = itemID
        self.providerKey = providerKey
        self.sourceKey = sourceKey
    }

    var record: SourceLearning.Record {
        SourceLearning.Record(sourceKey: sourceKey, host: host, quality: quality, score: score, events: events, updatedAt: updatedAt)
    }
}
