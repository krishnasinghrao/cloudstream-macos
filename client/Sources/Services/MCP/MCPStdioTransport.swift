import Foundation

/// Abstraction between the stdio JSON-RPC 2.0 server and the running app's bridge.
protocol MCPBackendClient: Sendable {
    func listTools() async throws -> [MCPToolDefinition]
    func callTool(name: String, arguments: [String: MCPJSONValue]?) async throws -> MCPToolCallResponse
}

enum MCPBackendError: LocalizedError, Sendable {
    case bridgeUnavailable
    case missingToken
    case unauthorized
    case locked
    case forbidden(String)
    case http(status: Int, message: String)
    case payloadTooLarge
    case badResponse

    var errorDescription: String? {
        switch self {
        case .bridgeUnavailable:
            return "CloudStream MCP bridge is not running. Open CloudStream and enable Settings → Advanced → AI / MCP."
        case .missingToken:
            return "CLOUDSTREAM_MCP_TOKEN is not set. Copy the config snippet from CloudStream Settings → Advanced → AI / MCP."
        case .unauthorized:
            return "MCP authentication failed (401). Your token may have been rotated or revoked."
        case .locked:
            return "CloudStream is locked (423). Unlock the app with Touch ID or your password."
        case .forbidden(let reason):
            return "Request forbidden (403): \(reason)"
        case .http(let status, let message):
            return "Bridge error (\(status)): \(message)"
        case .payloadTooLarge:
            return "MCP response exceeded the 2 MiB safety limit."
        case .badResponse:
            return "CloudStream MCP bridge returned an unreadable response."
        }
    }
}

/// Loopback-only HTTP client used by the `cloudstream-mcp` stdio CLI binary.
/// Never touches `URLSession.shared` or system proxies.
final class MCPBridgeHTTPClient: MCPBackendClient, @unchecked Sendable {
    private let token: String
    private let explicitPort: Int?
    private let discoveryURL: URL
    private let session: URLSession

    init(
        token: String,
        port: Int? = nil,
        discoveryURL: URL = MCPBridgeDiscovery.defaultURL(),
        session: URLSession? = nil
    ) {
        self.token = token
        self.explicitPort = port
        self.discoveryURL = discoveryURL
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            config.urlCredentialStorage = nil
            config.waitsForConnectivity = false
            config.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: false,
                kCFNetworkProxiesHTTPSEnable as String: false,
                kCFNetworkProxiesProxyAutoConfigEnable as String: false,
                kCFNetworkProxiesProxyAutoDiscoveryEnable as String: false,
                kCFNetworkProxiesSOCKSEnable as String: false,
            ]
            config.timeoutIntervalForRequest = MCPLimits.preflightTimeoutSeconds
            config.timeoutIntervalForResource = MCPLimits.preflightTimeoutSeconds
            self.session = URLSession(configuration: config)
        }
    }

    private func resolvePort() throws -> Int {
        if let explicitPort {
            guard (1...65_535).contains(explicitPort) else { throw MCPBackendError.bridgeUnavailable }
            return explicitPort
        }
        guard let discovery = MCPBridgeDiscovery.load(from: discoveryURL) else {
            throw MCPBackendError.bridgeUnavailable
        }
        return discovery.port
    }

    private func makeRequest(path: String, body: Data? = nil, timeout: TimeInterval) throws -> URLRequest {
        guard !token.isEmpty else { throw MCPBackendError.missingToken }
        let port = try resolvePort()
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw MCPBackendError.bridgeUnavailable
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        } else {
            request.httpMethod = "GET"
        }
        return request
    }

    private func validate(response: URLResponse, data: Data) throws {
        guard data.count <= MCPLimits.maxBridgeResponseBytes else {
            throw MCPBackendError.payloadTooLarge
        }
        guard let http = response as? HTTPURLResponse else {
            throw MCPBackendError.badResponse
        }
        switch http.statusCode {
        case 200..<300:
            return
        case 401:
            throw MCPBackendError.unauthorized
        case 403:
            let message = String(data: data, encoding: .utf8) ?? "forbidden"
            throw MCPBackendError.forbidden(message)
        case 423:
            throw MCPBackendError.locked
        case 503:
            throw MCPBackendError.bridgeUnavailable
        default:
            let message = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw MCPBackendError.http(status: http.statusCode, message: String(message.prefix(500)))
        }
    }

    func listTools() async throws -> [MCPToolDefinition] {
        let request = try makeRequest(path: "/mcp/tools", timeout: MCPLimits.defaultTimeoutSeconds)
        let (data, response) = try await session.data(for: request)
        try validate(response: response, data: data)
        return try JSONDecoder().decode([MCPToolDefinition].self, from: data)
    }

    func callTool(name: String, arguments: [String: MCPJSONValue]?) async throws -> MCPToolCallResponse {
        let timeout = name == "extension_preflight"
            ? MCPLimits.preflightTimeoutSeconds
            : MCPLimits.defaultTimeoutSeconds
        let body = try JSONEncoder().encode(MCPToolCallRequest(name: name, arguments: arguments))
        guard body.count <= MCPLimits.maxBridgeRequestBytes else {
            throw MCPBackendError.http(status: 413, message: "Request body exceeds 256 KiB limit.")
        }
        let request = try makeRequest(path: "/mcp/call", body: body, timeout: timeout)
        let (data, response) = try await session.data(for: request)
        try validate(response: response, data: data)
        return try JSONDecoder().decode(MCPToolCallResponse.self, from: data)
    }
}

