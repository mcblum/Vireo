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

    /// Harvested correspondents (emailed = rank 100), autocomplete's source.
    @Published private(set) var contacts: [Contact] = []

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
            if contacts.isEmpty,
               let data = try? Data(contentsOf: contactsCacheURL),
               let cached = try? JSONDecoder().decode([Contact].self, from: data),
               !cached.isEmpty {
                contacts = cached
            }
            // The derived trust set must prime even when no scan runs — the
            // screener and spam filter wait on it. Reconstructable from the
            // cache: emailed correspondents persist as seenCount >= 100.
            await rebuildDerivedTrust()
            let lastFull = UserDefaults.standard.object(forKey: Self.fullScanAtKey) as? Date
            if contacts.isEmpty || lastFull == nil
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
        contacts = out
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
        let merged = AppState.mergedContacts(existing: contacts, found: found, emailed: emailed)
        guard merged != contacts else { return }   // resights only — nothing to publish
        contacts = merged
        try? JSONEncoder().encode(merged).write(to: contactsCacheURL)
        await rebuildDerivedTrust()
    }

    /// Trust everyone you've written to + everyone in your macOS address book —
    /// the people you'd never want auto-spammed. Derived (not persisted);
    /// recomputed from the contact list, so a cache warm-start primes it too.
    private func rebuildDerivedTrust() async {
        let emailed = Set(contacts.filter { $0.seenCount >= 100 }.map { $0.address.lowercased() })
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
        let harvested = contacts.first { $0.address.lowercased() == addr.lowercased() }
        var details = ContactDetails(
            address: addr,
            displayName: address.name ?? harvested?.name ?? addr,
            organization: nil,
            phones: [],
            emails: [addr],
            imageData: nil,
            messageCount: harvested?.seenCount,
            lastSeen: harvested?.lastSeen,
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
