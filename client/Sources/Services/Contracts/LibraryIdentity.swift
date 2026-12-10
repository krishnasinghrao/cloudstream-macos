import CryptoKit
import Foundation

/// Stable provider IDs identify installations; display names do not. Length
/// framing avoids separator collisions and original URL bytes remain intact.
enum LibraryIdentity {
    static let version = 2
    static func remote(providerID: String, url: String) -> String {
        let framed = "\(providerID.utf8.count):\(providerID)\(url.utf8.count):\(url)"
        let digest = SHA256.hash(data: Data(framed.utf8))
        return "remote-v2:" + digest.hexString
    }

    static func localDownload(_ id: UUID) -> String { "local-download-v2:" + id.uuidString.lowercased() }
    static func downloadID(from key: String) -> UUID? {
        let prefix = "local-download-v2:"
        guard key.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(key.dropFirst(prefix.count)))
    }
    /// Any key in the local-download namespace, whether or not its UUID
    /// parses: what a portable backup never carries (DATA-01).
    static func isLocalDownload(_ key: String) -> Bool { key.hasPrefix("local-download-v2:") }

    static func legacy(providerName: String, url: String) -> String { "\(providerName)|\(url)" }

    static func key(providerID: String?, providerName: String, url: String) -> String {
        guard let providerID, !providerID.isEmpty else { return legacy(providerName: providerName, url: url) }
        return remote(providerID: providerID, url: url)
    }
}