/// Pure JSON-RPC 2.0 protocol handler for MCP over stdio.
/// Tracks in-flight request IDs so `notifications/cancelled` aborts work cleanly.
actor MCPJSONRPCServer {
    private let backend: any MCPBackendClient
    private let writeLine: @Sendable (Data) -> Void
    private var inFlight: [String: Task<Void, Never>] = [:]

    init(backend: any MCPBackendClient, writeLine: @escaping @Sendable (Data) -> Void) {
        self.backend = backend
        self.writeLine = writeLine
    }

    /// Processes a single UTF-8 JSON-RPC line. Returns any immediate response
    /// (for direct unit testing) and also emits responses via `writeLine`.
    @discardableResult
    func handleLine(_ lineData: Data) async -> Data? {
        guard lineData.count <= MCPLimits.maxStdioLineBytes else {
            return emitError(id: .null, code: MCPJSONRPCErrorCode.invalidRequest, message: "Frame exceeds 1 MiB limit.")
        }
        guard !lineData.isEmpty else { return nil }
        guard let decoded = try? JSONDecoder().decode(MCPJSONValue.self, from: lineData),
              let object = decoded.objectValue else {
            return emitError(id: .null, code: MCPJSONRPCErrorCode.parseError, message: "Malformed JSON-RPC frame.")
        }
        guard object["jsonrpc"]?.stringValue == "2.0",
              let method = object["method"]?.stringValue,
              !method.isEmpty else {
            return emitError(
                id: object["id"] ?? .null,
                code: MCPJSONRPCErrorCode.invalidRequest,
                message: "Expected JSON-RPC 2.0 object with non-empty method."
            )
        }

        let id = object["id"]
        let params = object["params"]?.objectValue

        switch method {
        case "initialize":
            let result: MCPJSONValue = .object([
                "protocolVersion": .string(MCPLimits.protocolVersion),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)]),
                ]),
                "serverInfo": .object([
                    "name": .string(MCPLimits.serverName),
                    "version": .string(MCPLimits.serverVersion),
                ]),
            ])
            return emitResult(id: id ?? .null, result: result)

        case "notifications/initialized":
            return nil

        case "notifications/cancelled":
            if let requestId = params?["requestId"].map(Self.idKey) {
                if let task = inFlight.removeValue(forKey: requestId) {
                    task.cancel()
                }
            }
            return nil

        case "ping":
            guard let id else { return nil }
            return emitResult(id: id, result: .object([:]))

        case "tools/list":
            guard let id else { return nil }
            do {
                let tools = try await backend.listTools()
                let result: MCPJSONValue = .object([
                    "tools": .array(tools.map { $0.mcpWireObject() }),
                ])
                return emitResult(id: id, result: result)
            } catch {
                return emitError(id: id, code: MCPJSONRPCErrorCode.internalError, message: error.localizedDescription)
            }

        case "tools/call":
            guard let id else { return nil }
            guard let name = params?["name"]?.stringValue, !name.isEmpty else {
                return emitError(id: id, code: MCPJSONRPCErrorCode.invalidParams, message: "Missing tool name.")
            }
            let arguments = params?["arguments"]?.objectValue
            let key = Self.idKey(id)
            let task = Task { [weak self] in
                guard let self else { return }
                let response = await self.executeTool(id: id, name: name, arguments: arguments)
                await self.finishInFlight(key: key, response: response)
            }
            inFlight[key] = task
            // Wait only when callers drive handleLine synchronously? Wait: for real stdio
            // we want cancellation to arrive concurrently, so let the caller drain or await.
            await task.value
            return nil

        default:
            guard let id else { return nil }
            return emitError(id: id, code: MCPJSONRPCErrorCode.methodNotFound, message: "Method not found: \(method)")
        }
    }

    /// Cancels all in-flight calls and waits for clean shutdown.
    func shutdown() async {
        let tasks = Array(inFlight.values)
        inFlight.removeAll()
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }

    private func executeTool(id: MCPJSONValue, name: String, arguments: [String: MCPJSONValue]?) async -> Data {
        do {
            try Task.checkCancellation()
            let response = try await backend.callTool(name: name, arguments: arguments)
            try Task.checkCancellation()
            return Self.encodeResult(id: id, result: response.toMCPContent())
        } catch is CancellationError {
            return Self.encodeError(id: id, code: MCPJSONRPCErrorCode.requestCancelled, message: "Request cancelled.")
        } catch {
            return Self.encodeError(id: id, code: MCPJSONRPCErrorCode.internalError, message: error.localizedDescription)
        }
    }

    private func finishInFlight(key: String, response: Data) {
        inFlight.removeValue(forKey: key)
        writeLine(response)
    }

    /// Dispatches a `tools/call` asynchronously without blocking the stdin reader loop
    /// so `notifications/cancelled` frames can interrupt long-running calls.
    func handleLineConcurrently(_ lineData: Data) {
        if let decoded = try? JSONDecoder().decode(MCPJSONValue.self, from: lineData),
           let object = decoded.objectValue,
           object["jsonrpc"]?.stringValue == "2.0",
           object["method"]?.stringValue == "tools/call",
           let id = object["id"] {
            guard let name = object["params"]?.objectValue?["name"]?.stringValue, !name.isEmpty else {
                emitError(id: id, code: MCPJSONRPCErrorCode.invalidParams, message: "Missing tool name.")
                return
            }
            let arguments = object["params"]?.objectValue?["arguments"]?.objectValue
            let key = Self.idKey(id)
            inFlight[key]?.cancel()
            let task = Task { [weak self] in
                guard let self else { return }
                let response = await self.executeTool(id: id, name: name, arguments: arguments)
                await self.finishInFlight(key: key, response: response)
            }
            inFlight[key] = task
            return
        }
        Task { _ = await self.handleLine(lineData) }
    }

    @discardableResult
    private func emitResult(id: MCPJSONValue, result: MCPJSONValue) -> Data {
        let data = Self.encodeResult(id: id, result: result)
        writeLine(data)
        return data
    }

    @discardableResult
    private func emitError(id: MCPJSONValue, code: Int, message: String) -> Data {
        let data = Self.encodeError(id: id, code: code, message: message)
        writeLine(data)
        return data
    }

    static func encodeResult(id: MCPJSONValue, result: MCPJSONValue) -> Data {
        let payload: MCPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result,
        ])
        return (try? JSONEncoder().encode(payload)) ?? Data("{}".utf8)
    }

    static func encodeError(id: MCPJSONValue, code: Int, message: String) -> Data {
        let payload: MCPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message),
            ]),
        ])
        return (try? JSONEncoder().encode(payload)) ?? Data("{}".utf8)
    }

    static func idKey(_ id: MCPJSONValue) -> String {
        switch id {
        case .string(let s): return "s:\(s)"
        case .int(let i): return "i:\(i)"
        case .double(let d): return "d:\(d)"
        default: return "other"
        }
    }

    private func emitOversizedError() {
        emitError(id: .null, code: MCPJSONRPCErrorCode.invalidRequest, message: "Frame exceeds 1 MiB limit.")
    }

    /// Reads line-delimited frames from `input`, enforcing `maxLineBytes`.
    static func runStdioLoop(
        input: FileHandle = .standardInput,
        server: MCPJSONRPCServer
    ) async {
        var buffer = Data()
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                let trimmed = line.last == 0x0D ? line.dropLast() : line[...]
                if trimmed.isEmpty { continue }
                await server.handleLineConcurrently(Data(trimmed))
            }
            if buffer.count > MCPLimits.maxStdioLineBytes {
                buffer.removeAll(keepingCapacity: false)
                await server.emitOversizedError()
            }
        }
        await server.shutdown()
    }
}
