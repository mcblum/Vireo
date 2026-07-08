import SwiftUI
import AppKit

/// Settings ▸ MCP — the opt-in switch for the agent server. Kept deliberately
/// small: a toggle, a port, a live status line, and the one command an agent
/// user needs to connect. Everything binds straight to `state.mcpConfig`
/// (whose didSet persists + restarts the listener).
struct MCPSettings: View {
    @EnvironmentObject var state: AppState
    @State private var portText = ""
    @State private var copied = false

    var body: some View {
        Form {
            Section("MCP server") {
                Toggle("Let agents connect to Vireo", isOn: Binding(
                    get: { state.mcpConfig.enabled },
                    set: { state.mcpConfig.enabled = $0 }
                ))
                Text("Runs a local MCP (Model Context Protocol) server so AI agents — Claude Code, Claude Desktop, and friends — can search your mail, read threads, triage, and open drafts for you to review. Local-only: it listens on 127.0.0.1 and is never reachable from the network. Agents can never send mail; compose always opens a draft for you.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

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

            if state.mcpConfig.enabled {
                Section("Connect an agent") {
                    HStack(spacing: 8) {
                        Text(connectCommand)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        TextPillButton(title: copied ? "Copied" : "Copy", tint: Theme.accent) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(connectCommand, forType: .string)
                            copied = true
                            Task { try? await Task.sleep(for: .seconds(2)); copied = false }
                        }
                    }
                    Text("Tools: search_mail (Vireo's search syntax, including is:human), read_thread, triage (archive/trash/flag/spam/move — all undoable), list_mailboxes, save_nest, compose_draft.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped).padding()
    }

    private var connectCommand: String {
        "claude mcp add --transport http vireo http://127.0.0.1:\(state.mcpConfig.port)/mcp"
    }

    private var statusInfo: StatusInfo {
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
