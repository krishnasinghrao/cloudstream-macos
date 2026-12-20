import Foundation
import Network
import Observation

/// Opt-in loopback HTTP bridge hosted inside the running CloudStream macOS app.
///
/// Security invariants:
/// - Disabled by default (`mcp.enabled == false`).
/// - Binds strictly to `127.0.0.1` on an ephemeral port via `NWListener`.
/// - Writes only `{version, port, pid}` to `~/.cloudstream-macos/mcp/bridge.json` (mode `0600`).
/// - Rejects non-loopback `Host` headers and any `Origin` header with `403`.
/// - Requires scoped Keychain bearer token (constant-time comparison).
/// - Rejects requests while `AppLock` is locked (`423`).
/// - Enforces request/response size bounds, per-tier rate limits, and redacted audit logging.
@MainActor
@Observable
final class MCPBridgeService {
    static let shared = MCPBridgeService()

    private static let enabledKey = "mcp.enabled"
    private static let autoApproveTier2Key = "mcp.autoApproveTier2"

    private let defaults: UserDefaults
    private let discoveryURL: URL
    private let rateLimiter = MCPRateLimiter()
    let auditLog = MCPAuditLog()

    private(set) var isRunning = false
    private(set) var port: Int?
    private(set) var lastError: String?
    private(set) var tokenFingerprint: String = "none"

