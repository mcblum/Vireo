import SwiftUI

/// Settings ▸ Backups (BACKUPS.md §2.5) — flat label:control rows per the
/// 0.0.44 Appearance ruling (see AppearanceSettings.swift header): no
/// per-setting heading+title+Tip stacks. Only the vault on/off toggle earns
/// a Tip; the three stats are self-explanatory `LabeledContent` rows.
///
/// No retention picker here yet: BACKUPS.md §2.5 sketches a "keep forever /
/// prune after N years" control, but pruning is Phase B — nothing in the
/// codebase implements it, so shipping the picker now would be a dead
/// control with no effect (settings-storage-tests.md's own recommendation).
/// Add it when the pruning sweep exists.
struct BackupsSettings: View {
    @EnvironmentObject var state: AppState
    @State private var stats = VaultStats.Snapshot()
    @State private var loaded = false

    var body: some View {
        Form {
            Section("Vault") {
                Toggle("Keep deleted messages", isOn: $state.vaultEnabled)
                Tip("Vireo keeps a hardlinked copy of every message locally, at no extra disk cost until the server's copy is gone. Turn this off and Vireo stops preserving mail the server deletes.", icon: "externaldrive.badge.checkmark")
                LabeledContent("Vault size", value: loaded ? byteString : "Calculating…")
                LabeledContent("Messages preserved", value: loaded ? "\(stats.messageCount)" : "—")
                LabeledContent("In Purgatory", value: loaded ? "\(stats.purgatoryCount)" : "—")
            }
            Section {
                Text("Vireo keeps a zero-cost local copy of every message. If a server ever loses mail, it appears in the Purgatory nest instead of disappearing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped).padding()
        .task { await loadStats() }
    }

    private var byteString: String {
        ByteCountFormatter.string(fromByteCount: stats.vaultBytes, countStyle: .file)
    }

    private func loadStats() async {
        stats = await VaultStats.snapshot(store: state.vaultStore, notmuch: state.notmuch)
        loaded = true
    }
}
