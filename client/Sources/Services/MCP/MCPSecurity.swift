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

    enum ReadResult: Equatable {
        case found(String)
        /// Nothing usable is saved.
        case missing
        /// A token may be there, but macOS doesn't let the app read it.
        case locked
        case unavailable
    }

    static func readTokenResult() -> ReadResult {
        switch GenericPasswordKeychain.readResult(service: keychainService, account: keychainAccount) {
        case .found(let data):
            guard let token = String(data: data, encoding: .utf8), token.count >= 32 else { return .missing }
            return .found(token)
        case .missing: return .missing
        case .locked: return .locked
        case .unavailable: return .unavailable
        }
    }

    @discardableResult
    static func saveToken(_ token: String) -> Bool {
        GenericPasswordKeychain.save(Data(token.utf8), service: keychainService, account: keychainAccount) == errSecSuccess
    }

    static func deleteToken() {
        GenericPasswordKeychain.delete(service: keychainService, account: keychainAccount)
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

/// Token-bucket rate limiter protecting the app and providers from runaway AI loops.
/// Every call spends from its tier's bucket; calls that reach provider or
/// repository hosts also spend from the smaller `network` bucket.
actor MCPRateLimiter {
    private struct Bucket {
        var tokens: Double
        var lastRefill: ContinuousClock.Instant
    }

    struct Spec: Sendable {
        let capacity: Double
        let refillPerSecond: Double
    }

    static let networkBucket = "network"

    static let defaultSpecs: [String: Spec] = [
        MCPToolTier.readOnly.label: Spec(capacity: 60, refillPerSecond: 20),
        MCPToolTier.reversibleWrite.label: Spec(capacity: 20, refillPerSecond: 5),
        MCPToolTier.highTrust.label: Spec(capacity: 6, refillPerSecond: 0.2),
        networkBucket: Spec(capacity: 8, refillPerSecond: 0.5),
    ]

    private let specs: [String: Spec]
    private var buckets: [String: Bucket] = [:]
    private let clock = ContinuousClock()

    init(specs: [String: Spec] = MCPRateLimiter.defaultSpecs) {
        self.specs = specs
    }

    func tryAcquire(tier: MCPToolTier, now: ContinuousClock.Instant? = nil) -> Bool {
        tryAcquire(buckets: [tier.label], now: now)
    }

    /// Takes one token from every named bucket, or from none when any is empty.
    func tryAcquire(buckets names: [String], now: ContinuousClock.Instant? = nil) -> Bool {
        let instant = now ?? clock.now
        var refilled: [String: Bucket] = [:]
        for name in names {
            let spec = specs[name] ?? Spec(capacity: 20, refillPerSecond: 5)
            var bucket = buckets[name] ?? Bucket(tokens: spec.capacity, lastRefill: instant)
            let elapsed = bucket.lastRefill.duration(to: instant)
            let seconds = max(0, Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
            bucket.tokens = min(spec.capacity, bucket.tokens + seconds * spec.refillPerSecond)
            bucket.lastRefill = max(bucket.lastRefill, instant)
            refilled[name] = bucket
        }
        let allowed = refilled.values.allSatisfy { $0.tokens >= 1.0 }
        for (name, var bucket) in refilled {
            if allowed { bucket.tokens -= 1.0 }
            buckets[name] = bucket
        }
        return allowed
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
///
/// Titles, extension and repository names come from providers and
/// repositories, so text that reaches the prompt is cleaned here: no control
/// or invisible formatting characters (which could reorder or hide words),
/// a one-line title, and bounded lengths.
struct MCPConfirmationRequest: Sendable, Equatable {
    let tool: String
    let tier: MCPToolTier
    let title: String
    let detail: String
    let warning: String?

    init(tool: String, tier: MCPToolTier, title: String, detail: String, warning: String? = nil) {
        self.tool = Self.clean(tool, keepNewlines: false, limit: 64)
        self.tier = tier
        self.title = Self.clean(title, keepNewlines: false, limit: 160)
        self.detail = Self.clean(detail, keepNewlines: true, limit: 2_000)
        self.warning = warning.map { Self.clean($0, keepNewlines: true, limit: 500) }
    }

    /// An untrusted name for a prompt: one line, at most [limit] characters, in quotes.
    static func quoted(_ untrusted: String, limit: Int = 80) -> String {
        "“\(clean(untrusted, keepNewlines: false, limit: limit))”"
    }

    /// Removes control and format characters (bidirectional overrides,
    /// zero-width marks), folds runs of white space and caps the length.
    static func clean(_ raw: String, keepNewlines: Bool, limit: Int) -> String {
        var scalars = String.UnicodeScalarView()
        var lastWasSpace = false
        for scalar in raw.unicodeScalars {
            if keepNewlines && scalar == "\n" {
                scalars.append(scalar)
                lastWasSpace = false
                continue
            }
            let isSpace = scalar.properties.isWhitespace || CharacterSet.controlCharacters.contains(scalar)
            if isSpace {
                if !lastWasSpace { scalars.append(" ") }
                lastWasSpace = true
                continue
            }
            if scalar.properties.generalCategory == .format { continue }
            scalars.append(scalar)
            lastWasSpace = false
        }
        let text = String(scalars).trimmingCharacters(in: .whitespaces)
        guard text.count > limit else { return text }
        return String(text.prefix(max(1, limit - 1))) + "…"
    }
}

/// Native confirmation for MCP actions. Prompts run one at a time, bring
/// CloudStream to the front, default to Cancel, and count as Cancel when
/// nobody answers within `MCPLimits.confirmationTimeoutSeconds`. A prompt
/// whose authority ends (the app locks, the token changes, MCP is turned off
/// or the caller leaves) is never shown, or closes as Cancel while it is open.
@MainActor
enum MCPNativeConfirmation {
    private static var queueTail: Task<Void, Never>?

    static func prompt(_ request: MCPConfirmationRequest, isStillValid: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        let previous = queueTail
        let turn = Task { @MainActor () -> Bool in
            await previous?.value
            guard isStillValid() else { return false }
            // The alert runs from the run loop itself, not from this task: a
            // task is a job of the main queue, which serves nothing else until
            // it ends, so downloads, the player and the lock would stand still.
            return await withCheckedContinuation { continuation in
                RunLoop.main.perform(inModes: [.default]) {
                    MainActor.assumeIsolated {
                        continuation.resume(returning: present(request, isStillValid: isStillValid))
                    }
                }
            }
        }
        queueTail = Task { @MainActor in _ = await turn.value }
        return await turn.value
    }

    private static func present(_ request: MCPConfirmationRequest, isStillValid: @escaping @MainActor @Sendable () -> Bool) -> Bool {
        // It may have waited for the run loop since the last check.
        guard isStillValid() else { return false }
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = request.tier == .highTrust ? .critical : .informational
        alert.messageText = request.title
        var body = "An AI assistant connected through MCP asks to run \(request.tool) (\(request.tier.displayName)).\n\n\(request.detail)"
        if let warning = request.warning, !warning.isEmpty {
            body += "\n\n\(warning)"
        }
        body += "\n\nIf you didn't expect this, choose Cancel."
        alert.informativeText = body
        // Cancel is the default button so an accidental Return never approves a change.
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: request.tier == .highTrust ? "Confirm" : "Allow Once")
        let deadline = Date().addingTimeInterval(MCPLimits.confirmationTimeoutSeconds)
        let watch = Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                if Date() >= deadline || !isStillValid() { NSApp.abortModal() }
            }
        }
        RunLoop.main.add(watch, forMode: .modalPanel)
        defer { watch.invalidate() }
        return alert.runModal() == .alertSecondButtonReturn
    }
}

/// Copies text that holds the MCP token. Clipboard managers that follow the
/// nspasteboard.org markers skip concealed, transient items, and the copy
/// stays on this Mac instead of reaching other devices through Universal
/// Clipboard.
@MainActor
enum MCPClipboard {
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    static func copySecret(_ text: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.setString(text, forType: .string)
        pasteboard.setString("", forType: concealedType)
        pasteboard.setString("", forType: transientType)
    }
}
