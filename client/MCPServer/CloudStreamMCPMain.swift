import Darwin
import Foundation

/// Stdio MCP server executable (`CloudStream.app/Contents/MacOS/cloudstream-mcp`).
/// Reads the scoped MCP token from `CLOUDSTREAM_MCP_TOKEN` or, with
/// `--token-stdin`, from the first line of standard input (never argv), and
/// forwards JSON-RPC 2.0 tool calls to the running app's loopback bridge
/// found through `~/.cloudstream-macos/mcp/bridge.json`.
@main
enum CloudStreamMCPMain {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--version") || args.contains("-v") {
            writeStdout("\(MCPLimits.serverName) \(MCPLimits.serverVersion)\n")
            return
        }
        if args.contains("--help") || args.contains("-h") {
            writeStdout("""
            usage: cloudstream-mcp [--version] [--token-stdin]

            Speaks the Model Context Protocol on standard input and output and
            forwards tool calls to CloudStream while it runs. Turn the server on
            in CloudStream Settings → Advanced → AI / MCP and copy the client
            configuration from there.

            Environment:
              CLOUDSTREAM_MCP_TOKEN   Scoped token from CloudStream Settings → Advanced → AI / MCP
              CLOUDSTREAM_MCP_PORT    Optional loopback bridge port override

            """)
            return
        }
        if let unknown = args.first(where: { $0 != "--token-stdin" }) {
            writeStderr("error: unknown argument \(unknown.prefix(64)); see --help\n")
            exit(64)
        }

        let token: String
        if args.contains("--token-stdin") {
            guard let line = readFirstLineUnbuffered(), !line.isEmpty else {
                writeStderr("error: --token-stdin expected a token on the first line\n")
                exit(64)
            }
            token = line
        } else {
            token = ProcessInfo.processInfo.environment["CLOUDSTREAM_MCP_TOKEN"] ?? ""
        }
        if token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Keep serving: tools/list still works and each call explains how to fix it.
            writeStderr("cloudstream-mcp: CLOUDSTREAM_MCP_TOKEN is not set; tool calls will fail until it is.\n")
        }

        let portOverride = ProcessInfo.processInfo.environment["CLOUDSTREAM_MCP_PORT"].flatMap(Int.init)
        let client = MCPBridgeHTTPClient(token: token, port: portOverride)
        let output = OutputWriter()
        let server = MCPJSONRPCServer(backend: client) { data in
            output.writeLine(data)
        }
        await MCPJSONRPCServer.runStdioLoop(server: server)
    }

    /// Reads one line from file descriptor 0 a byte at a time. `readLine()`
    /// would fill the C stdio buffer and swallow the JSON-RPC frames after it.
    private static func readFirstLineUnbuffered(maxBytes: Int = 1_024) -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while bytes.count < maxBytes {
            let count = read(STDIN_FILENO, &byte, 1)
            if count < 0 && errno == EINTR { continue }
            guard count == 1 else { break }
            if byte == 0x0A { break }
            bytes.append(byte)
        }
        if bytes.last == 0x0D { bytes.removeLast() }
        return String(bytes: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespaces)
    }

    private static func writeStdout(_ text: String) {
        try? FileHandle.standardOutput.write(contentsOf: Data(text.utf8))
    }

    private static func writeStderr(_ text: String) {
        try? FileHandle.standardError.write(contentsOf: Data(text.utf8))
    }

    /// Serialises frames so concurrent tool results never interleave on stdout.
    private final class OutputWriter: @unchecked Sendable {
        private let lock = NSLock()
        private let handle = FileHandle.standardOutput

        func writeLine(_ data: Data) {
            var frame = data
            frame.append(0x0A)
            lock.lock()
            defer { lock.unlock() }
            try? handle.write(contentsOf: frame)
        }
    }
}
