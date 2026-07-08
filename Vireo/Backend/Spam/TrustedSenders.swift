import Foundation

/// The set of senders the user trusts — mail from them is NEVER spam, full stop.
/// This is the deterministic guarantee the learned filters can't give: a trusted
/// address short-circuits the whole pipeline to a *definitive* ham BEFORE bogofilter
/// or the LLM ever see it, so a known-good sender (a spouse, say) can't be re-flagged,
/// and trusted mail never even costs a model call.
///
/// Two persisted sets:
///   • `trusted` — addresses the user vouched for (marking "Not Spam", or adding in
///     Settings). Small and durable.
///   • `blocked` — addresses the user explicitly removed, so they OVERRIDE the
///     derived sources below (e.g. drop a contact you no longer want auto-trusted).
/// Plus a runtime-only `derived` set (people you've emailed + your macOS Contacts),
/// recomputed each launch rather than stored — it's large and perfectly reproducible.
@MainActor
final class TrustedSenderStore: ObservableObject {
    @Published private(set) var trusted: Set<String> = []   // explicit, persisted (lowercased)
    @Published private(set) var blocked: Set<String> = []   // explicit removals, persisted
    private var derived: Set<String> = []                   // contacts + sent, runtime only

    private let storeURL: URL
    nonisolated static var defaultURL: URL { BundledTools.supportDirectory.appendingPathComponent("trusted-senders.json") }

    /// `url` is injectable so tests can use a throwaway file instead of the shared
    /// app-support store.
    init(url: URL = TrustedSenderStore.defaultURL) {
        storeURL = url
        load()
    }

    /// Every trusted address: explicit ∪ derived, minus the user's explicit removals.
    var all: Set<String> { trusted.union(derived).subtracting(blocked) }

    /// Whether `address` is currently trusted (case-insensitive). O(1) — avoids
    /// building the `all` union, so it's cheap to call per row / per message.
    func contains(_ address: String) -> Bool {
        let a = address.lowercased()
        if blocked.contains(a) { return false }
        return trusted.contains(a) || derived.contains(a)
    }

    /// Addresses the user added by hand or via "Not Spam" — the editable list shown
    /// in Settings (the derived contacts/sent set is implicit and not listed).
    var explicit: [String] { trusted.sorted() }

    /// Vouch for an address (from "Not Spam" or Settings). Clears any prior block.
    func trust(_ address: String) {
        let a = address.lowercased().trimmingCharacters(in: .whitespaces)
        guard !a.isEmpty else { return }
        var changed = blocked.remove(a) != nil
        if trusted.insert(a).inserted { changed = true }
        if changed { save() }
    }

    /// Stop trusting an address. If it only came from a derived source (contacts /
    /// sent), record an explicit block so it stays untrusted across relaunches.
    func untrust(_ address: String) {
        let a = address.lowercased().trimmingCharacters(in: .whitespaces)
        var changed = trusted.remove(a) != nil
        if derived.contains(a), blocked.insert(a).inserted { changed = true }
        if changed { save() }
    }

    /// The derived set has been computed at least once this launch — consumers
    /// that snapshot `all` (the sender screening's `known` pass) wait for this,
    /// or they'd tag the whole mailbox "stranger" against an empty set.
    private(set) var derivedPrimed = false

    /// Replace the runtime-derived set (people you've emailed + your macOS Contacts).
    /// Not persisted — recomputed on launch and after each sync.
    func setDerived(_ addresses: Set<String>) {
        derivedPrimed = true
        let lowered = Set(addresses.map { $0.lowercased() })
        guard lowered != derived else { return }
        derived = lowered
        objectWillChange.send()   // `all` changed even though no @Published did
    }

    // MARK: - Persistence (only the explicit sets; derived is rebuilt each launch)

    private struct Stored: Codable { var trusted: [String]; var blocked: [String] }

    private func save() {
        let s = Stored(trusted: trusted.sorted(), blocked: blocked.sorted())
        try? JSONEncoder().encode(s).write(to: storeURL)
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let s = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        trusted = Set(s.trusted)
        blocked = Set(s.blocked)
    }
}

/// Pulls the bare address out of a message file's `From:` header, lowercased — the
/// single place "who sent this file" is decided, shared by the allowlist classifier
/// and AppState's "Not Spam" listener. Header-only read; no body, no full parse.
enum MailSender {
    /// The sender address for the message at maildir path `file`, or nil.
    static func address(file: String) -> String? {
        guard let data = FileManager.default.contents(atPath: file) else { return nil }
        let head = data.prefix(16 * 1024)   // the From header is always near the top
        guard let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) else { return nil }
        var headers: [String] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : String(raw)
            if line.isEmpty { break }   // blank line ends the header block
            if let c = line.first, (c == " " || c == "\t"), !headers.isEmpty {
                headers[headers.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)   // folded continuation
            } else {
                headers.append(line)
            }
        }
        for h in headers where h.count >= 5 && h.prefix(5).lowercased() == "from:" {
            return extractAddress(String(h.dropFirst(5)).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    /// `"Name <a@b>"` or bare `"a@b"` → `"a@b"` lowercased; nil if no address.
    static func extractAddress(_ from: String) -> String? {
        if let lt = from.firstIndex(of: "<"), let gt = from[from.index(after: lt)...].firstIndex(of: ">") {
            let a = String(from[from.index(after: lt)..<gt]).lowercased().trimmingCharacters(in: .whitespaces)
            return a.isEmpty ? nil : a
        }
        return from.split(whereSeparator: { $0 == " " || $0 == "\t" })
            .first(where: { $0.contains("@") }).map { String($0).lowercased() }
    }
}
