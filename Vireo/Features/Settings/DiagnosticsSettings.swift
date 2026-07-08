import SwiftUI

/// Settings ▸ Diagnostics — the opt-in switch for crash & error reporting.
/// OFF by default and disclosed plainly: this is the one place mail-app failures
/// can be sent off the machine, so the copy is explicit about what does and does
/// not leave, and it binds straight to `state.diagnostics` (whose didSet persists
/// and starts/stops the reporter live).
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
