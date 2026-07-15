import SwiftUI

/// Settings ▸ Diagnostics — the opt-in switch for crash & error reporting. This pane
/// owns "what talks to the network beyond your mail servers": the copy is explicit
/// about what does and does not leave the machine. Crash reporting binds straight to
/// `state.diagnostics` (whose didSet persists and starts/stops the reporter live).
/// (Software-update controls moved to Settings ▸ Updates.)
struct DiagnosticsSettings: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var syncEngine: SyncEngine
    @EnvironmentObject var assistant: AssistantEngine
    @State private var confirmRestore = false
    @State private var restoreResult: String?
    @State private var generatingBundle = false
    @State private var bundleResult: String?

    var body: some View {
        Form {
            tagBackupSection
            Section("Crash & error reporting") {
                // Each toggle + its tip is ONE form row (grouped forms ignore
                // .listRowSeparator, so a sibling-row tip draws a hairline).
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Send crash reports to help fix Vireo", isOn: Binding(
                        get: { state.diagnostics.enabled },
                        set: { state.diagnostics.enabled = $0 }
                    ))
                    Tip("Off by default. When on, a crash or serious error sends a technical report — the stack trace, Vireo's version, and macOS version — to Vireo's own self-hosted server. No third party is involved.",
                        "**Never included:** your email, addresses, subjects, message bodies, account names, or passwords. Reports carry no personal information and can't identify you.",
                        "Turning it off closes the reporter immediately — nothing further is sent. You can change your mind anytime.")
                }

                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Invasive diagnostics", isOn: Binding(
                        get: { state.diagnostics.invasive ?? false },
                        set: { state.diagnostics.invasive = $0 }
                    ))
                    .disabled(!state.diagnostics.enabled)
                    Tip("For debugging volunteers. Only applies while crash reporting is on: stall and error reports then also carry the last moments of Vireo's activity log and the open view — which can reveal **subject lines and sender names** to Vireo's report server. Never message bodies or passwords. Leave this off unless you're actively helping chase a problem.", icon: "stethoscope")
                }
            }

            troubleshootingSection
        }
        .formStyle(.grouped).padding()
    }

    /// "Generate Troubleshooting Bundle" — the disclosure text is the contract:
    /// it must match what TroubleshootingBundle collects and TROUBLESHOOTING.md
    /// documents. Change all three together. Nothing is sent anywhere — the zip
    /// stays wherever the user saves it.
    @ViewBuilder private var troubleshootingSection: some View {
        Section("Troubleshooting") {
            VStack(alignment: .leading, spacing: 6) {
                Text("""
                Creates a zip you can attach to a bug report. It collects: app and macOS versions; \
                basic system information (hardware model, memory, free disk space, where your mail \
                data lives on disk and how large it is); your account/server configuration (addresses \
                and hostnames — passwords stay in Keychain and are never included); folder-role \
                resolution; mailbox tag counts (numbers only); the assistant's settings, decision log, \
                and AI summaries (these include sender names and subject lines); a live connectivity \
                check of your model server; the app's diagnostic log; and recent model-call records \
                with timing and verdicts. A debugging guide is included in the zip. Message bodies \
                and attachments are never included.
                """)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("Generate Troubleshooting Bundle…") { generateBundle() }
                        .disabled(generatingBundle)
                    if generatingBundle {
                        ProgressView().controlSize(.small)
                        Text("Collecting…").font(.caption).foregroundStyle(.secondary)
                    }
                    if let bundleResult {
                        Text(bundleResult).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func generateBundle() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Vireo-Troubleshooting-\(Self.bundleStamp()).zip"
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        panel.title = "Save Troubleshooting Bundle"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        generatingBundle = true
        bundleResult = nil
        Task {
            defer { generatingBundle = false }
            do {
                try await TroubleshootingBundle.generate(state: state, assistant: assistant,
                                                         destination: dest)
                bundleResult = "Saved ✓"
                NSWorkspace.shared.activateFileViewerSelecting([dest])
            } catch {
                bundleResult = "Failed: \(error.localizedDescription)"
            }
        }
    }

    private static func bundleStamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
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
            // Title + action share the top line; the tip runs full width below
            // (a side-by-side tip gets squeezed against the button).
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    if let newest = SyncForensics.newestBackupDate {
                        Text("Newest backup: \(newest.formatted(date: .abbreviated, time: .shortened))")
                    } else {
                        Text("No backup yet — one is written before syncs (at most every 30 minutes).")
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Restore Tags…") { confirmRestore = true }
                        .disabled(SyncForensics.newestBackupDate == nil)
                }
                Tip("Backups snapshot every message's tags (read, flags, folders' inbox state, assistant verdicts). Restoring replays the newest snapshot — changes made after it revert too.", icon: "archivebox")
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