    var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled {
                ensureTokenExists()
                start()
            } else {
                stop()
            }
        }
    }

    var autoApproveTier2: Bool {
        didSet {
            defaults.set(autoApproveTier2, forKey: Self.autoApproveTier2Key)
        }
    }

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored nonisolated private let queue = DispatchQueue(label: "com.lagradost.cloudstreammac.mcp-bridge")
    @ObservationIgnored private var activeTokenOverride: String?
    @ObservationIgnored private var lockCheck: @MainActor () -> Bool = { AppLock.shared.isLocked }
    @ObservationIgnored private var confirmPrompt: @MainActor @Sendable (MCPConfirmationRequest) async -> Bool = MCPNativeConfirmation.prompt
    @ObservationIgnored private var toolHandler: MCPToolDispatcher

    struct HTTPRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    struct HTTPResponse: Sendable {
        let status: Int
        let reason: String
        let body: Data

        static func json<T: Encodable>(_ status: Int, _ reason: String, _ value: T) -> HTTPResponse {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
            return HTTPResponse(status: status, reason: reason, body: data)
        }

        static func error(_ status: Int, _ reason: String, _ message: String) -> HTTPResponse {
            json(status, reason, ["error": message])
        }
    }

    init(
        defaults: UserDefaults = AppEnvironment.defaults,
        discoveryURL: URL = MCPBridgeDiscovery.defaultURL(),
        toolHandler: MCPToolDispatcher = MCPToolDispatcher.live(),
        tokenOverride: String? = nil,
        lockCheck: @escaping @MainActor () -> Bool = { AppLock.shared.isLocked },
        confirmPrompt: @escaping @MainActor @Sendable (MCPConfirmationRequest) async -> Bool = MCPNativeConfirmation.prompt
    ) {
        self.defaults = defaults
        self.discoveryURL = discoveryURL
        self.toolHandler = toolHandler
        self.activeTokenOverride = tokenOverride
        self.lockCheck = lockCheck
        self.confirmPrompt = confirmPrompt
        self.isEnabled = defaults.bool(forKey: Self.enabledKey)
        self.autoApproveTier2 = defaults.bool(forKey: Self.autoApproveTier2Key)
        if let token = currentToken() {
            self.tokenFingerprint = MCPTokenStore.clientFingerprint(token)
        }
    }

    func startIfEnabled() {
        guard isEnabled else { return }
        ensureTokenExists()
        start()
    }

    func currentToken() -> String? {
        if let activeTokenOverride { return activeTokenOverride }
        return MCPTokenStore.readToken()
    }

    @discardableResult
    func rotateToken() -> String {
        let token: String
        if activeTokenOverride != nil {
            token = MCPTokenStore.generateToken()
            activeTokenOverride = token
        } else {
            token = MCPTokenStore.rotateToken()
        }
        tokenFingerprint = MCPTokenStore.clientFingerprint(token)
        return token
    }

    func revokeToken() {
        if activeTokenOverride != nil {
            activeTokenOverride = ""
        } else {
            MCPTokenStore.deleteToken()
        }
        tokenFingerprint = "none"
    }

    private func ensureTokenExists() {
        if let token = currentToken(), !token.isEmpty {
            tokenFingerprint = MCPTokenStore.clientFingerprint(token)
            return
        }
        _ = rotateToken()
    }

    func configSnippet(executablePath: String = MCPBridgeService.defaultExecutablePath()) -> String {
        let token = currentToken() ?? "<generate-token-first>"
        let escapedPath = executablePath.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escapedToken = token.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
        {
          "mcpServers": {
            "cloudstream": {
              "command": "\(escapedPath)",
              "env": {
                "CLOUDSTREAM_MCP_TOKEN": "\(escapedToken)"
              }
            }
          }
        }
        """
    }

    nonisolated static func defaultExecutablePath() -> String {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/cloudstream-mcp").path
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        return "/Applications/CloudStream.app/Contents/MacOS/cloudstream-mcp"
    }

    func start() {
        guard listener == nil else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let nwListener = try NWListener(using: parameters)
            nwListener.stateUpdateHandler = { [weak self] state in
                let boundPort: Int?
                if case .ready = state {
                    boundPort = nwListener.port.map { Int($0.rawValue) }
                } else {
                    boundPort = nil
                }
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        if let boundPort {
                            self.port = boundPort
                            self.isRunning = true
                            self.lastError = nil
                            let discovery = MCPBridgeDiscovery(
                                version: MCPBridgeDiscovery.currentVersion,
                                port: boundPort,
                                pid: ProcessInfo.processInfo.processIdentifier
                            )
                            do {
                                try MCPBridgeDiscovery.write(discovery, to: self.discoveryURL)
                            } catch {
                                self.lastError = "Could not write MCP discovery file: \(error.localizedDescription)"
                            }
                            DaemonLog.client("mcp.started", fields: ["port": String(boundPort)])
                        }
                    case .failed(let error):
                        self.lastError = error.localizedDescription
                        self.isRunning = false
                        self.port = nil
                        MCPBridgeDiscovery.remove(at: self.discoveryURL)
                        DaemonLog.client("mcp.failed", fields: ["error": error.localizedDescription])
                    case .cancelled:
                        self.isRunning = false
                        self.port = nil
                    default:
                        break
                    }
                }
            }
            nwListener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            nwListener.start(queue: queue)
            self.listener = nwListener
        } catch {
            lastError = error.localizedDescription
            isRunning = false
            port = nil
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        port = nil
        MCPBridgeDiscovery.remove(at: discoveryURL)
        DaemonLog.client("mcp.stopped")
    }

    /// Evaluates one HTTP request against all MCP security gates. Exposed internally
    /// so `MCPServerTests` can test auth, Host/Origin, lock, rate limits, and tool dispatch directly.
    func handleHTTPRequest(_ request: HTTPRequest) async -> HTTPResponse {
        guard isEnabled else {
            return .error(503, "Service Unavailable", "MCP server is disabled in Settings.")
        }

        let hostHeader = Self.headerValue("host", in: request.headers)
        guard MCPLoopbackGuard.isLoopbackHost(hostHeader) else {
            return .error(403, "Forbidden", "Non-loopback Host header rejected.")
        }

        let originHeader = Self.headerValue("origin", in: request.headers)
        guard MCPLoopbackGuard.isAllowedOrigin(originHeader) else {
            return .error(403, "Forbidden", "Browser Origin header rejected.")
        }

        guard let expectedToken = currentToken(), !expectedToken.isEmpty else {
            return .error(401, "Unauthorized", "No active MCP client token.")
        }
        let authHeader = Self.headerValue("authorization", in: request.headers)
        guard let providedToken = MCPTokenStore.bearerToken(from: authHeader),
              MCPTokenStore.constantTimeEqual(providedToken, expectedToken) else {
            auditLog.record(tool: "auth", tier: .readOnly, outcome: "unauthorized", clientId: "unknown", durationMs: 0)
            return .error(401, "Unauthorized", "Invalid or revoked MCP token.")
        }
        let clientId = MCPTokenStore.clientFingerprint(providedToken)

        guard !lockCheck() else {
            auditLog.record(tool: request.path, tier: .readOnly, outcome: "locked", clientId: clientId, durationMs: 0)
            return .error(423, "Locked", "CloudStream is locked.")
        }

        if request.method == "GET" && request.path == "/mcp/tools" {
            return .json(200, "OK", toolHandler.definitions)
        }

        if request.method == "POST" && request.path == "/mcp/call" {
            guard request.body.count <= MCPLimits.maxBridgeRequestBytes else {
                return .error(413, "Payload Too Large", "Request body exceeds 256 KiB.")
            }
            guard let call = try? JSONDecoder().decode(MCPToolCallRequest.self, from: request.body),
                  !call.name.isEmpty else {
                return .error(400, "Bad Request", "Malformed tool call payload.")
            }
            return await handleToolCall(call, clientId: clientId)
        }

        return .error(404, "Not Found", "Unknown MCP bridge endpoint.")
    }

    private func handleToolCall(_ call: MCPToolCallRequest, clientId: String) async -> HTTPResponse {
        let start = ContinuousClock.now
        func elapsedMs() -> Int {
            let d = start.duration(to: ContinuousClock.now)
            return max(0, Int(d.components.seconds * 1_000) + Int(d.components.attoseconds / 1_000_000_000_000_000))
        }

        guard let definition = toolHandler.definition(named: call.name) else {
            auditLog.record(tool: call.name, tier: .readOnly, outcome: "unknown_tool", clientId: clientId, durationMs: elapsedMs())
            return .json(
                200,
                "OK",
                MCPToolCallResponse(
                    ok: false,
                    tool: MCPAuditLog.sanitize(call.name),
                    tier: .readOnly,
                    outcome: "unknown_tool",
                    payload: .object([:]),
                    error: "Unknown tool: \(MCPAuditLog.sanitize(call.name))"
                )
            )
        }

        let allowedRate = await rateLimiter.tryAcquire(tier: definition.tier)
        guard allowedRate else {
            auditLog.record(tool: definition.name, tier: definition.tier, outcome: "rate_limited", clientId: clientId, durationMs: elapsedMs())
            return .json(
                200,
                "OK",
                MCPToolCallResponse(
                    ok: false,
                    tool: definition.name,
                    tier: definition.tier,
                    outcome: "rate_limited",
                    payload: .object([:]),
                    error: "Rate limit exceeded for \(definition.tier.displayName) tools."
                )
            )
        }

        let context = MCPToolExecutionContext(
            autoApproveTier2: autoApproveTier2,
            confirm: confirmPrompt
        )
        let response = await toolHandler.dispatch(call: call, context: context)
        auditLog.record(
            tool: definition.name,
            tier: definition.tier,
            outcome: response.outcome,
            clientId: clientId,
            durationMs: elapsedMs()
        )
        let encoded = (try? JSONEncoder().encode(response)) ?? Data()
        if encoded.count > MCPLimits.maxBridgeResponseBytes {
            return .json(
                200,
                "OK",
                MCPToolCallResponse(
                    ok: false,
                    tool: definition.name,
                    tier: definition.tier,
                    outcome: "response_too_large",
                    payload: .object(["maxBytes": .int(MCPLimits.maxBridgeResponseBytes)]),
                    error: "Tool response exceeded the 2 MiB safety limit."
                )
            )
        }
        return HTTPResponse(status: 200, reason: "OK", body: encoded)
    }

    private static func headerValue(_ lowercasedName: String, in headers: [String: String]) -> String? {
        for (key, value) in headers where key.lowercased() == lowercasedName {
            return value
        }
        return nil
    }

    // MARK: - NWListener HTTP/1.1 framing

    nonisolated private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTP(connection: connection, accumulated: Data())
    }

    nonisolated private func receiveHTTP(connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let data { buffer.append(data) }
            if buffer.count > MCPLimits.maxBridgeRequestBytes + 16_384 {
                self.send(HTTPResponse.error(413, "Payload Too Large", "Request exceeds size limit."), on: connection)
                return
            }
            if let parsed = Self.parseHTTPRequest(buffer) {
                Task { @MainActor in
                    let response = await self.handleHTTPRequest(parsed)
                    self.send(response, on: connection)
                }
                return
            }
            if isComplete {
                self.send(HTTPResponse.error(400, "Bad Request", "Incomplete HTTP request."), on: connection)
                return
            }
            self.receiveHTTP(connection: connection, accumulated: buffer)
        }
    }

    nonisolated private func send(_ response: HTTPResponse, on connection: NWConnection) {
        let header = "HTTP/1.1 \(response.status) \(response.reason)\r\n" +
            "Content-Type: application/json\r\n" +
            "Cache-Control: no-store\r\n" +
            "Content-Length: \(response.body.count)\r\n" +
            "Connection: close\r\n\r\n"
        var wire = Data(header.utf8)
        wire.append(response.body)
        connection.send(content: wire, completion: .contentProcessed { _ in connection.cancel() })
    }

    /// Parses a complete HTTP/1.1 request; returns nil when more body bytes are still arriving.
    nonisolated static func parseHTTPRequest(_ data: Data) -> HTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: separator) else { return nil }
        let headerData = data[data.startIndex..<headerEnd.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.components(separatedBy: "?").first ?? rawPath

        var headers: [String: String] = [:]
        var contentLength = 0
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
            if name == "content-length", let length = Int(value), length >= 0 {
                contentLength = length
            }
        }
        let bodyStart = headerEnd.upperBound
        let availableBody = data.count - bodyStart
        guard availableBody >= contentLength else { return nil }
        let body = Data(data[bodyStart..<(bodyStart + contentLength)])
        return HTTPRequest(method: method, path: path, headers: headers, body: body)
    }
}
