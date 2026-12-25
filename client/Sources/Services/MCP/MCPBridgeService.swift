import Foundation
import Network
import Observation
import Synchronization

/// Opt-in loopback HTTP bridge hosted inside the running CloudStream macOS app.
///
/// Security invariants:
/// - Disabled by default (`mcp.enabled == false`); no socket exists while it is off.
/// - Binds strictly to `127.0.0.1` on an ephemeral port via `NWListener`, local connections only.
/// - Writes only `{version, port, pid}` to `~/.cloudstream-macos/mcp/bridge.json` (mode `0600`).
/// - Rejects non-loopback `Host` headers and any `Origin` header with `403`.
/// - Requires the scoped Keychain bearer token (constant-time comparison).
/// - Rejects requests while `AppLock` is locked (`423`), and re-checks the
///   lock, the token, the setting and that the caller is still there after
///   every confirmation prompt.
/// - Bounds headers, bodies, responses, concurrent connections and slow
///   clients; applies per-tier rate limits and keeps a redacted audit log.
@MainActor
@Observable
final class MCPBridgeService {
    static let shared = MCPBridgeService()

    static let enabledKey = "mcp.enabled"
    static let autoApproveTier2Key = "mcp.autoApproveTier2"
    /// The last port the bridge listened on. It is tried first, so a client
    /// set up with the `POST /mcp` address keeps working after a restart.
    static let portKey = "mcp.port"
    static let portTakenKey = "mcp.portTaken"

    private let defaults: UserDefaults
    private let discoveryURL: URL
    private let rateLimiter: MCPRateLimiter
    let auditLog = MCPAuditLog()

    private(set) var isRunning = false
    private(set) var port: Int?
    private(set) var lastError: String?
    private(set) var tokenError: String?
    private(set) var tokenFingerprint: String = "none"
    /// Another program held the remembered port. An app set up with the URL
    /// may have sent it the token, so Settings suggests a new one. The token
    /// isn't changed by itself: after a quick relaunch the port can also be
    /// busy with CloudStream's own last connection.
    private(set) var rememberedPortWasTaken: Bool {
        didSet { defaults.set(rememberedPortWasTaken, forKey: Self.portTakenKey) }
    }

