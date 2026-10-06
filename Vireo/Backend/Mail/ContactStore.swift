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

    /// Correspondents found in your mail (emailed = seenCount ≥ 100). The scans
    /// and the warm-start cache own this one exclusively.
    private var harvested: [Contact] = []
    /// People in the macOS address book. Read-only here; refreshed from
    /// `SystemContacts.allPeople()` whenever access is granted.
    private var addressBook: [Contact] = []
    /// People you added yourself — the only source Vireo owns (ContactBookStore).
    private(set) var userCreated: [ContactBookStore.Person] = []

    private let book = ContactBookStore()

    /// Bumped by every `republish()`; only the newest one may publish (#20).
    /// The merge runs off main, so two republishes can finish out of order —
    /// without this, an older merge landing last would overwrite a newer list
    /// (a contact you just deleted coming back).
    private var publishGeneration = 0
    /// The serial cache writer: encode + write off main, saves in order.
    let cacheWriter = ContactCacheWriter()
    /// The scan in flight (or last run). Scans chain on it so two never
    /// interleave — the second one sees the first's committed harvest and
    /// stamps (launch's full scan + the first sync's top-up used to run two
    /// whole-store passes side by side).
    private var scanChain: Task<Void, Never>?

    /// Recompute the published list from the three sources (#20: merge + sort
    /// off main; only the final assignment, equality-guarded, runs here).
    /// Internal (not private) so the perf suite can time it in isolation.
    func republish() async {
        let signpost = Signposts.begin("contacts republish")
        defer { Signposts.end(signpost) }
        publishGeneration += 1
        let generation = publishGeneration
        let (harvested, addressBook, userCreated, current) = (harvested, addressBook, userCreated, contacts)
        let merged: [Contact]? = await ContactIndexBuilder.offMain {
            let out = ContactIndexBuilder.merged(harvested: harvested, addressBook: addressBook,
                                                 userCreated: userCreated)
            return out == current ? nil : out
        }
        // A newer republish started while this one merged: it owns the publish.
        guard generation == publishGeneration, let merged else { return }
        contacts = merged
    }

    /// Fire-and-forget republish for the synchronous edit paths.
    private func scheduleRepublish() {
        Task { await republish() }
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
        await republish()
    }

    // MARK: - Vireo's own contacts

    func loadUserCreated() {
        userCreated = book.load()
        scheduleRepublish()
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
        scheduleRepublish()
        return true
    }

    func deleteContact(address: String) {
        userCreated = book.removing(address, from: userCreated)
        book.save(userCreated)
        scheduleRepublish()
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

    private let notmuch: any NotmuchIndexing
    private let senderRules: SenderRuleStore
    private let hooks: Hooks

    init(notmuch: any NotmuchIndexing, senderRules: SenderRuleStore, hooks: Hooks) {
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
    /// Bumped when the harvest changes WHAT it stores, so an upgrade
    /// re-harvests at once instead of serving the old cache for up to a day.
    /// 2 (0.0.86): names survive bare-address sightings; emailed contacts
    /// carry how often you write to them.
    static let harvestVersion = 2
    private static let harvestVersionKey = "contactsHarvestVersion"

    /// Whether the whole-index scan should run now rather than the top-up.
    nonisolated static func isFullScanDue(lastFull: Date?, harvestedVersion: Int,
                                          now: Date = Date()) -> Bool {
        guard let lastFull, harvestedVersion == harvestVersion else { return true }
        return now.timeIntervalSince(lastFull) >= fullScanInterval
    }

    private var isFullScanDue: Bool {
        Self.isFullScanDue(lastFull: AppDefaults.store.object(forKey: Self.fullScanAtKey) as? Date,
                           harvestedVersion: AppDefaults.store.integer(forKey: Self.harvestVersionKey))
    }

    func load() {
        Task { await enqueueScan { await self.launchPass() } }
    }

    /// Launch: warm start, the two cheap sources, derived trust, then the
    /// scan. Runs as the first link of the scan chain, so no post-sync top-up
    /// can merge onto an empty harvest while the cache is still being read.
    private func launchPass() async {
        // Warm start from cache first (guarded so a refresh never clobbers
        // a fresher in-memory list with stale disk data). Read + decode of
        // the ~2.3 MB file run on the cache writer's queue, off main.
        if harvested.isEmpty,
           let cached = await cacheWriter.load(from: contactsCacheURL),
           harvested.isEmpty, !cached.isEmpty {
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
        if harvested.isEmpty || isFullScanDue {
            await fullScan()
        } else {
            await incrementalScan()
        }
    }

    /// Post-sync top-up: fold in correspondents from mail newer than the last
    /// scan. Milliseconds, not the old whole-index minute.
    func refreshAfterSync() {
        Task { await scanAfterSync() }
    }

    /// The awaitable body of `refreshAfterSync` — the full scan when it is
    /// due, else the incremental top-up. Production stays fire-and-forget;
    /// tests and the perf suite await this to observe the pass end to end.
    func scanAfterSync() async {
        await enqueueScan {
            // Decided when the scan STARTS, so a pass queued behind a full
            // scan sees its stamp and tops up instead of repeating it.
            if self.isFullScanDue {
                await self.fullScan()
            } else {
                await self.incrementalScan()
            }
        }
    }

    /// Run `body` after every scan already queued or running (see `scanChain`).
    private func enqueueScan(_ body: @escaping @MainActor () async -> Void) async {
        let prior = scanChain
        let task = Task {
            await prior?.value
            await body()
        }
        scanChain = task
        await task.value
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
        async let timesEmailed = (try? await notmuch.recipientCounts(of: sentQuery, lane: .background)) ?? [:]
        async let allRaw = (try? await notmuch.addresses(.anyOf([]), lane: .background)) ?? []
        let all = await allRaw, emailedCounts = await timesEmailed
        let out = await ContactIndexBuilder.offMain { Self.harvest(all, timesEmailed: emailedCounts) }
        guard !out.isEmpty else { return }   // scan failure must not wipe the warm cache
        harvested = out
        cacheWriter.save(out, to: contactsCacheURL)   // queued now: FIFO with every later save
        await republish()
        await cacheWriter.flush()                     // the scan ends with its cache on disk
        AppDefaults.store.set(Date(), forKey: Self.fullScanAtKey)
        AppDefaults.store.set(Date(), forKey: Self.watermarkKey)
        AppDefaults.store.set(Self.harvestVersion, forKey: Self.harvestVersionKey)
        await rebuildDerivedTrust()
    }

    /// One contact per address from a whole-store `notmuch address` pass.
    /// Pure seam for tests.
    ///
    /// notmuch reports every distinct name/address PAIRING, newest mail first
    /// — "Pete Morrow <p@x>" and a bare "p@x" are two rows. Keeping the first
    /// row's name let a bare sighting in recent mail erase the person's name,
    /// and a contact with no name can't be found by typing it (2026-10-04:
    /// 617 contacts cached nameless though the mail knew their names). The
    /// first REAL name for an address wins instead.
    nonisolated static func harvest(_ all: [EmailAddress], timesEmailed: [String: Int],
                                    now: Date = Date()) -> [Contact] {
        var index: [String: Int] = [:]
        var out: [Contact] = []
        for a in all where !a.address.isEmpty {
            let key = a.address.lowercased()
            if let i = index[key] {
                if !Contact.isRealName(out[i].name, for: key), Contact.isRealName(a.name, for: key) {
                    out[i].name = a.name
                }
                continue
            }
            index[key] = out.count
            // 100 is the "you have emailed them" line derived trust reads
            // (rebuildDerivedTrust); how OFTEN rides above it, so the Pete you
            // write to weekly leads the Pete you wrote to once. Every
            // correspondent used to tie at exactly 100.
            out.append(Contact(address: a.address, name: a.name,
                               seenCount: timesEmailed[key].map { 100 + $0 } ?? 1, lastSeen: now))
        }
        return out
    }

    private func incrementalScan() async {
        guard canScan else { return }
        let watermark = AppDefaults.store.object(forKey: Self.watermarkKey) as? Date
            ?? Date(timeIntervalSinceNow: -7 * 24 * 3600)
        // Overlap an hour so clock skew / mid-sync arrivals can't slip through;
        // the merge dedups.
        let since = watermark.addingTimeInterval(-3600)
        let dateTerm = NotmuchQuery.freeText("date:@\(Int(since.timeIntervalSince1970))..")
        async let emailedRaw = (try? await notmuch.recipients(of: sentQuery.and(dateTerm), lane: .background)) ?? []
        async let foundRaw = (try? await notmuch.addresses(dateTerm, lane: .background)) ?? []
        let emailed = await emailedRaw
        let found = await foundRaw
        AppDefaults.store.set(Date(), forKey: Self.watermarkKey)
        guard !found.isEmpty || !emailed.isEmpty else { return }
        // Merge + diff off main. Scans are chained (`chainScan`), so nothing
        // else writes `harvested` while this one is out — the base is current.
        let base = harvested
        let topped = await ContactIndexBuilder.offMain {
            ContactIndexBuilder.toppedUp(base, found: found, emailed: emailed)
        }
        guard let merged = topped else { return }   // resights only — nothing to publish
        harvested = merged
        cacheWriter.save(merged, to: contactsCacheURL)
        await republish()
        await cacheWriter.flush()
        await rebuildDerivedTrust()
    }

    /// Trust everyone you've written to + everyone in your macOS address book —
    /// the people you'd never want auto-spammed. Derived (not persisted);
    /// recomputed from the contact list, so a cache warm-start primes it too.
    private func rebuildDerivedTrust() async {
        let harvested = harvested
        let emailed = await ContactIndexBuilder.offMain { ContactIndexBuilder.emailedAddresses(harvested) }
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

    /// How much mail you and `address` share — the contact card's count line.
    /// Opened by a click, so the interactive lane is right; the card asks for
    /// this separately from `details(for:)` and shows the line when it lands.
    func correspondence(with address: String) async -> ContactCorrespondence? {
        await Self.correspondence(with: address, notmuch: notmuch, lane: .interactive)
    }

    /// Seam for tests (a scratch notmuch store). nil when the address can't be
    /// queried or notmuch fails — the card then omits the line rather than
    /// guess.
    nonisolated static func correspondence(with address: String, notmuch: any NotmuchIndexing,
                                           lane: NotmuchClient.Lane) async -> ContactCorrespondence? {
        guard let query = correspondenceQuery(for: address) else { return nil }
        // Snoozed mail is still mail you share. The search's thread timestamp
        // is the newest MATCHED message, not a later reply from someone else.
        async let count = notmuch.count(query, output: .messages, includeSnoozed: true, lane: lane)
        async let newest = notmuch.search(query, limit: 1, offset: nil, sort: .newestFirst,
                                          includeSnoozed: true, lane: lane)
        do {
            return ContactCorrespondence(count: try await count, lastMessage: try await newest.first?.date)
        } catch {
            DebugLog.log("contacts: correspondence count failed: \(error)")
            return nil
        }
    }

    /// `from:"a" or to:"a"` — notmuch's `to:` covers To, Cc and Bcc. Quoted so
    /// an address with Xapian-significant characters stays one term.
    nonisolated static func correspondenceQuery(for address: String) -> NotmuchQuery? {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        guard EmailAddress.isValidShape(trimmed) else { return nil }
        let quoted = "\"" + trimmed.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        return .anyOf([.freeText("from:\(quoted)"), .freeText("to:\(quoted)")])
    }
}

/// In-memory fuzzy matcher for the To: field. Operates on the (small) loaded
/// contact set — sub-millisecond, no DB round-trip per keystroke.
/// (Relocated from ContactsIndexer.swift when the dead indexer was deleted —
/// its lane-less whole-store `addresses()` scan was the launch-stall footgun.)
struct ContactMatcher {
    let contacts: [Contact]   // pre-sorted by rank

    /// How well a contact answers the typed text, best first. Quality orders
    /// the suggestions BEFORE rank does: the subsequence rule alone accepts
    /// "pete" for anyone whose name or address holds p…e…t…e in order — 968
    /// people in a real 20k book, with the Pete you write to at #176 of the
    /// six shown (2026-10-04).
    enum Quality: Int, Comparable {
        /// Every typed word starts a word of the name or mailbox, and at
        /// least one IS that word ("pete" → Pete Morrow, before Peter Holm).
        case exactWord
        /// Every typed word starts a word of the name or mailbox.
        case wordPrefix
        /// The text appears as one run in the name or address — where a
        /// domain match lands, so "co" doesn't level every .com with Connor.
        case substring
        /// The letters appear in order, anywhere (the original fuzzy rule).
        case subsequence

        static func < (a: Quality, b: Quality) -> Bool { a.rawValue < b.rawValue }
    }

    /// Quality first, then rank (the incoming order).
    ///
    /// Runs per keystroke over the whole book on the main thread, so the
    /// scans below are plain loops over contiguous bytes — the first cut used
    /// slices and `elementsEqual` and measured 15× the old matcher.
    func match(_ needle: String, limit: Int = 8) -> [Contact] {
        let query = Array(needle.lowercased().trimmingCharacters(in: .whitespaces).utf8)
        guard !query.isEmpty else { return Array(contacts.prefix(limit)) }
        let words = Self.wordRanges(in: query)
        var hits: [(tier: Int, order: Int)] = []
        query.withUnsafeBufferPointer { q in
            for (order, contact) in contacts.enumerated() {
                let name = Array((contact.name ?? "").lowercased().utf8)
                let address = Array(contact.address.lowercased().utf8)
                let quality = name.withUnsafeBufferPointer { n in
                    address.withUnsafeBufferPointer { a in
                        Self.quality(of: q, words: words, name: n, address: a)
                    }
                }
                if let quality {
                    hits.append((Self.tier(quality, isCorrespondent: contact.isCorrespondent), order))
                }
            }
        }
        return hits
            .sorted { ($0.tier, $0.order) < ($1.tier, $1.order) }
            .prefix(limit)
            .map { contacts[$0.order] }
    }

    /// Where a hit sorts. Among word matches the people you write to come
    /// first, and a whole word only breaks ties inside each group: "pete"
    /// offers the Petes you email before the Peters you email, but "pet"
    /// never lifts a vet clinic you have not written to over either.
    private static func tier(_ quality: Quality, isCorrespondent: Bool) -> Int {
        switch quality {
        case .exactWord:   return isCorrespondent ? 0 : 2
        case .wordPrefix:  return isCorrespondent ? 1 : 3
        case .substring:   return 4
        case .subsequence: return 5
        }
    }

    private typealias Bytes = UnsafeBufferPointer<UInt8>

    private static func quality(of query: Bytes, words: [Range<Int>],
                                name: Bytes, address: Bytes) -> Quality? {
        var mailboxEnd = 0
        while mailboxEnd < address.count && address[mailboxEnd] != UInt8(ascii: "@") { mailboxEnd += 1 }
        var isExact = false
        var everyWordStartsOne = !words.isEmpty
        for word in words {
            let hit = max(wordHit(query, word, in: name, upTo: name.count),
                          wordHit(query, word, in: address, upTo: mailboxEnd))
            if hit == 0 { everyWordStartsOne = false; break }
            if hit == 2 { isExact = true }
        }
        if everyWordStartsOne { return isExact ? .exactWord : .wordPrefix }
        if contains(query, in: name) || contains(query, in: address) { return .substring }
        if inOrder(query, in: name) || inOrder(query, in: address) { return .subsequence }
        return nil
    }

    /// Letters, digits, and anything non-ASCII (an accented letter continues a word).
    private static func isWordByte(_ b: UInt8) -> Bool {
        (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || b >= 128
    }

    /// The typed words, as ranges of the query's bytes.
    private static func wordRanges(in query: [UInt8]) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var start: Int?
        for (i, b) in query.enumerated() {
            if isWordByte(b) { start = start ?? i }
            else if let s = start { out.append(s..<i); start = nil }
        }
        if let s = start { out.append(s..<query.count) }
        return out
    }

    /// Does the typed word start a word of `haystack[..<end]`? 0 no, 1 it
    /// starts one, 2 it IS one.
    private static func wordHit(_ query: Bytes, _ word: Range<Int>, in haystack: Bytes, upTo end: Int) -> Int {
        let n = word.count
        guard n > 0, end >= n else { return 0 }
        let first = query[word.lowerBound]
        var best = 0
        var start = 0
        while start <= end - n {
            if haystack[start] == first, start == 0 || !isWordByte(haystack[start - 1]) {
                var j = 1
                while j < n && haystack[start + j] == query[word.lowerBound + j] { j += 1 }
                if j == n {
                    if start + n == end || !isWordByte(haystack[start + n]) { return 2 }
                    best = 1
                }
            }
            start += 1
        }
        return best
    }

    private static func contains(_ needle: Bytes, in haystack: Bytes) -> Bool {
        let n = needle.count
        guard haystack.count >= n else { return false }
        var start = 0
        while start <= haystack.count - n {
            var j = 0
            while j < n && haystack[start + j] == needle[j] { j += 1 }
            if j == n { return true }
            start += 1
        }
        return false
    }

    /// True if `needle` bytes appear in order within `haystack`.
    private static func inOrder(_ needle: Bytes, in haystack: Bytes) -> Bool {
        var i = 0
        var h = 0
        while h < haystack.count && i < needle.count {
            if haystack[h] == needle[i] { i += 1 }
            h += 1
        }
        return i == needle.count
    }
}
