import Darwin
import Foundation

/// Minimal stdio MCP server executable (`CloudStream.app/Contents/MacOS/cloudstream-mcp`).
/// Reads the scoped MCP token from `CLOUDSTREAM_MCP_TOKEN` or `--token-stdin`
/// (never argv), and forwards JSON-RPC 2.0 tool calls to the running app's
/// loopback bridge discovered via `~/.cloudstream-macos/mcp/bridge.json`.
@main
enum CloudStreamMCPMain {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--version") || args.contains("-v") {
            let text = "\(MCPLimits.serverName) \(MCPLimits.serverVersion)\n"
            try? FileHandle.standardOutput.write(contentsOf: Data(text.utf8))
            return
        }
        if args.contains("--help") || args.contains("-h") {
            let usage = """
            usage: cloudstream-mcp [--version] [--token-stdin]

            Environment:
              CLOUDSTREAM_MCP_TOKEN   Scoped token from CloudStream Settings -> Advanced -> AI / MCP
              CLOUDSTREAM_MCP_PORT    Optional loopback bridge port override
            """ + "\n"
            try? FileHandle.standardOutput.write(contentsOf: Data(usage.utf8))
            return
        }

        let token: String
        if args.contains("--token-stdin") {
            guard let line = readLine(strippingNewline: true), !line.isEmpty else {
                let err = "error: --token-stdin expected a token on the first line\n"
                try? FileHandle.standardError.write(contentsOf: Data(err.utf8))
                exit(2)
            }
            token = line
        } else {
            token = ProcessInfo.processInfo.environment["CLOUDSTREAM_MCP_TOKEN"] ?? ""
        }

        let portOverride = ProcessInfo.processInfo.environment["CLOUDSTREAM_MCP_PORT"].flatMap(Int.init)
        let client = MCPBridgeHTTPClient(token: token, port: portOverride)
        let outputLock = OutputWriter()
        let server = MCPJSONRPCServer(backend: client) { data in
            outputLock.writeLine(data)
        }
        await MCPJSONRPCServer.runStdioLoop(server: server)
    }

    private final class OutputWriter: @unchecked Sendable {
        private let lock = NSLock()
        private let handle = FileHandle.standardOutput

        func writeLine(_ data: Data) {
            lock.lock()
            defer { lock.unlock() }
            var frame = data
            frame.append(0x0A)
            try? handle.write(contentsOf: frame)
        }
    }
}
