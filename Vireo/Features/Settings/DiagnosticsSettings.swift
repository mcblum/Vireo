import SwiftUI

/// Settings ▸ Diagnostics — the opt-in switch for crash & error reporting. This pane
/// owns "what talks to the network beyond your mail servers": the copy is explicit
/// about what does and does not leave the machine. Crash reporting binds straight to
/// `state.diagnostics` (whose didSet persists and starts/stops the reporter live).
/// (Software-update controls moved to Settings ▸ Updates.)
struct DiagnosticsSettings: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var syncEngine: SyncEngine
    @State private var confirmRestore = false
    @State private var restoreResult: String?

    var body: some View {
        Form {
            tagBackupSection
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

    /// 0.0.39: the tag-backup + PROMPTED wipe-restore flow. Detection (a sync
    /// rewrote a folder's sync state) shows a warning here and posts a banner;
    /// restoring is always an explicit click — a backup is up to 30 minutes
    /// old, so replaying it also reverts legitimate changes made since (which
    /// is exactly why it never runs automatically).
    @ViewBuilder private var tagBackupSection: some View {
        Section("Mail tag backups") {
            if let suspected = syncEngine.tagWipeSuspectedAt {
                Label {
                    Text("A sync at \(suspected.formatted(date: .abbreviated, time: .shortened)) rewrote a folder's sync state — read/flag state may have been wiped. If your mail looks wrong, restore below.")
                        .font(.caption)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    if let newest = SyncForensics.newestBackupDate {
                        Text("Newest backup: \(newest.formatted(date: .abbreviated, time: .shortened))")
                    } else {
                        Text("No backup yet — one is written before syncs (at most every 30 minutes).")
                            .foregroundStyle(.secondary)
                    }
                    Text("Backups snapshot every message's tags (read, flags, folders' inbox state, assistant verdicts). Restoring replays the newest snapshot — changes made after it revert too.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Restore Tags…") { confirmRestore = true }
                    .disabled(SyncForensics.newestBackupDate == nil)
            }
            if let restoreResult {
                Text(restoreResult).font(.caption).foregroundStyle(.secondary)
            }
        }
        .alert("Restore tags from backup?", isPresented: $confirmRestore) {
            Button("Restore", role: .destructive) { restoreTags() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every message's tags return to the newest backup's state. Reads, flags, and filing done since the backup will revert.")
        }
    }

    private func restoreTags() {
        Task { @MainActor in
            do {
                try await SyncForensics.restoreTags()
                await state.reconcileIndex()
                syncEngine.tagWipeSuspectedAt = nil
                restoreResult = "Tags restored."
            } catch {
                restoreResult = "Restore failed: \(error.localizedDescription)"
            }
        }
    }
}