    var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            defaults.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled {
                startIfEnabled()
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
    /// True while the listener is trying the remembered port; a failure then retries on any port.
    @ObservationIgnored private var listenerUsesRememberedPort = false
    @ObservationIgnored nonisolated private let queue = DispatchQueue(label: "com.lagradost.cloudstreammac.mcp-bridge")
    @ObservationIgnored nonisolated private let connectionGate = MCPConnectionGate(limit: MCPLimits.maxBridgeConnections)
    @ObservationIgnored private var activeTokenOverride: String?
    @ObservationIgnored private var cachedToken: String?
    @ObservationIgnored private let readToken: @MainActor () -> MCPTokenStore.ReadResult
    @ObservationIgnored private let saveToken: @MainActor (String) -> Bool
    /// The server is on but not started, because its token can't be read. A new token starts it.
    @ObservationIgnored private var isWaitingForToken = false
    @ObservationIgnored private let lockCheck: @MainActor () -> Bool
    @ObservationIgnored private let lockGeneration: @MainActor () -> UInt64
    /// Shows one confirmation; the closure says whether the call still has authority (checked before and while it shows).
    @ObservationIgnored private let confirmPrompt: @MainActor @Sendable (MCPConfirmationRequest, @escaping @MainActor @Sendable () -> Bool) async -> Bool
    @ObservationIgnored private let toolHandler: MCPToolDispatcher
    /// Tool calls running over `POST /mcp`, by client and JSON-RPC id, so
    /// `notifications/cancelled` (a request of its own) finds the one it means.
    @ObservationIgnored private var httpCalls: [UUID: (key: String, cancelled: MCPCallFlag)] = [:]

    struct HTTPRequest: Sendable, Equatable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    struct HTTPResponse: Sendable, Equatable {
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

    /// The outcome of reading the bytes received so far on one connection.
    enum ParseResult: Sendable, Equatable {
        case incomplete
        case complete(HTTPRequest)
        case reject(HTTPResponse)
    }

    init(
        defaults: UserDefaults = AppEnvironment.defaults,
        discoveryURL: URL = MCPBridgeDiscovery.defaultURL(),
        toolHandler: MCPToolDispatcher = MCPToolDispatcher.live(),
        rateLimiter: MCPRateLimiter = MCPRateLimiter(),
        tokenOverride: String? = nil,
        readToken: @escaping @MainActor () -> MCPTokenStore.ReadResult = { MCPTokenStore.readTokenResult() },
        saveToken: @escaping @MainActor (String) -> Bool = { MCPTokenStore.saveToken($0) },
        lockCheck: @escaping @MainActor () -> Bool = { AppLock.shared.isLocked },
        lockGeneration: @escaping @MainActor () -> UInt64 = { AppLock.shared.generation },
        confirmPrompt: @escaping @MainActor @Sendable (MCPConfirmationRequest, @escaping @MainActor @Sendable () -> Bool) async -> Bool = MCPNativeConfirmation.prompt
    ) {
        self.defaults = defaults
        self.discoveryURL = discoveryURL
        self.toolHandler = toolHandler
        self.rateLimiter = rateLimiter
        self.activeTokenOverride = tokenOverride
        self.readToken = readToken
        self.saveToken = saveToken
        self.lockCheck = lockCheck
        self.lockGeneration = lockGeneration
        self.confirmPrompt = confirmPrompt
        self.isEnabled = defaults.bool(forKey: Self.enabledKey)
        self.autoApproveTier2 = defaults.bool(forKey: Self.autoApproveTier2Key)
        self.rememberedPortWasTaken = defaults.bool(forKey: Self.portTakenKey)
        // The Keychain is read only once the feature is on, and once: macOS may ask the user about it.
        if isEnabled, let tokenOverride {
            self.tokenFingerprint = MCPTokenStore.clientFingerprint(tokenOverride)
        }
    }

    func startIfEnabled() {
        guard isEnabled, ensureTokenExists() else { return }
        start()
    }

    func currentToken() -> String? {
        if let activeTokenOverride { return activeTokenOverride.isEmpty ? nil : activeTokenOverride }
        if let cachedToken { return cachedToken }
        if case .found(let token) = readToken() { cachedToken = token }
        return cachedToken
    }

    /// Replaces the client token; every configured client must be updated. Nil when the Keychain refused it.
    @discardableResult
    func rotateToken() -> String? {
        let token = MCPTokenStore.generateToken()
        if activeTokenOverride != nil {
            activeTokenOverride = token
        } else {
            guard saveToken(token) else {
                tokenError = isWaitingForToken
                    ? "Couldn't save a new token in the Keychain."
                    : "Couldn't save a new token in the Keychain. The previous token still works."
                return nil
            }
            cachedToken = token
        }
        tokenError = nil
        rememberedPortWasTaken = false
        tokenFingerprint = MCPTokenStore.clientFingerprint(token)
        if isWaitingForToken {
            isWaitingForToken = false
            start()
        }
        return token
    }

    func revokeToken() {
        if activeTokenOverride != nil {
            activeTokenOverride = ""
        } else {
            MCPTokenStore.deleteToken()
            cachedToken = nil
        }
        tokenError = nil
        rememberedPortWasTaken = false
        tokenFingerprint = "none"
    }

    /// Makes the first token. False when there may be one that can't be read:
    /// replacing it would cut off every client that was set up with it.
    private func ensureTokenExists() -> Bool {
        if activeTokenOverride == nil, cachedToken == nil {
            switch readToken() {
            case .found(let token):
                cachedToken = token
            case .missing:
                break
            case .locked, .unavailable:
                isWaitingForToken = true
                tokenError = "macOS didn't let CloudStream read its token in the Keychain, so the server isn't running. Turn the server off and on to be asked again, or make a new token and set up your apps again."
                return false
            }
        }
        isWaitingForToken = false
        if let token = activeTokenOverride ?? cachedToken, !token.isEmpty {
            tokenError = nil
            tokenFingerprint = MCPTokenStore.clientFingerprint(token)
        } else {
            rotateToken()
        }
        return true
    }

    /// The setup text for one MCP client, with this Mac's path, the current token and the HTTP address.
    func setupSnippet(for client: MCPClientSetup, executablePath: String = MCPBridgeService.defaultExecutablePath()) -> String {
        client.snippet(
            executablePath: executablePath,
            token: currentToken() ?? "<generate-a-token-first>",
            httpURL: streamableHTTPURL()
        )
    }

    /// JSON for `mcpServers` in Claude Desktop, Cursor and similar clients.
    func configSnippet(executablePath: String = MCPBridgeService.defaultExecutablePath()) -> String {
        setupSnippet(for: .claudeDesktop, executablePath: executablePath)
    }

    /// A `claude mcp add` command line for Claude Code.
    func claudeCodeCommand(executablePath: String = MCPBridgeService.defaultExecutablePath()) -> String {
        setupSnippet(for: .claudeCode, executablePath: executablePath)
    }

    nonisolated static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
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
        let remembered = defaults.integer(forKey: Self.portKey)
        startListener(port: (1_024...65_535).contains(remembered) ? NWEndpoint.Port(rawValue: UInt16(remembered)) : nil)
    }

    private func startListener(port requested: NWEndpoint.Port?) {
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: requested ?? .any)
            parameters.acceptLocalOnly = true
            parameters.allowLocalEndpointReuse = true
            listenerUsesRememberedPort = requested != nil
            let nwListener = try NWListener(using: parameters)
            let identity = ObjectIdentifier(nwListener)
            nwListener.stateUpdateHandler = { [weak self, weak nwListener] state in
                var boundPort: Int?
                if case .ready = state, let rawPort = nwListener?.port?.rawValue {
                    boundPort = Int(rawPort)
                }
                let reportedPort = boundPort
                Task { @MainActor in
                    self?.handleListenerState(state, of: identity, boundPort: reportedPort)
                }
            }
            nwListener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
            listener = nwListener
            lastError = nil
            nwListener.start(queue: queue)
        } catch {
            lastError = error.localizedDescription
            isRunning = false
            port = nil
        }
    }

    private func handleListenerState(_ state: NWListener.State, of identity: ObjectIdentifier, boundPort: Int?) {
        // A listener that was stopped or replaced reports nothing more.
        guard let current = listener, ObjectIdentifier(current) == identity else { return }
        switch state {
        case .ready:
            guard let boundPort else { return }
            port = boundPort
            isRunning = true
            lastError = nil
            listenerUsesRememberedPort = false
            defaults.set(boundPort, forKey: Self.portKey)
            let discovery = MCPBridgeDiscovery(
                version: MCPBridgeDiscovery.currentVersion,
                port: boundPort,
                pid: ProcessInfo.processInfo.processIdentifier
            )
            do {
                try MCPBridgeDiscovery.write(discovery, to: discoveryURL)
            } catch {
                lastError = "Couldn't write the MCP discovery file: \(error.localizedDescription)"
            }
            DaemonLog.client("mcp.started", fields: ["port": String(boundPort)])
        case .failed(let error), .waiting(let error):
            // Tear down so the toggle, or the next launch, can start a fresh listener.
            current.cancel()
            listener = nil
            if listenerUsesRememberedPort {
                // Another program took the remembered port: any free one will do.
                listenerUsesRememberedPort = false
                rememberedPortWasTaken = true
                DaemonLog.client("mcp.port_taken", fields: ["error": error.localizedDescription])
                startListener(port: nil)
                return
            }
            isRunning = false
            port = nil
            lastError = error.localizedDescription
            MCPBridgeDiscovery.remove(at: discoveryURL, ifOwnedBy: ProcessInfo.processInfo.processIdentifier)
            DaemonLog.client("mcp.failed", fields: ["error": error.localizedDescription])
        case .cancelled:
            listener = nil
            isRunning = false
            port = nil
        default:
            break
        }
    }

    func stop() {
        isWaitingForToken = false
        let wasActive = listener != nil
        listener?.cancel()
        listener = nil
        isRunning = false
        port = nil
        MCPBridgeDiscovery.remove(at: discoveryURL, ifOwnedBy: ProcessInfo.processInfo.processIdentifier)
        if wasActive { DaemonLog.client("mcp.stopped") }
    }

    /// Evaluates one HTTP request against all MCP security gates. Exposed internally
    /// so `MCPServerTests` can test auth, Host/Origin, lock, rate limits, and tool dispatch directly.
    /// - Parameter isCallerPresent: false once the client hung up; nothing is confirmed or changed for it after that.
    func handleHTTPRequest(
        _ request: HTTPRequest,
        isCallerPresent: @escaping @Sendable () -> Bool = { true }
    ) async -> HTTPResponse {
        guard isEnabled else {
            return .error(503, "Service Unavailable", "The MCP server is turned off in CloudStream Settings.")
        }

        let hostHeader = Self.headerValue("host", in: request.headers)
        guard MCPLoopbackGuard.isLoopbackHost(hostHeader) else {
            return .error(403, "Forbidden", "Non-loopback Host header rejected.")
        }

        let originHeader = Self.headerValue("origin", in: request.headers)
        guard MCPLoopbackGuard.isAllowedOrigin(originHeader) else {
            return .error(403, "Forbidden", "Browser Origin header rejected.")
        }

        guard let expectedToken = currentToken() else {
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

        switch (request.method, request.path) {
        case ("GET", "/mcp/tools"):
            return .json(200, "OK", toolHandler.definitions)
        case ("POST", "/mcp/call"):
            guard request.body.count <= MCPLimits.maxBridgeRequestBytes else {
                return .error(413, "Payload Too Large", "Request body exceeds 256 KiB.")
            }
            guard let call = try? JSONDecoder().decode(MCPToolCallRequest.self, from: request.body),
                  !call.name.isEmpty else {
                return .error(400, "Bad Request", "Malformed tool call payload.")
            }
            return await handleToolCall(call, clientId: clientId, token: providedToken, isCallerPresent: isCallerPresent)
        case ("POST", Self.streamableHTTPPath):
            return await handleStreamableHTTP(request, clientId: clientId, token: providedToken, isCallerPresent: isCallerPresent)
        case (_, Self.streamableHTTPPath):
            // No standalone event stream and no sessions to end: every message is its own POST.
            return .error(405, "Method Not Allowed", "Send MCP messages with POST.")
        case (_, "/mcp/tools"), (_, "/mcp/call"):
            return .error(405, "Method Not Allowed", "Use GET /mcp/tools or POST /mcp/call.")
        default:
            return .error(404, "Not Found", "Unknown MCP bridge endpoint.")
        }
    }

    // MARK: - Streamable HTTP (`POST /mcp`)

    /// The MCP endpoint for clients that connect by URL instead of starting
    /// `cloudstream-mcp`. The same gates apply (loopback Host, no Origin, the
    /// token, the lock), and calls go through the same tiers, previews and
    /// prompts. Each POST carries one JSON-RPC message and gets one JSON
    /// answer; there are no sessions and no standalone event stream.
    static let streamableHTTPPath = "/mcp"

    func streamableHTTPURL() -> String? {
        port.map { "http://127.0.0.1:\($0)\(Self.streamableHTTPPath)" }
    }

    private func handleStreamableHTTP(
        _ request: HTTPRequest, clientId: String, token: String, isCallerPresent: @escaping @Sendable () -> Bool
    ) async -> HTTPResponse {
        guard let message = try? JSONDecoder().decode(MCPJSONValue.self, from: request.body),
              let object = message.objectValue else {
            return Self.rpcError(400, "Bad Request", code: MCPJSONRPCErrorCode.parseError,
                                 message: "Send one JSON-RPC message as a JSON object; batches are not supported.")
        }
        let method = object["method"]?.stringValue
        let params = object["params"]?.objectValue ?? [:]
        let bodyVersion = params["_meta"]?.objectValue?[MCPJSONRPCServer.protocolVersionMetaKey]?.stringValue
        let headerVersion = Self.headerValue("mcp-protocol-version", in: request.headers)
        let modern = bodyVersion.map { MCPLimits.modernProtocolVersions.contains($0) } ?? false

        if let headerVersion, !MCPLimits.allProtocolVersions.contains(headerVersion) {
            return Self.rpcError(400, "Bad Request", id: object["id"], code: MCPJSONRPCErrorCode.unsupportedProtocolVersion,
                                 message: "Unsupported protocol version",
                                 data: .object([
                                     "supported": .array(MCPLimits.allProtocolVersions.map(MCPJSONValue.string)),
                                     "requested": .string(String(headerVersion.prefix(64))),
                                 ]))
        }
        if let bodyVersion, let method {
            // 2026-07-28 mirrors the version, method and tool name into headers; they must match the body.
            var mismatch: String?
            if headerVersion != bodyVersion {
                mismatch = "MCP-Protocol-Version does not match the request's protocol version."
            } else if Self.headerValue("mcp-method", in: request.headers) != method {
                mismatch = "Mcp-Method does not match the request's method."
            } else if ["tools/call", "prompts/get"].contains(method),
                      Self.decodedHeader(Self.headerValue("mcp-name", in: request.headers)) != params["name"]?.stringValue {
                mismatch = "Mcp-Name does not match the request's name."
            }
            if let mismatch, MCPLimits.modernProtocolVersions.contains(bodyVersion) {
                return Self.rpcError(400, "Bad Request", id: object["id"], code: MCPJSONRPCErrorCode.headerMismatch, message: mismatch)
            }
        }

        let callID = UUID()
        let cancelled = MCPCallFlag()
        if method == "tools/call", let id = object["id"] {
            httpCalls[callID] = (key: Self.callKey(clientId: clientId, id: id), cancelled: cancelled)
        } else if method == "notifications/cancelled", let id = params["requestId"] {
            // Two apps can share a token and count their ids alike; then neither call is touched.
            let key = Self.callKey(clientId: clientId, id: id)
            let named = httpCalls.values.filter { $0.key == key }
            if named.count == 1 { named[0].cancelled.set() }
        }
        defer { httpCalls[callID] = nil }

        let tools = toolHandler.definitions
        let backend = MCPInProcessBackend(
            tools: tools,
            call: { [weak self] name, arguments in
                guard let self else { throw MCPBackendError.bridgeUnavailable }
                let response = await self.handleToolCall(MCPToolCallRequest(name: name, arguments: arguments), clientId: clientId, token: token,
                                                         isCallerPresent: { isCallerPresent() && !cancelled.isSet })
                guard let decoded = try? JSONDecoder().decode(MCPToolCallResponse.self, from: response.body) else {
                    throw MCPBackendError.badResponse
                }
                return decoded
            }
        )
        let server = MCPJSONRPCServer(backend: backend, fallbackTools: tools, inlineToolCalls: true) { _ in }
        guard let answer = await server.handleLine(request.body) else {
            // A notification or a client's response: accepted, nothing to say.
            return HTTPResponse(status: 202, reason: "Accepted", body: Data())
        }
        guard answer.count <= MCPLimits.maxBridgeResponseBytes else {
            return Self.rpcError(200, "OK", id: object["id"], code: MCPJSONRPCErrorCode.internalError,
                                 message: "The result was larger than 2 MiB; ask for fewer items with limit.")
        }
        // Modern clients tell protocol errors apart by status; older ones read the body.
        let code = (try? JSONDecoder().decode(MCPJSONValue.self, from: answer))?.objectValue?["error"]?.objectValue?["code"]?.intValue
        switch code {
        case .some(MCPJSONRPCErrorCode.unsupportedProtocolVersion), .some(MCPJSONRPCErrorCode.headerMismatch):
            return HTTPResponse(status: 400, reason: "Bad Request", body: answer)
        case .some(MCPJSONRPCErrorCode.methodNotFound) where modern:
            return HTTPResponse(status: 404, reason: "Not Found", body: answer)
        default:
            return HTTPResponse(status: 200, reason: "OK", body: answer)
        }
    }

    private static func callKey(clientId: String, id: MCPJSONValue) -> String {
        clientId + "|" + MCPJSONRPCServer.idKey(id)
    }

    /// `=?base64?…?=` header values (2026-07-28) decoded; others as sent.
    nonisolated static func decodedHeader(_ value: String?) -> String? {
        guard let value, value.hasPrefix("=?base64?"), value.hasSuffix("?="), value.count >= 11 else { return value }
        let encoded = String(value.dropFirst(9).dropLast(2))
        return Data(base64Encoded: encoded).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func rpcError(
        _ status: Int, _ reason: String, id: MCPJSONValue? = nil, code: Int, message: String, data: MCPJSONValue? = nil
    ) -> HTTPResponse {
        let validID: MCPJSONValue
        switch id {
        case .string?, .int?: validID = id ?? .null
        default: validID = .null
        }
        return HTTPResponse(status: status, reason: reason,
                            body: MCPJSONRPCServer.encodeError(id: validID, code: code, message: message, data: data))
    }

    private func handleToolCall(
        _ call: MCPToolCallRequest, clientId: String, token: String, isCallerPresent: @escaping @Sendable () -> Bool
    ) async -> HTTPResponse {
        let start = ContinuousClock.now
        func elapsedMs() -> Int {
            let d = start.duration(to: ContinuousClock.now)
            return max(0, Int(d.components.seconds * 1_000) + Int(d.components.attoseconds / 1_000_000_000_000_000))
        }

        guard let definition = toolHandler.definition(named: call.name) else {
            let name = MCPAuditLog.sanitize(call.name)
            auditLog.record(tool: name, tier: .readOnly, outcome: "unknown_tool", clientId: clientId, durationMs: elapsedMs())
            return .json(200, "OK", MCPToolCallResponse(
                ok: false, tool: name, tier: .readOnly, outcome: "unknown_tool",
                payload: .object([:]), error: "Unknown tool: \(name)"
            ))
        }

        var buckets = [definition.tier.label]
        if definition.openWorld { buckets.append(MCPRateLimiter.networkBucket) }
        guard await rateLimiter.tryAcquire(buckets: buckets) else {
            auditLog.record(tool: definition.name, tier: definition.tier, outcome: "rate_limited", clientId: clientId, durationMs: elapsedMs())
            return .json(200, "OK", MCPToolCallResponse(
                ok: false, tool: definition.name, tier: definition.tier, outcome: "rate_limited",
                payload: .object([:]), error: "Too many \(definition.tier.displayName.lowercased()) calls; wait a few seconds and try again."
            ))
        }

        let generation = lockGeneration()
        let stillAuthorized: @MainActor @Sendable () -> Bool = { [weak self] in
            // A lock, a token change, turning MCP off or a caller that left while a prompt waited withdraws its authority.
            guard isCallerPresent(), let self, self.isEnabled, !self.lockCheck(), self.lockGeneration() == generation,
                  let current = self.currentToken() else { return false }
            return MCPTokenStore.constantTimeEqual(current, token)
        }
        let prompt = confirmPrompt
        let context = MCPToolExecutionContext(
            autoApproveTier2: autoApproveTier2,
            confirm: { request in await prompt(request, stillAuthorized) },
            stillAuthorized: stillAuthorized
        )
        var response = await toolHandler.dispatch(call: call, context: context)
        if definition.tier == .readOnly || response.outcome == "dry_run", response.ok, !stillAuthorized() {
            // What was read while the engine answered isn't shown to a client that may no longer see it;
            // a preview quotes the library as well.
            response = MCPToolCallResponse(
                ok: false, tool: definition.name, tier: definition.tier, outcome: "denied",
                payload: .object(["reason": .string("authorization_changed")]),
                error: "CloudStream locked, or its MCP access changed, before the answer was ready."
            )
        }
        auditLog.record(
            tool: definition.name,
            tier: definition.tier,
            outcome: response.outcome,
            clientId: clientId,
            durationMs: elapsedMs()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(response) else {
            return .json(200, "OK", MCPToolCallResponse(
                ok: false, tool: definition.name, tier: definition.tier, outcome: "error",
                payload: .object([:]), error: "CloudStream couldn't encode this result."
            ))
        }
        guard encoded.count <= MCPLimits.maxBridgeResponseBytes else {
            return .json(200, "OK", MCPToolCallResponse(
                ok: false, tool: definition.name, tier: definition.tier, outcome: "response_too_large",
                payload: .object(["maxBytes": .int(MCPLimits.maxBridgeResponseBytes)]),
                error: "The result was larger than 2 MiB; ask for fewer items with limit."
            ))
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
        guard connectionGate.enter() else {
            let session = MCPBridgeConnection(connection: connection, gate: nil)
            Self.send(.error(503, "Service Unavailable", "Too many MCP connections."), on: session)
            return
        }
        let session = MCPBridgeConnection(connection: connection, gate: connectionGate)
        queue.asyncAfter(deadline: .now() + MCPLimits.bridgeReceiveTimeoutSeconds) {
            // A client that never finishes its request loses the connection.
            if session.markTimedOutIfWaiting() {
                Self.send(.error(408, "Request Timeout", "The request did not arrive in time."), on: session)
            }
        }
        receiveHTTP(session: session, accumulated: Data())
    }

    nonisolated private func receiveHTTP(session: MCPBridgeConnection, accumulated: Data) {
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, error == nil, !session.isClosed else {
                session.close()
                return
            }
            var buffer = accumulated
            if let data { buffer.append(data) }
            switch Self.parseHTTPRequest(buffer) {
            case .reject(let response):
                guard session.markRequestReceived() else { return }
                Self.send(response, on: session)
            case .complete(let request):
                guard session.markRequestReceived() else { return }
                Task { @MainActor in
                    let response = await self.handleHTTPRequest(request, isCallerPresent: { !session.isPeerGone })
                    Self.send(response, on: session)
                }
                self.watchForClose(session)
            case .incomplete:
                if isComplete {
                    guard session.markRequestReceived() else { return }
                    Self.send(.error(400, "Bad Request", "Incomplete HTTP request."), on: session)
                } else {
                    self.receiveHTTP(session: session, accumulated: buffer)
                }
            }
        }
    }

    /// Keeps one read open while a request is worked on, so a client that
    /// gives up (its own timeout, Stop) is noticed before a prompt is answered.
    nonisolated private func watchForClose(_ session: MCPBridgeConnection) {
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [weak self] _, _, isComplete, error in
            guard error == nil, !isComplete else {
                session.markPeerGone()
                return
            }
            // One request per connection: anything sent after it is dropped.
            guard !session.isClosed else { return }
            self?.watchForClose(session)
        }
    }

    nonisolated private static func send(_ response: HTTPResponse, on session: MCPBridgeConnection) {
        guard !session.isClosed else { return }
        let header = "HTTP/1.1 \(response.status) \(response.reason)\r\n" +
            "Content-Type: application/json\r\n" +
            "Cache-Control: no-store\r\n" +
            "X-Content-Type-Options: nosniff\r\n" +
            "Content-Length: \(response.body.count)\r\n" +
            "Connection: close\r\n\r\n"
        var wire = Data(header.utf8)
        wire.append(response.body)
        session.connection.send(content: wire, completion: .contentProcessed { _ in session.close() })
    }

    /// Parses one HTTP/1.1 request from the bytes received so far. Only
    /// `GET` and `POST` with a `Content-Length` body are accepted; chunked
    /// bodies, oversized headers or bodies and conflicting headers are refused.
    nonisolated static func parseHTTPRequest(_ data: Data) -> ParseResult {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: separator) else {
            return data.count > MCPLimits.maxBridgeHeaderBytes
                ? .reject(.error(431, "Request Header Fields Too Large", "Request headers exceed 16 KiB."))
                : .incomplete
        }
        let headerData = data[data.startIndex..<headerEnd.lowerBound]
        guard headerData.count <= MCPLimits.maxBridgeHeaderBytes else {
            return .reject(.error(431, "Request Header Fields Too Large", "Request headers exceed 16 KiB."))
        }
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .reject(.error(400, "Bad Request", "Request headers are not UTF-8."))
        }
        let lines = headerText.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1."), parts[1].hasPrefix("/") else {
            return .reject(.error(400, "Bad Request", "Malformed request line."))
        }
        let method = String(parts[0])
        guard method == "GET" || method == "POST" else {
            return .reject(.error(405, "Method Not Allowed", "Only GET and POST are supported."))
        }
        let rawPath = String(parts[1])
        let path = String(rawPath.prefix { $0 != "?" && $0 != "#" })

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                return .reject(.error(400, "Bad Request", "Malformed header line."))
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(" ") else {
                return .reject(.error(400, "Bad Request", "Malformed header name."))
            }
            if let existing = headers[name] {
                // Repeated security-relevant headers are ambiguous; refuse instead of guessing.
                if ["host", "authorization", "origin", "content-length"].contains(name) && existing != value {
                    return .reject(.error(400, "Bad Request", "Conflicting \(name) headers."))
                }
                continue
            }
            headers[name] = value
        }
        if headers["transfer-encoding"] != nil {
            return .reject(.error(501, "Not Implemented", "Chunked request bodies are not supported."))
        }
        var contentLength = 0
        if let rawLength = headers["content-length"] {
            guard let length = Int(rawLength), length >= 0 else {
                return .reject(.error(400, "Bad Request", "Invalid Content-Length."))
            }
            contentLength = length
        } else if method == "POST" {
            return .reject(.error(411, "Length Required", "POST requires Content-Length."))
        }
        guard contentLength <= MCPLimits.maxBridgeRequestBytes else {
            return .reject(.error(413, "Payload Too Large", "Request body exceeds 256 KiB."))
        }
        let bodyStart = headerEnd.upperBound
        guard data.endIndex - bodyStart >= contentLength else { return .incomplete }
        let body = Data(data[bodyStart..<(bodyStart + contentLength)])
        return .complete(HTTPRequest(method: method, path: path, headers: headers, body: body))
    }
}

