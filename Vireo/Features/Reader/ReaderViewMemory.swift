import Foundation

/// Remembers how a message was being viewed — Reader vs Original, and whether
/// remote images were loaded — at two scopes:
///
/// 1. **Session memory** (in-memory, per thread): leaving a thread and coming
///    back restores the exact view you left, instead of resetting to defaults.
///    Deliberately NOT persisted — "Load images" is a privacy decision, and a
///    relaunch re-asking is the right default posture.
/// 2. **Sender preferences** (persisted JSON): an explicit "always view this
///    sender like this" — the Gmail "always display images from…" shape, but
///    covering the view mode too. Saved only by an explicit user action, never
///    inferred from reading habits: the pin menu's "Always Show … Like This",
///    or (since 0.0.85) flipping the Reader/Original toggle, which records the
///    VIEW MODE only. Auto-loading images for a sender stays a deliberate
///    opt-in made from the pin menu, knowing it reveals their IP to that
///    sender's image hosts (SECURITY.md row 10) — a flip never turns it on.
///
/// Seeding precedence in the reader: session memory (you just had it open) →
/// sender preference (your standing rule) → the global default
/// (`ReaderModeResolver`).
@MainActor
final class ReaderViewMemoryStore: ObservableObject {

    struct ViewChoice: Codable, Equatable {
        /// true = the sender's Original markup; false = Reader view.
        var original: Bool
        var loadImages: Bool

        /// Menu/settings description: "Original · loads images", "Reader".
        var summary: String {
            (original ? "Original" : "Reader") + (loadImages ? " · loads images" : "")
        }
    }

    // MARK: - Session memory (per thread, in-memory)

    private var session: [String: ViewChoice] = [:]
    private var sessionOrder: [String] = []
    /// Plenty for a reading session; keeps an all-day session from growing
    /// without bound.
    private let sessionCap = 300

    func sessionChoice(forThread id: String) -> ViewChoice? { session[id] }

    func rememberSession(threadID: String, choice: ViewChoice) {
        if session[threadID] == nil {
            sessionOrder.append(threadID)
            if sessionOrder.count > sessionCap {
                session[sessionOrder.removeFirst()] = nil
            }
        }
        session[threadID] = choice
    }

    // MARK: - Sender preferences (persisted)

    @Published private(set) var senderPrefs: [String: ViewChoice] = [:]

    private let storeURL: URL
    nonisolated static var defaultURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("reader-sender-prefs.json")
    }

    /// `url` is injectable so tests can use a throwaway file.
    init(url: URL = ReaderViewMemoryStore.defaultURL) {
        storeURL = url
        load()
    }

    func senderPref(for address: String) -> ViewChoice? {
        senderPrefs[Self.key(address)]
    }

    /// Record (or with nil, clear) the standing view rule for `address`.
    func setSenderPref(_ choice: ViewChoice?, for address: String) {
        let k = Self.key(address)
        guard !k.isEmpty, senderPrefs[k] != choice else { return }
        senderPrefs[k] = choice
        save()
    }

    /// A Reader/Original flip, remembered for the sender: the view mode
    /// changes, an existing image rule is kept as it was, and a new rule
    /// never loads images (that stays the pin menu's explicit opt-in).
    func rememberViewMode(original: Bool, for address: String) {
        let images = senderPref(for: address)?.loadImages ?? false
        setSenderPref(ViewChoice(original: original, loadImages: images), for: address)
    }

    /// What the reader should open a thread as, given who sent it. nil = no
    /// opinion, use the global default.
    func seedChoice(threadID: String, senderAddress: String?) -> ViewChoice? {
        if let remembered = session[threadID] { return remembered }
        if let sender = senderAddress, let pref = senderPref(for: sender) { return pref }
        return nil
    }

    private static func key(_ address: String) -> String {
        address.lowercased().trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Persistence

    private func save() {
        StoreWriter.shared.write(senderPrefs, to: storeURL)   // off main, in order (#21)
    }

    // main-actor I/O: launch-only read of a small store, ordered behind pending writes.
    private func load() {
        guard let data = StoreWriter.shared.readSynchronously(storeURL),
              let stored = try? JSONDecoder().decode([String: ViewChoice].self, from: data) else { return }
        senderPrefs = stored
    }
}
