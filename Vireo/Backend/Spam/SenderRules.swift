import Foundation

/// One user ruling about a sender: their mail is always ham or always spam.
/// Created by marking a message Spam / Not Spam (or by hand in Settings);
/// replayed deterministically BEFORE bogofilter or the LLM ever see the mail.
struct SenderRule: Codable, Equatable {
    var isSpam: Bool
    /// Why (the user's note when correcting the assistant, if any).
    var reason: String?
    var date: Date
}

/// Sender rules — the user's per-address ham/spam decisions (0.0.39 spam
/// learning). This is the deterministic guarantee the learned filters can't
/// give: a ruled address short-circuits the whole pipeline to a *definitive*
/// verdict before bogofilter or the LLM get a vote, so a known-good sender (a
/// spouse, say) can't be re-flagged — and a known-bad one never costs another
/// model call. Grew out of (and absorbed) the ham-only trusted-senders
/// allowlist; the old `{trusted, blocked}` store shape migrates on load.
///
/// Persisted:
///   • `rules` — address → ham/spam + reason + date (marking Spam / Not Spam,
///     or adding in Settings). Small and durable; latest ruling per address wins.
///   • `blocked` — addresses the user explicitly removed, so they OVERRIDE the
///     derived sources below (e.g. drop a contact you no longer want auto-trusted).
/// Plus a runtime-only `derived` set (people you've emailed + your macOS
/// Contacts), recomputed each launch rather than stored — it's large and
/// perfectly reproducible.
@MainActor
final class SenderRuleStore: ObservableObject {
    @Published private(set) var rules: [String: SenderRule] = [:]   // lowercased address → ruling
    @Published private(set) var blocked: Set<String> = []           // explicit removals, persisted
    private var derived: Set<String> = []                           // contacts + sent, runtime only

    private let storeURL: URL
    nonisolated static var defaultURL: URL { BundledTools.supportDirectory.appendingPathComponent("trusted-senders.json") }

    /// `url` is injectable so tests can use a throwaway file instead of the shared
    /// app-support store.
    init(url: URL = SenderRuleStore.defaultURL) {
        storeURL = url
        load()
    }

    /// The user's ruling for an address, if any (case-insensitive).
    func rule(for address: String) -> SenderRule? {
        rules[address.lowercased().trimmingCharacters(in: .whitespaces)]
    }

    /// Every trusted (ham) address: explicit ham rules ∪ derived, minus explicit
    /// removals — and minus spam rulings, which beat derived trust (a contact
    /// you marked spam must not sneak back in through the allowlist snapshot).
    var all: Set<String> {
        let ham = Set(rules.filter { !$0.value.isSpam }.keys)
        return ham.union(derived).subtracting(blocked).subtracting(allSpam)
    }

    /// Every spam-ruled address. Feeds the blocklist classifier snapshot.
    var allSpam: Set<String> { Set(rules.filter { $0.value.isSpam }.keys) }

    /// Whether `address` is currently trusted — i.e. ham (case-insensitive).
    /// A spam ruling beats every derived source. O(1), cheap per row / message.
    func contains(_ address: String) -> Bool {
        let a = address.lowercased()
        if let rule = rules[a] { return !rule.isSpam }
        if blocked.contains(a) { return false }
        return derived.contains(a)
    }

    /// The user's explicit rulings, newest first — the editable list in Settings
    /// (the derived contacts/sent set is implicit and not listed).
    var explicit: [(address: String, rule: SenderRule)] {
        rules.map { ($0.key, $0.value) }.sorted {
            $0.1.date == $1.1.date ? $0.0 < $1.0 : $0.1.date > $1.1.date
        }
    }

    /// Addresses with explicit HAM rulings, sorted — the legacy trusted list shape.
    var explicitHam: [String] { rules.filter { !$0.value.isSpam }.keys.sorted() }

    /// Vouch for an address (from "Not Spam" or Settings): a ham ruling.
    /// Replaces any spam ruling and clears any prior block.
    func trust(_ address: String, reason: String? = nil) {
        setRule(address, isSpam: false, reason: reason)
    }

    /// Rule an address spam (from "Mark Spam"): its mail files as spam before
    /// any classifier — including the model — is consulted.
    func markSpam(_ address: String, reason: String? = nil) {
        setRule(address, isSpam: true, reason: reason)
    }

    private func setRule(_ address: String, isSpam: Bool, reason: String?) {
        let a = normalized(address)
        guard !a.isEmpty else { return }
        let why = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rule = SenderRule(isSpam: isSpam,
                              reason: (why?.isEmpty ?? true) ? rules[a]?.reason : why,
                              date: Date())
        var changed = blocked.remove(a) != nil
        if rules[a]?.isSpam != rule.isSpam || rules[a]?.reason != rule.reason {
            rules[a] = rule
            changed = true
        }
        if changed { save() }
    }

    /// Remove a ruling. If the address would fall back to a derived source
    /// (contacts / sent), record an explicit block so removing a ham ruling
    /// stays effective across relaunches.
    func removeRule(_ address: String) {
        let a = normalized(address)
        var changed = rules.removeValue(forKey: a) != nil
        if derived.contains(a), blocked.insert(a).inserted { changed = true }
        if changed { save() }
    }

    /// Legacy name for removing a ham ruling (Settings, tests).
    func untrust(_ address: String) { removeRule(address) }

    private func normalized(_ address: String) -> String {
        address.lowercased().trimmingCharacters(in: .whitespaces)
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

    // MARK: - Persistence (only the explicit rules; derived is rebuilt each launch)

    private struct Stored: Codable {
        var rules: [String: SenderRule]
        var blocked: [String]
    }
    /// The pre-0.0.39 shape: ham-only trusted addresses.
    private struct LegacyStored: Codable { var trusted: [String]; var blocked: [String] }

    private func save() {
        StoreWriter.shared.write(Stored(rules: rules, blocked: blocked.sorted()), to: storeURL)   // off main (#21)
    }

    // main-actor I/O: launch-only read of a small store, ordered behind pending writes.
    private func load() {
        guard let data = StoreWriter.shared.readSynchronously(storeURL) else { return }
        if let s = try? JSONDecoder().decode(Stored.self, from: data) {
            rules = s.rules
            blocked = Set(s.blocked)
        } else if let legacy = try? JSONDecoder().decode(LegacyStored.self, from: data) {
            // One-time migration: every trusted address becomes a ham ruling.
            for address in legacy.trusted {
                rules[address] = SenderRule(isSpam: false, reason: nil, date: Date())
            }
            blocked = Set(legacy.blocked)
            save()
        }
    }
}

/// Pulls the bare address out of a message file's `From:` header, lowercased — the
/// single place "who sent this file" is decided, shared by the allowlist classifier
/// and AppState's "Not Spam" listener. Header-only read; no body, no full parse.
enum MailSender {
    /// The sender address for the message at maildir path `file`, or nil.
    static func address(file: String) -> String? {
        // Bounded read — the From header is always near the top; never pull the whole file.
        guard let head = MaildirMessage.headData(atPath: file, limit: 16 * 1024) else { return nil }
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

    /// The domain of an address (`a@b.example` → `b.example`), or nil.
    static func domain(of address: String) -> String? {
        guard let at = address.lastIndex(of: "@"), at < address.index(before: address.endIndex) else { return nil }
        return String(address[address.index(after: at)...]).lowercased()
    }
}
