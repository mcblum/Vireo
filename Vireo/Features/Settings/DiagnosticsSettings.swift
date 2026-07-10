import SwiftUI

/// Settings ▸ Diagnostics — the opt-in switch for crash & error reporting. This pane
/// owns "what talks to the network beyond your mail servers": the copy is explicit
/// about what does and does not leave the machine. Crash reporting binds straight to
/// `state.diagnostics` (whose didSet persists and starts/stops the reporter live).
/// (Software-update controls moved to Settings ▸ Updates.)
struct DiagnosticsSettings: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        Form {
            Section("Crash & error reporting") {
                Toggle("Send crash reports to help fix Vireo", isOn: Binding(
                    get: { state.diagnostics.enabled },
                    set: { state.diagnostics.enabled = $0 }
                ))
                Text("Off by default. When on, a crash or serious error sends a technical report — the stack trace, Vireo's version, and macOS version — to Vireo's own self-hosted server. No third party is involved.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("**Never included:** your email, addresses, subjects, message bodies, account names, or passwords. Reports carry no personal information and can't identify you.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Invasive diagnostics", isOn: Binding(
                    get: { state.diagnostics.invasive ?? false },
                    set: { state.diagnostics.invasive = $0 }
                ))
                .disabled(!state.diagnostics.enabled)
                Text("For debugging volunteers. Only applies while crash reporting is on: stall and error reports then also carry the last moments of Vireo's activity log and the open view — which can reveal **subject lines and sender names** to Vireo's report server. Never message bodies or passwords. Leave this off unless you're actively helping chase a problem.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Text("Turning this off closes the reporter immediately — nothing further is sent. You can change your mind anytime.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped).padding()
    }
}
