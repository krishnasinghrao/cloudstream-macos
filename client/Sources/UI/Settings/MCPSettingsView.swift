import AppKit
import SwiftUI

/// Settings → Advanced → AI / MCP section (ADR-0026).
/// Disabled by default; exposes enable toggle, Tier 2 auto-approve toggle,
/// scoped token management, ready-to-copy client config snippet, and redacted audit log.
struct MCPSettingsSection: View {
    @State private var bridge = MCPBridgeService.shared
    @State private var showAuditLog = false
    @State private var copiedConfig = false
    @State private var confirmRevoke = false

    var body: some View {
        Section {
            Toggle("Enable local MCP server", isOn: Binding(
                get: { bridge.isEnabled },
                set: { bridge.isEnabled = $0 }
            ))
            .help("Allows local MCP-compatible AI assistants to talk to CloudStream over 127.0.0.1 using a scoped token. Disabled by default.")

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
                .help("Lets AI clients apply status, rating, favorite, note, page, extension toggle, and playback changes without preview confirmation. High-trust actions (Tier 3) always ask in-app.")

                LabeledContent("Client Token") {
                    HStack(spacing: 8) {
                        Text(bridge.tokenFingerprint == "none" ? "None" : "Active (\(bridge.tokenFingerprint)…)")
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                        Button("Rotate") {
                            _ = bridge.rotateToken()
                        }
                        Button("Revoke", role: .destructive) {
                            confirmRevoke = true
                        }
                        .disabled(bridge.tokenFingerprint == "none")
                    }
                }

                LabeledContent("MCP Config Snippet") {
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
                .help("Copies a JSON config snippet containing the path to cloudstream-mcp and your scoped token.")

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
            Text("Loopback only (127.0.0.1) with Keychain-stored scoped tokens, never the engine bearer token. Tier 3 actions (repos, extension installs/uninstalls, library deletion) always require clicking confirmation in CloudStream. Raw SQLite, cookies, and credentials are never exposed.")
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
            Text("Records tool name, permission tier, outcome, client fingerprint, and duration only. No tokens, cookies, notes, or payloads are stored.")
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
