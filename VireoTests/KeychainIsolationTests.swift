import XCTest
import Security
@testable import Vireo

/// Keeps credentials out of the test suite's reach.
///
/// Two ways this can regress, so two tests: the seam stops being installed, or
/// some new code reaches past `Keychain` to `SecItem*` directly — which would
/// hit the real login keychain no matter what the seam is set to.
final class KeychainIsolationTests: XCTestCase {

    /// Only the wrapper may call the Security framework directly.
    private static let allowed = ["Vireo/Backend/Keychain/Keychain.swift"]

    private static let secItemCalls = [
        "SecItemAdd", "SecItemCopyMatching", "SecItemDelete", "SecItemUpdate",
    ]

    func test_onlyTheKeychainWrapperCallsSecItemDirectly() throws {
        let appDir = Self.repoRoot.appendingPathComponent("Vireo", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: appDir.path),
                          "source tree not present next to the test bundle — nothing to scan")

        var offenders: [String] = []
        for file in Self.swiftFiles(under: appDir) {
            let rel = file.path.replacingOccurrences(of: Self.repoRoot.path + "/", with: "")
            if Self.allowed.contains(where: { rel.hasSuffix($0) }) { continue }
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"),
                      Self.secItemCalls.contains(where: trimmed.contains) else { continue }
                offenders.append("\(rel):\(i + 1): \(trimmed)")
            }
        }

        XCTAssertTrue(offenders.isEmpty, """
            \(offenders.count) direct Security-framework call(s) outside the Keychain wrapper. \
            Route them through `Keychain`, which the test bundle can redirect — a raw SecItem \
            call reaches the DEVELOPER'S real login keychain even under test, and a delete of \
            a missing item succeeds silently, so the damage surfaces later as a mail account \
            that stops authenticating.

            \(offenders.joined(separator: "\n"))
            """)
    }

    /// The seam is actually installed while tests run, and round-trips.
    func test_credentialsNeverReachTheRealKeychain() throws {
        XCTAssertNotNil(Keychain.storeOverride,
                        "no in-memory keychain installed — did TestBundleObserver stop running?")

        // Use the app's REAL production service name on purpose: that is what a
        // careless test would use, and it is what must not reach the login
        // keychain. The address is deliberately unroutable.
        let account = "isolation-probe-\(UUID().uuidString)@example.invalid"
        try Keychain.set("hunter2", account: account, service: "Vireo")

        XCTAssertEqual(try Keychain.get(account: account, service: "Vireo"), "hunter2",
                       "the in-memory store did not round-trip")

        // And nothing of the sort exists in the real keychain.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: "Vireo",
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &item), errSecItemNotFound,
                       "a credential written under test landed in the REAL login keychain")
    }

    // MARK: - Helpers

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func swiftFiles(under dir: URL) -> [URL] {
        guard let e = FileManager.default.enumerator(at: dir,
                                                     includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]) else { return [] }
        return e.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }
}