/// Caps how many bridge connections are open at once.
final class MCPConnectionGate: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var open = 0

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    var openCount: Int {
        lock.withLock { open }
    }

    func enter() -> Bool {
        lock.withLock {
            guard open < limit else { return false }
            open += 1
            return true
        }
    }

    func leave() {
        lock.withLock { open = max(0, open - 1) }
    }
}

/// Set once, from any thread: the client called this request off.
final class MCPCallFlag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}

/// One accepted bridge connection: closes exactly once and releases its gate slot.
final class MCPBridgeConnection: @unchecked Sendable {
    let connection: NWConnection
    private let gate: MCPConnectionGate?
    private let lock = NSLock()
    private var requestReceived = false
    private var closed = false
    private var peerGone = false

    init(connection: NWConnection, gate: MCPConnectionGate?) {
        self.connection = connection
        self.gate = gate
    }

    var isClosed: Bool {
        lock.withLock { closed }
    }

    /// True once the client hung up, or the connection was closed here. A
    /// client that only stops sending counts as gone too.
    var isPeerGone: Bool {
        lock.withLock { peerGone || closed }
    }

    func markPeerGone() {
        lock.withLock { peerGone = true }
    }

    /// True the first time a full request (or a refusal) is ready to answer.
    func markRequestReceived() -> Bool {
        lock.withLock {
            guard !requestReceived, !closed else { return false }
            requestReceived = true
            return true
        }
    }

    /// True when the request had not arrived yet, so the timeout answers it.
    func markTimedOutIfWaiting() -> Bool {
        markRequestReceived()
    }

    func close() {
        let first: Bool = lock.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
        guard first else { return }
        connection.cancel()
        gate?.leave()
    }
}


/// The app's own tools behind a JSON-RPC server, for `POST /mcp`.
struct MCPInProcessBackend: MCPBackendClient {
    let tools: [MCPToolDefinition]
    let call: @Sendable (String, [String: MCPJSONValue]?) async throws -> MCPToolCallResponse

    func listTools() async throws -> [MCPToolDefinition] { tools }

    func callTool(name: String, arguments: [String: MCPJSONValue]?) async throws -> MCPToolCallResponse {
        try await call(name, arguments)
    }
}
