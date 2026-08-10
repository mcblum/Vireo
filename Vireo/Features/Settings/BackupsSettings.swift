import SwiftUI

/// Settings ▸ Backups (BACKUPS.md §2.5) — flat label:control rows per the
/// 0.0.44 Appearance ruling (see AppearanceSettings.swift header): no
/// per-setting heading+title+Tip stacks. Only the vault on/off toggle earns
/// a Tip; the three stats are self-explanatory `LabeledContent` rows.
///
/// The retention picker (Phase B, 0.0.55): "Keep vault-only messages" —
/// Forever (default) / 1 / 2 / 5 years, driving `VaultRetentionSweeper`.
/// TIGHTENING the horizon shows a count-bearing confirmation before the
/// setting takes effect (owner ruling 2026-07-30 + DESIGN.md's never-delete-
/// without-confirmation rule — the first sweep after Forever → 1 year could
/// silently delete years of archive). Cancel reverts the picker. The confirm
/// lives on the picker's OWN view node (CLAUDE.md rule 8: one alert per node).
struct BackupsSettings: View {
    @EnvironmentObject var state: AppState
    @State private var stats = VaultStats.Snapshot()
    @State private var loaded = false
    /// The tightening confirm's payload: the requested horizon + the sidecar's
    /// older-than-cutoff count. The setting is NOT yet applied while this is
    /// non-nil — Confirm applies it, Cancel just clears this.
    @State private var pendingRetention: (years: Int, count: Int)?

    /// Picker choices (owner ruling 2026-07-30): 0 = Keep Forever.
    private static let retentionChoices: [(label: String, years: Int)] =
        [("Forever", 0), ("1 year", 1), ("2 years", 2), ("5 years", 5)]

    var body: some View {
        Form {
            Section("Vault") {
                HStack {
                    TipLabel("Keep deleted messages", "Vireo keeps a hardlinked copy of every message locally, at no extra disk cost until the server's copy is gone. Turn this off and Vireo stops preserving mail the server deletes.", icon: "externaldrive.badge.checkmark")
                    Spacer()
                    Toggle("", isOn: $state.vaultEnabled).labelsHidden()
                }
                retentionPicker
                LabeledContent("Vault size", value: loaded ? byteString : "Calculating…")
                LabeledContent("Messages preserved", value: loaded ? "\(stats.messageCount)" : "—")
                LabeledContent("In Fallen", value: loaded ? "\(stats.fallenCount)" : "—")
            }
            Section {
                Text("Vireo keeps a zero-cost local copy of every message. If a server ever loses mail, it appears in the Fallen nest instead of disappearing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped).padding()
        .task { await loadStats() }
    }

    /// The retention row + its confirm, together on one dedicated node.
    private var retentionPicker: some View {
        HStack {
            Text("Keep vault-only messages")
            Spacer()
            CapsulePicker(selection: Binding(
                get: { state.vaultRetentionYears },
                set: { requestRetention($0) }
            ), options: Self.retentionChoices.map(\.years)) { years in
                Text(Self.retentionChoices.first { $0.years == years }?.label ?? "\(years)")
            }
        }
        .alert(retentionAlertTitle, isPresented: Binding(
            get: { pendingRetention != nil },
            set: { if !$0 { pendingRetention = nil } }
        )) {
            Button("Prune") {
                if let pending = pendingRetention { state.vaultRetentionYears = pending.years }
                pendingRetention = nil
            }
            Button("Cancel", role: .cancel) { pendingRetention = nil }
        } message: {
            Text(retentionAlertMessage)
        }
    }

    private var retentionAlertTitle: String {
        let count = pendingRetention?.count ?? 0
        return count > 0
            ? "Remove up to \(count) vault-only message\(count == 1 ? "" : "s")?"
            : "Prune old vault-only messages?"
    }

    private var retentionAlertMessage: String {
        let years = pendingRetention?.years ?? 1
        let count = pendingRetention?.count ?? 0
        let horizon = years == 1 ? "a year" : "\(years) years"
        let scale = count > 0 ? " — up to ~\(count) right now" : ""
        return "Messages whose only copy is the vault's, vaulted more than \(horizon) ago, " +
               "will be removed on the next sweep\(scale). Mail that still exists on a server, " +
               "sits in Fallen, or is waiting on a restore is never pruned."
    }

    /// Loosening (a longer horizon, or back to Forever) applies immediately —
    /// nothing becomes deletable that wasn't already. Tightening routes
    /// through the count-bearing confirm; the binding's source is unchanged
    /// until Confirm, so Cancel reverts the picker for free.
    private func requestRetention(_ years: Int) {
        let current = state.vaultRetentionYears
        guard years != current else { return }
        let isTightening = years != 0 && (current == 0 || years < current)
        guard isTightening else {
            state.vaultRetentionYears = years
            return
        }
        Task {
            let cutoff = VaultRetentionSweeper.cutoff(retentionYears: years, now: Date()) ?? .distantPast
            let count = (try? await state.vaultStore.countVaultedBefore(cutoff)) ?? 0
            pendingRetention = (years: years, count: count)
        }
    }

    private var byteString: String {
        ByteCountFormatter.string(fromByteCount: stats.vaultBytes, countStyle: .file)
    }

    private func loadStats() async {
        stats = await VaultStats.snapshot(store: state.vaultStore, notmuch: state.notmuch)
        loaded = true
    }
}
