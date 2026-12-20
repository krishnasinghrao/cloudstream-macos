import AppKit
import CryptoKit
import Foundation
import Observation
import Security

/// Scoped bearer-token storage and validation for the local MCP bridge.
/// Tokens live in the Keychain (`GenericPasswordKeychain`, this-device-only)
/// and are never written to `UserDefaults`, logs, or `bridge.json`.
enum MCPTokenStore {
    static let keychainService = "com.lagradost.cloudstreammac.mcp"
    static let keychainAccount = "default-client"

    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            bytes = bytes.map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func readToken() -> String? {
        guard let data = GenericPasswordKeychain.read(service: keychainService, account: keychainAccount),
              let token = String(data: data, encoding: .utf8),
              token.count >= 32 else {
            return nil
        }
        return token
    }

    @discardableResult
    static func saveToken(_ token: String) -> Bool {
        GenericPasswordKeychain.save(Data(token.utf8), service: keychainService, account: keychainAccount) == errSecSuccess
    }

    static func deleteToken() {
        GenericPasswordKeychain.delete(service: keychainService, account: keychainAccount)
    }

    static func rotateToken() -> String {
        let token = generateToken()
        saveToken(token)
        return token
    }

    /// Constant-time comparison over UTF-8 bytes so timing never leaks token prefixes.
    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count, !a.isEmpty else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) {
            diff |= x ^ y
        }
        return diff == 0
    }

    /// Non-secret 8-hex-char fingerprint for audit logs.
    static func clientFingerprint(_ token: String) -> String {
        guard !token.isEmpty else { return "none" }
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// Extracts bearer token from `Authorization: Bearer <token>`.
    static func bearerToken(from header: String?) -> String? {
        guard let header else { return nil }
        let prefix = "Bearer "
        guard header.hasPrefix(prefix) else { return nil }
        let token = String(header.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }
}

/// DNS-rebinding and cross-origin browser defence for the loopback HTTP bridge.
enum MCPLoopbackGuard {
    private static let allowedHostNames: Set<String> = ["127.0.0.1", "localhost", "[::1]"]

    static func isLoopbackHost(_ header: String?) -> Bool {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty, raw.count <= 64 else {
            return false
        }
        let hostName: String
        if raw.hasPrefix("[") {
            guard let close = raw.firstIndex(of: "]") else { return false }
            hostName = String(raw[...close])
        } else {
            hostName = String(raw.prefix(while: { $0 != ":" }))
        }
        let remainder = String(raw.dropFirst(hostName.count))
        if !remainder.isEmpty {
            guard remainder.hasPrefix(":"),
                  remainder.count >= 2,
                  remainder.count <= 6,
                  remainder.dropFirst().allSatisfy(\.isASCII),
                  remainder.dropFirst().allSatisfy(\.isNumber),
                  let port = Int(remainder.dropFirst()),
                  (1...65_535).contains(port) else {
                return false
            }
        }
        return allowedHostNames.contains(hostName)
    }

    /// CLI MCP clients send no `Origin` header; browser-originated requests do.
    static func isAllowedOrigin(_ header: String?) -> Bool {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        return false
    }
}

/// Per-tier token-bucket rate limiter protecting the app and providers from runaway AI loops.
actor MCPRateLimiter {
    private struct Bucket {
        var tokens: Double
        var lastRefill: ContinuousClock.Instant
    }

    private struct Spec {
        let capacity: Double
        let refillPerSecond: Double
    }

    private static let specs: [MCPToolTier: Spec] = [
        .readOnly: Spec(capacity: 60, refillPerSecond: 20),
        .reversibleWrite: Spec(capacity: 20, refillPerSecond: 5),
        .highTrust: Spec(capacity: 4, refillPerSecond: 0.2),
    ]

    private var buckets: [MCPToolTier: Bucket] = [:]
    private let clock = ContinuousClock()

    func tryAcquire(tier: MCPToolTier, now: ContinuousClock.Instant? = nil) -> Bool {
        let instant = now ?? clock.now
        let spec = Self.specs[tier] ?? Spec(capacity: 20, refillPerSecond: 5)
        var bucket = buckets[tier] ?? Bucket(tokens: spec.capacity, lastRefill: instant)
        let elapsed = bucket.lastRefill.duration(to: instant)
        let seconds = max(0, Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
        bucket.tokens = min(spec.capacity, bucket.tokens + seconds * spec.refillPerSecond)
        bucket.lastRefill = instant
        if bucket.tokens >= 1.0 {
            bucket.tokens -= 1.0
            buckets[tier] = bucket
            return true
        }
        buckets[tier] = bucket
        return false
    }

    func reset() {
        buckets.removeAll()
    }
}

/// Bounded, metadata-only audit log displayed in Settings → Advanced → AI / MCP.
/// Never stores arguments, tokens, cookies, notes, full URLs, or response payloads.
@MainActor
@Observable
final class MCPAuditLog {
    private(set) var entries: [MCPAuditEntry] = []
    private let capacity: Int

    init(capacity: Int = MCPLimits.maxAuditEntries) {
        self.capacity = max(1, capacity)
    }

    func record(
        tool: String,
        tier: MCPToolTier,
        outcome: String,
        clientId: String,
        durationMs: Int
    ) {
        let entry = MCPAuditEntry(
            tool: Self.sanitize(tool),
            tier: tier,
            outcome: Self.sanitize(outcome),
            clientId: Self.sanitize(clientId),
            durationMs: durationMs
        )
        entries.insert(entry, at: 0)
        if entries.count > capacity {
            entries.removeLast(entries.count - capacity)
        }
    }

    func clear() {
        entries.removeAll()
    }

    /// Strips control characters and bounds length so untrusted tool names cannot spoof log lines.
    static func sanitize(_ raw: String) -> String {
        let cleaned = raw.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar)
        }
        let text = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces)
        return String(text.prefix(64))
    }
}

/// Structured prompt shown natively in-app before Tier 2 (when auto-approve is off)
/// and ALWAYS before Tier 3 actions.
struct MCPConfirmationRequest: Sendable, Equatable {
    let tool: String
    let tier: MCPToolTier
    let title: String
    let detail: String
    let warning: String?

    init(tool: String, tier: MCPToolTier, title: String, detail: String, warning: String? = nil) {
        self.tool = tool
        self.tier = tier
        self.title = title
        self.detail = detail
        self.warning = warning
    }
}

enum MCPNativeConfirmation {
    @MainActor
    static func prompt(_ request: MCPConfirmationRequest) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = request.tier == .highTrust ? .warning : .informational
        alert.messageText = request.title
        var body = "An AI client requested \(request.tool) (\(request.tier.displayName)).\n\n\(request.detail)"
        if let warning = request.warning, !warning.isEmpty {
            body += "\n\nWarning: \(warning)"
        }
        alert.informativeText = body
        // Cancel is the default button so an accidental Return never approves a mutation.
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: request.tier == .highTrust ? "Confirm Action" : "Allow Once")
        return alert.runModal() == .alertSecondButtonReturn
    }
}
