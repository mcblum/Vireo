import Foundation

/// The user's per-sender FLOCK rulings: "mail from this address is always kind X".
/// A deliberate, deterministic override of the model's mail-kind guess — the same
/// idea as `SenderRuleStore` does for spam/ham, but on the kind axis. Consulted at
/// classification time (via a value snapshot handed to the classifier), so a
/// consistent automated sender — a game-schedule notifier, a receipts address — is
/// filed into the right Flock every time without a model coin-flip. Created by the
/// "Change Flock ▸ … · Always file this sender here" correction.
///
/// Persisted as address → MailKind slug (not the enum), so an unknown slug from a
/// future taxonomy simply drops on load instead of failing the whole decode.
@MainActor
final class SenderKindStore: ObservableObject {
    /// lowercased address → ruled kind. Latest ruling per address wins.
    @Published private(set) var rules: [String: MailKind] = [:]

    private let storeURL: URL
    nonisolated static var defaultURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("sender-kinds.json")
    }

    /// `url` is injectable so tests use a throwaway file, never the shared app-support store.
    init(url: URL = SenderKindStore.defaultURL) {
        storeURL = url
        load()
    }

    /// The user's kind ruling for an address, if any (case-insensitive).
    func kind(for address: String) -> MailKind? { rules[normalized(address)] }

    /// Set (or replace) the kind ruling for an address. Only nestable kinds — a rule
    /// pins mail to a Flock, and `.other` is not one.
    func set(_ address: String, _ kind: MailKind) {
        let a = normalized(address)
        guard !a.isEmpty, kind.nestable, rules[a] != kind else { return }
        rules[a] = kind
        save()
    }

    /// Remove an address's ruling.
    func remove(_ address: String) {
        if rules.removeValue(forKey: normalized(address)) != nil { save() }
    }

    /// The explicit rulings, address-sorted — the editable list in Settings.
    var explicit: [(address: String, kind: MailKind)] {
        rules.map { ($0.key, $0.value) }.sorted { $0.0 < $1.0 }
    }

    /// A plain value snapshot (address → slug) for the classifier's per-pass override —
    /// Sendable, so it crosses into the (non-MainActor) classifier without touching this
    /// @MainActor store off the main actor.
    func snapshot() -> [String: String] {
        rules.reduce(into: [:]) { $0[$1.key] = $1.value.rawValue }
    }

    private func normalized(_ address: String) -> String {
        address.lowercased().trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Persistence (address → slug)

    private func save() {
        let slugs = rules.reduce(into: [String: String]()) { $0[$1.key] = $1.value.rawValue }
        StoreWriter.shared.write(slugs, to: storeURL)   // off main, in order (#21)
    }

    // main-actor I/O: launch-only read of a small store, ordered behind pending writes.
    private func load() {
        guard let data = StoreWriter.shared.readSynchronously(storeURL),
              let slugs = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        rules = slugs.reduce(into: [:]) { dict, pair in
            if let k = MailKind(rawValue: pair.value), k.nestable { dict[pair.key] = k }
        }
    }
}
