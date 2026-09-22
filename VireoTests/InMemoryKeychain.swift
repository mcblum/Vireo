import Foundation
@testable import Vireo

/// The `KeychainStore` the test bundle runs against, so no test can read, write
/// or delete a real credential in the developer's login keychain.
///
/// Lives in the TEST target on purpose — the shipping app has no use for it, and
/// the seam it plugs into (`Keychain.storeOverride`) is nil in production.
///
/// Locked rather than plain: the app touches the keychain from background work
/// (sync, OAuth refresh), so even with serial tests a store reached from more
/// than one queue must not tear.
final class InMemoryKeychain: KeychainStore, @unchecked Sendable {

    private struct Key: Hashable {
        let account: String
        let service: String
    }

    private var items: [Key: String] = [:]
    private let lock = NSLock()

    func set(_ secret: String, account: String, service: String) throws {
        lock.lock(); defer { lock.unlock() }
        items[Key(account: account, service: service)] = secret
    }

    func get(account: String, service: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return items[Key(account: account, service: service)]
    }

    func delete(account: String, service: String) {
        lock.lock(); defer { lock.unlock() }
        items.removeValue(forKey: Key(account: account, service: service))
    }

    /// Everything stored so far — for tests that want to assert a credential was
    /// written without going near the real keychain.
    var storedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return items.count
    }
}
