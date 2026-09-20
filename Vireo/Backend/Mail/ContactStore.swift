import Foundation
import SwiftUI

/// The harvested contact list + macOS Contacts enrichment, extracted from
/// AppState (decomposition cut #8): the daily whole-index scan, the per-sync
/// incremental top-up, the warm-start cache, autocomplete matching, contact
/// cards, and the derived-trust rebuild that feeds the spam allowlist.
///
/// Views observe the store (`.environmentObject(state.contactStore)`) — a
/// contact merge re-renders autocomplete surfaces, not every AppState observer.
@MainActor
final class ContactStore: ObservableObject {

    /// Autocomplete's source: the MERGE of the three below, deduped by address
    /// (0.0.81). Never assigned directly — call `republish()`.
    @Published private(set) var contacts: [Contact] = []

    /// Correspondents found in your mail (emailed = seenCount 100). The scans
    /// and the warm-start cache own this one exclusively.
    private var harvested: [Contact] = []
    /// People in the macOS address book. Read-only here; refreshed from
    /// `SystemContacts.allPeople()` whenever access is granted.
    private var addressBook: [Contact] = []
    /// People you added yourself — the only source Vireo owns (ContactBookStore).
    private(set) var userCreated: [ContactBookStore.Person] = []

    private let book = ContactBookStore()

    /// Recompute the published list from the three sources. Merging by lowercased
    /// address means someone in your address book who also writes to you is ONE
    /// row carrying both their real name and their correspondence rank.
    private func republish() {
        var byAddress: [String: Contact] = [:]
        for contact in harvested + addressBook + userCreated.map(ContactBookStore.asContact) {
            let key = contact.address.lowercased()
            byAddress[key] = byAddress[key].map { $0.merged(with: contact) } ?? contact
        }
        contacts = byAddress.values.sorted { $0.rank > $1.rank }
    }

    /// Re-read the macOS address book. Silent no-op without access — the
    /// permission prompt belongs to an explicit user action, never to a scan.
    func refreshAddressBook() async {
        let people = await systemContacts.allPeople()
        let now = Date()
        addressBook = people.map {
            Contact(address: $0.address, name: $0.name, seenCount: 0,
                    lastSeen: now, source: .addressBook)
        }
        republish()
    }

    // MARK: - Vireo's own contacts

    func loadUserCreated() {
        userCreated = book.load()
        republish()
    }

