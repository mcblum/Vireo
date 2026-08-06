import SwiftUI
import AppKit

/// Settings ▸ MCP — the opt-in switch for the agent server. Kept deliberately
/// small: a toggle, a port, a live status line, and a connect snippet for
/// whichever agent harness the user picks (Matt: "I only use Claude, but
/// maybe OpenCode / Codex / whatever people use"). Everything binds straight
/// to `state.mcpConfig` (whose didSet persists + rebinds the listener only
/// when the port or enabled flag actually changes — see
/// AppState.applyMCPServerState — so the auth toggle below never restarts
/// the socket).
struct MCPSettings: View {
    @EnvironmentObject var state: AppState
    @State private var portText = ""
    @State private var copied = false
    // The token lives in the Keychain, invisible to SwiftUI — bump this after
    // Regenerate so body re-runs and the connect snippet shows the new token.
    @State private var tokenEpoch = 0
    /// Which harness's snippet to show — persisted like other Settings UI
    /// prefs (AppearanceMode / TextSize pattern), not routed through AppState.
    @AppStorage(MCPHarness.storageKey) private var harnessRaw = MCPHarness.claudeCode.rawValue

    var body: some View {
        Form {
            Section("MCP server") {
                HStack {
                    TipLabel("Let agents connect to Vireo", "Runs a local MCP (Model Context Protocol) server so AI agents — Claude Code, Claude Desktop, and friends — can search your mail, read threads, triage, and open drafts for you to review. Local-only: it listens on 127.0.0.1 and is never reachable from the network. Agents can never send mail; compose always opens a draft for you.", icon: "puzzlepiece.extension")
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { state.mcpConfig.enabled },
                        set: { state.mcpConfig.enabled = $0 }
                    )).labelsHidden()
                }

                LabeledField(label: "Port", text: $portText, placeholder: "8765")
                    .onAppear { portText = String(state.mcpConfig.port) }
                    .onSubmit { commitPort() }
                    .disabled(state.mcpConfig.enabled)   // stop before rebinding
                if state.mcpConfig.enabled {
                    Text("Stop the server to change the port.")
                        .font(.caption2).foregroundStyle(.tertiary)
                }

                if state.mcpConfig.enabled {
                    StatusIndicator(status: statusInfo)
                }
            }

            Section("Authentication") {
                HStack {
                    TipLabel("Require authentication", "Off: any process on this Mac can talk to the server (it is still never reachable from the network). On: Vireo generates a token — kept in your Keychain — and refuses connections without it. The connect snippet below includes the token automatically.", icon: "lock")
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { state.mcpConfig.isAuthRequired },
                        set: { state.mcpConfig.requireAuth = $0 }
                    )).labelsHidden()
                }
                if state.mcpConfig.isAuthRequired {
                    HStack(spacing: 8) {
                        Text("Token compromised?")
                            .font(.caption).foregroundStyle(.secondary)
                        TextPillButton(title: "Regenerate", tint: Theme.accent) {
                            state.mcpRegenerateAuthToken()
                            tokenEpoch += 1
                        }
                        Spacer()
                    }
                    Text("Regenerating invalidates the old token — reconnect agents with the new snippet.")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }

            if state.mcpConfig.enabled {
                Section {
                    LabeledPicker(label: "Harness", selection: $harnessRaw) {
                        ForEach(MCPHarness.allCases) { harness in
                            Text(harness.label).tag(harness.rawValue)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Spacer()
                            TextPillButton(title: copied ? "Copied" : "Copy", tint: Theme.accent,
                                           check: copied) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(connectSnippet, forType: .string)
                                copied = true
                                Task { try? await Task.sleep(for: .seconds(2)); copied = false }
                            }
                        }
                        ScrollView(.vertical) {
                            Text(connectSnippet)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 160)
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.08)))

                    if let caption = selectedHarness.caption {
                        Text(caption)
                            .font(.caption2).foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    HStack(spacing: 5) {
                        Text("Connect an agent")
                        Tip("Tools: search_mail (Vireo's search syntax, including is:human), read_thread, triage (archive/trash/flag/spam/move — all undoable), sync_now (check for new mail now and wait for the pass to finish), list_mailboxes, save_nest (create or update)/delete_nest, compose_draft (optionally inserting one of your templates), templates (list/upsert/delete — an agent can stock the library, but fill-in blanks are always yours in the composer), plus workflows (list/upsert/delete/test/apply/enable/disable — a workflow an agent creates stays OFF until you approve it: in Settings ▸ Workflows, or by telling your agent to enable it. Webhook and model consent stays in Settings).", icon: "wrench.and.screwdriver")
                    }
                }
            }
        }
        .formStyle(.grouped).padding()
    }

    private var selectedHarness: MCPHarness { MCPHarness(rawValue: harnessRaw) ?? .claudeCode }

    /// The snippet for whichever harness is selected — recomputed from live
    /// state every time the port, the auth toggle, or the harness picker
    /// changes. The token is minted lazily (Keychain, first use) only when
    /// auth is on AND this section is actually on screen.
    private var connectSnippet: String {
        let token = state.mcpConfig.isAuthRequired ? state.mcpAuthToken(createIfMissing: true) : nil
        return selectedHarness.snippet(port: state.mcpConfig.port, token: token)
    }

    private var statusInfo: StatusInfo {
        // Restarting (a port change, or an EADDRINUSE retry after our own
        // just-cancelled listener) is transient, not a failure — only a
        // genuine external conflict after retries land in lastError below.
        if state.mcpServer.isRestarting {
            return .init(kind: .running, message: "Restarting…")
        }
        if let err = state.mcpServer.lastError { return .init(kind: .failure, message: "Failed: \(err)") }
        if state.mcpServer.isRunning {
            return .init(kind: .success, message: "Listening on 127.0.0.1:\(state.mcpConfig.port)")
        }
        return .init(kind: .running, message: "Starting…")
    }

    private func commitPort() {
        guard let port = UInt16(portText.trimmingCharacters(in: .whitespaces)), port > 0 else {
            portText = String(state.mcpConfig.port)
            return
        }
        state.mcpConfig.port = port
    }
}
