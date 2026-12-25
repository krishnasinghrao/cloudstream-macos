import Foundation

/// Ready-to-paste setup for MCP clients. Any client that can start a program
/// (stdio) or connect to a URL (Streamable HTTP) works; these are the
/// formats and places the common ones read, plus a generic form of each.
enum MCPClientSetup: String, CaseIterable, Identifiable, Sendable {
    case claudeDesktop
    case claudeCode
    case codex
    case cursor
    case vsCode
    case antigravity
    case lmStudio
    case windsurf
    case geminiCLI
    case zed
    case otherStdio
    case otherHTTP

    var id: String { rawValue }

    static let serverName = "cloudstream"
    static let tokenVariable = "CLOUDSTREAM_MCP_TOKEN"
    /// Long enough for a confirmation (120 s) and the work after it; some clients stop waiting after 60 s.
    static let toolTimeoutSeconds = Int(MCPLimits.confirmableCallTimeoutSeconds) + 30

    var displayName: String {
        switch self {
        case .claudeDesktop: return "Claude Desktop"
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex (app, CLI, IDE)"
        case .cursor: return "Cursor"
        case .vsCode: return "VS Code (GitHub Copilot)"
        case .antigravity: return "Antigravity"
        case .lmStudio: return "LM Studio"
        case .windsurf: return "Windsurf"
        case .geminiCLI: return "Gemini CLI"
        case .zed: return "Zed"
        case .otherStdio: return "Any other app: command"
        case .otherHTTP: return "Any other app: URL (HTTP)"
        }
    }

    /// Where the snippet goes, in the client's own words.
    var location: String {
        switch self {
        case .claudeDesktop:
            return "Claude Desktop → Settings → Developer → Edit Config opens claude_desktop_config.json. Merge this into it and restart Claude Desktop."
        case .claudeCode:
            return "Run this in Terminal once. --scope user makes CloudStream available in every project."
        case .codex:
            return "Add this to ~/.codex/config.toml (the Codex app, CLI and IDE extension share it), then restart Codex."
        case .cursor:
            return "Merge this into ~/.cursor/mcp.json (Cursor's MCP settings open it), or into .cursor/mcp.json in one project."
        case .vsCode:
            return "Merge this into ~/.copilot/mcp-config.json, then reload VS Code."
        case .antigravity:
            return "Antigravity → Plugins → Installed → MCP Servers → Copy Config File Path opens mcp_config.json (~/.gemini/config/mcp_config.json). Merge this into it."
        case .lmStudio:
            return "LM Studio → Program tab in the right sidebar → Install → Edit mcp.json. Merge this into it."
        case .windsurf:
            return "Merge this into ~/.codeium/windsurf/mcp_config.json (Windsurf's MCP settings open it)."
        case .geminiCLI:
            return "Merge this into ~/.gemini/settings.json."
        case .zed:
            return "Zed → Settings → Open Settings (settings.json). Merge this into it."
        case .otherStdio:
            return "For any app that starts MCP servers as a program (stdio). Most read this mcpServers JSON; otherwise give the app the command and the environment variable shown."
        case .otherHTTP:
            return "For apps that connect to an MCP server by URL (Streamable HTTP). The address works only while CloudStream is open; it keeps the same port across restarts unless another program takes it. The command setup is safer: it finds CloudStream by itself."
        }
    }

    /// The text to copy: a configuration, a command, or a URL and header.
    func snippet(executablePath: String, token: String, httpURL: String?) -> String {
        let env: MCPJSONValue = .object([Self.tokenVariable: .string(token)])
        let stdio: [String: MCPJSONValue] = ["command": .string(executablePath), "env": env]
        switch self {
        case .claudeDesktop, .cursor, .antigravity, .lmStudio, .windsurf:
            return Self.json(["mcpServers": .object([Self.serverName: .object(stdio)])])
        case .otherStdio:
            return Self.json(["mcpServers": .object([Self.serverName: .object(stdio)])]) + """


            Command: \(executablePath)
            Environment: \(Self.tokenVariable)=\(token)
            """
        case .vsCode:
            var server = stdio
            server["type"] = .string("stdio")
            server["tools"] = .array([.string("*")])
            return Self.json(["mcpServers": .object([Self.serverName: .object(server)])])
        case .geminiCLI:
            var server = stdio
            server["timeout"] = .int(Self.toolTimeoutSeconds * 1_000)
            return Self.json(["mcpServers": .object([Self.serverName: .object(server)])])
        case .zed:
            return Self.json(["context_servers": .object([Self.serverName: .object(stdio)])])
        case .claudeCode:
            return "claude mcp add --scope user \(Self.serverName) --env \(Self.tokenVariable)=\(MCPBridgeService.shellQuoted(token)) -- \(MCPBridgeService.shellQuoted(executablePath))"
        case .codex:
            return """
            [mcp_servers.\(Self.serverName)]
            command = \(Self.tomlString(executablePath))
            tool_timeout_sec = \(Self.toolTimeoutSeconds)

            [mcp_servers.\(Self.serverName).env]
            \(Self.tokenVariable) = \(Self.tomlString(token))
            """
        case .otherHTTP:
            let url = httpURL ?? "http://127.0.0.1:<port shown once the server is on>/mcp"
            let server: [String: MCPJSONValue] = [
                "url": .string(url),
                "headers": .object(["Authorization": .string("Bearer \(token)")]),
            ]
            return Self.json(["mcpServers": .object([Self.serverName: .object(server)])]) + """


            URL: \(url)
            Header: Authorization: Bearer \(token)
            Antigravity names the URL field serverUrl; VS Code wants "type": "http" beside it.
            """
        }
    }

    static func json(_ object: [String: MCPJSONValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(MCPJSONValue.object(object))).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// A TOML basic string: quotes, backslashes and control characters escaped.
    static func tomlString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
