import AppKit
import SwiftUI

/// Settings → Advanced → AI / MCP section (ADR-0026).
/// Disabled by default; exposes enable toggle, Tier 2 auto-approve toggle,
/// scoped token management, ready-to-copy client config snippet, and redacted audit log.
struct MCPSettingsSection: View {
    @State private var bridge = MCPBridgeService.shared
    @State private var showAuditLog = false
    @State private var copiedConfig = false
    @State private var copiedCommand = false
    @State private var confirmRevoke = false

    var body: some View {
        Section {
            Toggle("Enable local MCP server", isOn: Binding(
                get: { bridge.isEnabled },
                set: { bridge.isEnabled = $0 }
            ))
            .help("Lets AI assistants on this Mac (Claude Desktop, Claude Code, Cursor and other MCP clients) use CloudStream over 127.0.0.1 with a token you control. Off by default.")

            if bridge.isEnabled {
                LabeledContent("Status") {
                    if bridge.isRunning, let port = bridge.port {
                        Text("Listening on 127.0.0.1:\(port)")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else if let error = bridge.lastError {
                        Text(error)
                            .font(.callout)
                            .foregroundStyle(.red)
                    } else {
                        Text("Starting…")
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle("Auto-approve reversible changes (Tier 2)", isOn: Binding(
                    get: { bridge.autoApproveTier2 },
                    set: { bridge.autoApproveTier2 = $0 }
                ))
                .help("Lets AI assistants change watch status, ratings, favorites, notes, pages, extension on/off and playback without asking each time. Repositories, installs, removals and history deletion always ask here.")

                LabeledContent("Client Token") {
                    HStack(spacing: 8) {
                        Text(bridge.tokenFingerprint == "none" ? "None" : "Active (\(bridge.tokenFingerprint)…)")
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                        Button(bridge.tokenFingerprint == "none" ? "Create" : "Rotate") {
                            _ = bridge.rotateToken()
                        }
                        .help("Makes a new token. Clients set up with the old one stop working until you copy their configuration again.")
                        Button("Revoke", role: .destructive) {
                            confirmRevoke = true
                        }
                        .disabled(bridge.tokenFingerprint == "none")
                    }
                }

                if let tokenError = bridge.tokenError {
                    Text(tokenError)
                        .font(.callout)
                        .foregroundStyle(.red)
                }

                LabeledContent("Claude Desktop, Cursor") {
                    Button(copiedConfig ? "Copied" : "Copy Config JSON") {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(bridge.configSnippet(), forType: .string)
                        copiedConfig = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2))
                            copiedConfig = false
                        }
                    }
                    .disabled(bridge.tokenFingerprint == "none")
                }
                .help("Copies the mcpServers JSON with the path to cloudstream-mcp and your token. Keep it private: anyone with the token can use these tools while CloudStream runs.")

                LabeledContent("Claude Code") {
                    Button(copiedCommand ? "Copied" : "Copy Command") {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(bridge.claudeCodeCommand(), forType: .string)
                        copiedCommand = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2))
                            copiedCommand = false
                        }
                    }
                    .disabled(bridge.tokenFingerprint == "none")
                }
                .help("Copies a claude mcp add command for Terminal.")

                LabeledContent("Audit Log") {
                    HStack(spacing: 8) {
                        Text("\(bridge.auditLog.entries.count) events")
                            .foregroundStyle(.secondary)
                        Button("View…") { showAuditLog = true }
                    }
                }
            }
        } header: {
            Text("AI / MCP")
        } footer: {
            Text("Only programs on this Mac with the token can connect, and never while CloudStream is locked. Adding or removing repositories, installing or removing extensions and deleting library data always wait for you to confirm here. Cookies, passwords and the library database are never shared.")
                .foregroundStyle(.secondary)
        }
        .confirmationDialog("Revoke the active MCP client token?", isPresented: $confirmRevoke) {
            Button("Revoke Token", role: .destructive) { bridge.revokeToken() }
        } message: {
            Text("Connected AI clients will immediately receive 401 Unauthorized until you rotate a new token and update their config.")
        }
        .sheet(isPresented: $showAuditLog) {
            MCPAuditLogSheet(auditLog: bridge.auditLog)
        }
    }
}

private struct MCPAuditLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    let auditLog: MCPAuditLog

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("MCP Audit Log")
                    .font(.headline)
                Spacer()
                Button("Clear") { auditLog.clear() }
                    .disabled(auditLog.entries.isEmpty)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            Text("Tool name, permission tier, outcome, client fingerprint and duration only, kept until CloudStream quits. No tokens, cookies, notes or results are stored.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if auditLog.entries.isEmpty {
                ContentUnavailableView("No MCP calls yet", systemImage: "list.bullet.rectangle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(auditLog.entries) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.tool)
                                .font(.body.monospaced())
                            Text("\(entry.tier.displayName) · \(entry.outcome) · client \(entry.clientId)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("\(entry.durationMs) ms")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(entry.timestamp.formatted(date: .omitted, time: .standard))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        }
        .padding()
        .frame(width: 560, height: 420)
    }
}
