import Foundation

/// ContactStore's heavy lifting, off the main actor (#20).
///
/// The store is `@MainActor` because views observe `contacts`. Everything that
/// produces that list — the three-source merge + rank sort (~230 ms at 30k),
/// the whole-store harvest, the incremental merge and its "did anything
/// change" diff, the derived-trust set — is pure work over value types, so it
/// lives here as `nonisolated static` functions and runs on a detached task.
/// The store keeps only the final assignments on main (DESIGN.md "Pure logic
/// is `nonisolated static`"; ARCHITECTURE-REVIEW §2.5).
enum ContactIndexBuilder {

    /// Run pure contact work off the main actor. `.utility`: nothing waits on
    /// a contact merge interactively (the To: field matches the list it has).
    static func offMain<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .utility, operation: work).value
    }

    /// The published list: the three sources merged by lowercased address,
    /// rank-sorted. Someone in your address book who also writes to you is ONE
    /// row carrying both their real name and their correspondence rank.
    nonisolated static func merged(harvested: [Contact], addressBook: [Contact],
                                   userCreated: [ContactBookStore.Person]) -> [Contact] {
        var byAddress: [String: Contact] = [:]
        byAddress.reserveCapacity(harvested.count + addressBook.count + userCreated.count)
        for contact in harvested + addressBook + userCreated.map(ContactBookStore.asContact) {
            let key = contact.address.lowercased()
            byAddress[key] = byAddress[key].map { $0.merged(with: contact) } ?? contact
        }
        return byAddress.values.sorted(by: Contact.outranks)
    }

    /// The incremental top-up's new harvest, or nil when the pass only
    /// re-sighted people already known (the common steady-state pass — no
    /// publish, no cache write).
    nonisolated static func toppedUp(_ existing: [Contact], found: [EmailAddress],
                                     emailed: [EmailAddress], now: Date = Date()) -> [Contact]? {
        let emailedKeys = Set(emailed.map { $0.address.lowercased() })
        let merged = AppState.mergedContacts(existing: existing, found: found,
                                             emailed: emailedKeys, now: now)
        return merged == existing ? nil : merged
    }

    /// Everyone you've written to (seenCount >= 100), lowercased — the
    /// harvested half of derived trust.
    nonisolated static func emailedAddresses(_ harvested: [Contact]) -> Set<String> {
        Set(harvested.lazy.filter(\.isCorrespondent).map { $0.address.lowercased() })
    }
}

/// The warm-start cache's one writer (#20): JSON-encodes and writes
/// `contacts-cache.json` (~2.3 MB at 30k) on a private SERIAL queue, so the
/// encode and the write never touch the main thread and saves land in the
/// order they were made — a later save can never be overwritten by an
/// earlier one still in flight. Reads go through the same queue, so a launch
/// read never sees a half-written file from this process.
final class ContactCacheWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "vireo.contacts-cache", qos: .utility)
    /// Save sequence, touched only on `queue`: belt and braces on top of the
    /// queue's FIFO order.
    private var lastWritten = 0
    private var issued = 0
    private let issueLock = NSLock()

    /// Queue a save of `contacts` to `url`. Returns at once; saves land in
    /// call order. `await flush()` to know it is on disk.
    func save(_ contacts: [Contact], to url: URL) {
        issueLock.lock()
        issued += 1
        let sequence = issued
        issueLock.unlock()
        queue.async {
            guard sequence > self.lastWritten else { return }
            self.lastWritten = sequence
            guard let data = try? JSONEncoder().encode(contacts) else {
                DebugLog.warn("contacts: cache encode failed")
                return
            }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                DebugLog.warn("contacts: cache write failed — \(error.localizedDescription)")
            }
        }
    }

    /// Read + decode the cache off main. nil when absent or unreadable.
    func load(from url: URL) async -> [Contact]? {
        await withCheckedContinuation { done in
            queue.async {
                guard let data = try? Data(contentsOf: url),
                      let cached = try? JSONDecoder().decode([Contact].self, from: data) else {
                    done.resume(returning: nil)
                    return
                }
                done.resume(returning: cached)
            }
        }
    }

    /// Resolves once every save queued before the call has landed.
    func flush() async {
        await withCheckedContinuation { done in queue.async { done.resume() } }
    }
}