    /// Add or edit one of Vireo's own contacts. Returns false when the address
    /// isn't a deliverable shape — the caller shows that, rather than writing a
    /// person nothing can be sent to.
    @discardableResult
    func saveContact(name: String?, address: String) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        guard EmailAddress.isValidShape(trimmed) else { return false }
        let clean = name?.trimmingCharacters(in: .whitespaces)
        let person = ContactBookStore.Person(address: trimmed,
                                             name: (clean?.isEmpty ?? true) ? nil : clean,
                                             added: Date())
        userCreated = book.upsert(person, into: userCreated)
        book.save(userCreated)
        republish()
        return true
    }

    func deleteContact(address: String) {
        userCreated = book.removing(address, from: userCreated)
        book.save(userCreated)
        republish()
    }

    /// Whether an address is one of Vireo's own (the only kind it can edit).
    func isUserCreated(_ address: String) -> Bool {
        let key = address.lowercased()
        return userCreated.contains { $0.id == key }
    }

    /// macOS Contacts enrichment for contact cards. Lazy: only touched (and only
    /// prompts for access) when a card is actually opened.
    let systemContacts = SystemContacts()

    struct Hooks {
        var accounts: @MainActor () -> [Account]
        /// The list-footer "Updating contacts…" indicator.
        var backgroundWork: @MainActor (String?) -> Void
        /// Derived trust changed → rebuild the classifier snapshot.
        var rebuildSpamFilter: @MainActor () -> Void
    }

    private let notmuch: NotmuchClient
    private let senderRules: SenderRuleStore
    private let hooks: Hooks

    init(notmuch: NotmuchClient, senderRules: SenderRuleStore, hooks: Hooks) {
        self.notmuch = notmuch
        self.senderRules = senderRules
        self.hooks = hooks
    }

    /// Last session's computed contact list, published instantly at launch. The
    /// live recompute below scans the whole index with `notmuch address` (~50s on
    /// a 90k-message mailbox) — without a warm start, sender autocomplete is
    /// silently dead for the first minute of every launch.
    private var contactsCacheURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("contacts-cache.json")
    }

    /// How often the WHOLE-index contact scan may run. Two `notmuch address`
    /// passes over a big index cost ~50s at half a core each — running them
    /// after every 5-minute sync (the old behavior) kept the index hot
    /// permanently and made every click contend ("everything is laggy").
    /// Contacts barely change: the full pass is a daily affair, and each sync
    /// tops up incrementally from a date-scoped scan (~66ms).
    private static let fullScanInterval: TimeInterval = 24 * 3600
    private static let fullScanAtKey = "contactsFullScanAt"
    private static let watermarkKey = "contactsScanWatermark"

    func load() {
        Task {
            // Warm start from cache first (guarded so a refresh never clobbers
            // a fresher in-memory list with stale disk data).
            if harvested.isEmpty,
               let data = try? Data(contentsOf: contactsCacheURL),
               let cached = try? JSONDecoder().decode([Contact].self, from: data),
               !cached.isEmpty {
                harvested = cached
            }
            // The other two sources cost nothing to prime and make autocomplete
            // useful before any scan finishes.
            loadUserCreated()
            await refreshAddressBook()
            // The derived trust set must prime even when no scan runs — the
            // screener and spam filter wait on it. Reconstructable from the
            // cache: emailed correspondents persist as seenCount >= 100.
            await rebuildDerivedTrust()
            let lastFull = UserDefaults.standard.object(forKey: Self.fullScanAtKey) as? Date
            if harvested.isEmpty || lastFull == nil
                || Date().timeIntervalSince(lastFull!) >= Self.fullScanInterval {
                await fullScan()
            } else {
                await incrementalScan()
            }
        }
    }

    /// Post-sync top-up: fold in correspondents from mail newer than the last
    /// scan. Milliseconds, not the old whole-index minute.
    func refreshAfterSync() {
        Task {
            let lastFull = UserDefaults.standard.object(forKey: Self.fullScanAtKey) as? Date
            if lastFull == nil || Date().timeIntervalSince(lastFull!) >= Self.fullScanInterval {
                await fullScan()
            } else {
                await incrementalScan()
            }
        }
    }

    /// People you've actually written to (recipients of mail from your accounts)
    /// float to the top of autocomplete, above one-off senders / newsletters.
    private var sentQuery: NotmuchQuery { .anyOf(hooks.accounts().map { .from($0.address) }) }

    /// Neither scan may run against an unprimed account list: with no
    /// accounts, `sentQuery` compiles empty and the harvest can't tell "mail
    /// you sent" from anything — the 2026-08-03 poisoning ran exactly this
    /// race at launch and marked ~20k strangers as correspondents. Skipping
    /// does NOT stamp the scan watermark, so `refreshAfterSync` retries as
    /// soon as accounts are loaded.
    private var canScan: Bool {
        if hooks.accounts().isEmpty {
            DebugLog.log("contacts: scan skipped — accounts not loaded yet (retries next sync)")
            return false
        }
        return true
    }

    private func fullScan() async {
        guard canScan else { return }
        hooks.backgroundWork("Updating contacts…")
        defer { hooks.backgroundWork(nil) }
        // lane: .background — a whole-store `notmuch address` pass takes tens of
        // seconds; on the interactive lane it kept the gate busy and parked every
        // background read (the list reload's sent-dates query included), leaving
        // freshly-launched lists without summaries/badges for the whole pass.
        async let emailedRaw = (try? await notmuch.recipients(of: sentQuery, lane: .background)) ?? []
        async let allRaw = (try? await notmuch.addresses(lane: .background)) ?? []
        let emailed = Set((await emailedRaw).map { $0.address.lowercased() })
        var seen = Set<String>()
        var out: [Contact] = []
        for a in await allRaw where !a.address.isEmpty {
            let key = a.address.lowercased()
            guard seen.insert(key).inserted else { continue }
            out.append(Contact(address: a.address, name: a.name,
                               seenCount: emailed.contains(key) ? 100 : 1, lastSeen: Date()))
        }
        guard !out.isEmpty else { return }   // scan failure must not wipe the warm cache
        harvested = out
        republish()
        try? JSONEncoder().encode(out).write(to: contactsCacheURL)
        UserDefaults.standard.set(Date(), forKey: Self.fullScanAtKey)
        UserDefaults.standard.set(Date(), forKey: Self.watermarkKey)
        await rebuildDerivedTrust()
    }

    private func incrementalScan() async {
        guard canScan else { return }
        let watermark = UserDefaults.standard.object(forKey: Self.watermarkKey) as? Date
            ?? Date(timeIntervalSinceNow: -7 * 24 * 3600)
        // Overlap an hour so clock skew / mid-sync arrivals can't slip through;
        // the merge dedups.
        let since = watermark.addingTimeInterval(-3600)
        let dateTerm = NotmuchQuery.freeText("date:@\(Int(since.timeIntervalSince1970))..")
        async let emailedRaw = (try? await notmuch.recipients(of: sentQuery.and(dateTerm), lane: .background)) ?? []
        async let foundRaw = (try? await notmuch.addresses(dateTerm, lane: .background)) ?? []
        let emailed = Set((await emailedRaw).map { $0.address.lowercased() })
        let found = await foundRaw
        UserDefaults.standard.set(Date(), forKey: Self.watermarkKey)
        guard !found.isEmpty || !emailed.isEmpty else { return }
        let merged = AppState.mergedContacts(existing: harvested, found: found, emailed: emailed)
        guard merged != harvested else { return }   // resights only — nothing to publish
        harvested = merged
        republish()
        try? JSONEncoder().encode(merged).write(to: contactsCacheURL)
        await rebuildDerivedTrust()
    }

    /// Trust everyone you've written to + everyone in your macOS address book —
    /// the people you'd never want auto-spammed. Derived (not persisted);
    /// recomputed from the contact list, so a cache warm-start primes it too.
    private func rebuildDerivedTrust() async {
        let emailed = Set(harvested.filter { $0.seenCount >= 100 }.map { $0.address.lowercased() })
        let book = await systemContacts.allEmails()
        senderRules.setDerived(emailed.union(book))
        hooks.rebuildSpamFilter()
    }

    func match(_ query: String, limit: Int = 6) -> [Contact] {
        ContactMatcher(contacts: contacts).match(query, limit: limit)
    }

    /// Merge our harvested baseline (always present) with macOS Contacts details
    /// (when the person is in the address book and access is granted).
    func details(for address: EmailAddress) async -> ContactDetails {
        let addr = address.address
        // The MERGED row, so a card opens with the name you typed into Vireo's
        // own book if that's the best one we have. Named `known` rather than
        // `harvested` since 0.0.81 — the instance property of that name is one
        // of the three sources behind this, and shadowing it here read as a bug.
        let known = contacts.first { $0.address.lowercased() == addr.lowercased() }
        var details = ContactDetails(
            address: addr,
            displayName: address.name ?? known?.name ?? addr,
            organization: nil,
            phones: [],
            emails: [addr],
            imageData: nil,
            messageCount: known?.seenCount,
            lastSeen: known?.lastSeen,
            systemIdentifier: nil)

        if let sys = await systemContacts.contact(for: addr) {
            if let n = sys.fullName { details.displayName = n }
            details.organization = sys.organization
            details.phones = sys.phones.filter { !$0.number.isEmpty }
            details.imageData = sys.imageData
            details.systemIdentifier = sys.identifier
            // Primary address first, then any others from the card, de-duped.
            var seen = Set([addr.lowercased()])
            for e in sys.emails where seen.insert(e.lowercased()).inserted { details.emails.append(e) }
        }
        return details
    }
}

/// In-memory fuzzy matcher for the To: field. Operates on the (small) loaded
/// contact set — sub-millisecond, no DB round-trip per keystroke.
/// (Relocated from ContactsIndexer.swift when the dead indexer was deleted —
/// its lane-less whole-store `addresses()` scan was the launch-stall footgun.)
struct ContactMatcher {
    let contacts: [Contact]   // pre-sorted by rank

    /// Subsequence fuzzy match against name + address, rank-weighted.
    func match(_ needle: String, limit: Int = 8) -> [Contact] {
        guard !needle.isEmpty else { return Array(contacts.prefix(limit)) }
        let q = needle.lowercased()
        return contacts
            .filter { Self.fuzzy(q, in: $0.address.lowercased())
                   || Self.fuzzy(q, in: ($0.name ?? "").lowercased()) }
            .prefix(limit)
            .map { $0 }
    }

    /// True if `needle` chars appear in order within `haystack`.
    private static func fuzzy(_ needle: String, in haystack: String) -> Bool {
        var i = needle.startIndex
        for c in haystack where i < needle.endIndex && c == needle[i] {
            i = needle.index(after: i)
        }
        return i == needle.endIndex
    }
}
