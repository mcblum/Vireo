import Foundation
import Security

/// Somewhere credentials can be read from and written to. The real one is the
/// login keychain; the test bundle swaps in an in-memory stand-in.
protocol KeychainStore: AnyObject {
    func set(_ secret: String, account: String, service: String) throws
    func get(account: String, service: String) throws -> String?
    func delete(account: String, service: String)
}

/// Thin wrapper over the macOS Keychain. Credentials (app passwords / OAuth
/// tokens) live here only — never in config files or UserDefaults.
///
/// The service names match what mbsync's PassCmd reads, e.g. "mbsync-work".
enum Keychain {

    /// Test seam, mirroring `AppDefaults.store` and
    /// `BundledTools.supportDirectoryOverride`: when set, every call below is
    /// served from it and the real login keychain is never touched.
    ///
    /// This type had no isolation of any kind, and the suite already reached
    /// it: `DeleteAccountVaultPurgeTests` performs a real `SecItemDelete` with
    /// service `"Vireo"` — the app's actual production service name. That is
    /// harmless only because its fixture address happens not to match a real
    /// account. A test written with a realistic address would delete or
    /// overwrite the developer's own mail credential, and nothing would report
    /// it: `SecItemDelete` of a missing item succeeds silently, so the failure
    /// mode is a mail account that simply stops authenticating later.
    ///
    /// `TestBundleObserver` installs a fresh in-memory store for every test,
    /// and the XCTest host process falls back to its own in-memory store
    /// (`TestHostIsolation`) whenever this is nil — so neither a test nor the
    /// host's AppState can reach the login keychain.
    nonisolated(unsafe) static var storeOverride: KeychainStore?

    /// The store calls are served from instead of the login keychain, if any.
    private static var isolatedStore: KeychainStore? {
        storeOverride ?? TestHostIsolation.profile?.keychain
    }

    static func set(_ secret: String, account: String, service: String) throws {
        if let storeOverride = isolatedStore {
            try storeOverride.set(secret, account: account, service: service)
            return
        }
        let data = Data(secret.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    static func get(account: String, service: String) throws -> String? {
        if let storeOverride = isolatedStore {
            return try storeOverride.get(account: account, service: service)
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw KeychainError.status(status)
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func delete(account: String, service: String) {
        if let storeOverride = isolatedStore {
            storeOverride.delete(account: account, service: service)
            return
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
        ]
        SecItemDelete(query as CFDictionary)
    }

    enum KeychainError: Error { case status(OSStatus) }
}
