import Foundation

/// The `KeychainStore` the test bundle runs against, so no test can read, write
/// or delete a real credential in the developer's login keychain.
///
/// Lives in the APP target (it used to live in the test target) because the
/// XCTest host needs one before any test code is loaded: `VireoLauncher`
/// installs it as the test host's process-wide keychain
/// (`TestHostIsolation`), ahead of the `AppState` the host builds. The shipping
/// app never constructs one — `TestHostIsolation` is inert outside a test host.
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
