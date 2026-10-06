import Foundation

/// Per-sender screening overrides — the correction loop for `is:human`.
///
/// The header heuristics can't reach everything: a self-hosted service (Rallly,
/// a Synology NAS) sends plain mail with no bulk machinery and reads as a
/// person; conversely a real person can write through tooling that stamps bulk
/// headers. "Treat sender as automated / as a person" records the user's
/// verdict here, and `AppState.screenSenders()` consults it BEFORE the
/// heuristics — an override always wins, the same way Not Spam beats bogofilter.
///
/// Keyed by lowercased address. Persisted as JSON in Application Support
/// (small, durable, user-authored — exactly like the trusted-senders store).
@MainActor
final class SenderOverrideStore: ObservableObject {
    /// The user's verdict: `.automated` (machinery, however human it looks) or
    /// `.person` (a person, whatever the headers say — also counts as `known`,
    /// so `is:human` surfaces them).
    enum Verdict: String, Codable, Sendable {
        case automated
        case person
    }

    @Published private(set) var overrides: [String: Verdict] = [:]

    private let storeURL: URL
    nonisolated static var defaultURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("sender-overrides.json")
    }

    /// `url` is injectable so tests can use a throwaway file.
    init(url: URL = SenderOverrideStore.defaultURL) {
        storeURL = url
        load()
    }

    /// The override for `address`, or nil = let the heuristics decide.
    func verdict(for address: String) -> Verdict? {
        overrides[Self.key(address)]
    }

    /// Record (or with nil, clear) the user's verdict for `address`.
    /// Returns true if anything changed — the caller re-screens that sender.
    @discardableResult
    func set(_ verdict: Verdict?, for address: String) -> Bool {
        let k = Self.key(address)
        guard !k.isEmpty, overrides[k] != verdict else { return false }
        overrides[k] = verdict
        save()
        return true
    }

    /// Immutable copy for off-main-actor screening passes.
    var snapshot: [String: Verdict] { overrides }

    private static func key(_ address: String) -> String {
        address.lowercased().trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Persistence

    private func save() {
        StoreWriter.shared.write(overrides, to: storeURL)   // off main, in order (#21)
    }

    // main-actor I/O: launch-only read of a small store, ordered behind pending writes.
    private func load() {
        guard let data = StoreWriter.shared.readSynchronously(storeURL),
              let stored = try? JSONDecoder().decode([String: Verdict].self, from: data) else { return }
        overrides = stored
    }
}
