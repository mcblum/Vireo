import XCTest
import Security
import Contacts
@testable import Vireo

/// Proves, from INSIDE the running test host, that the process can't reach the
/// developer's real data — not just the tests, the host app itself.
///
/// The hole this guards (2026-10-06): the host built its own `AppState` from
/// the developer's real config before `TestBundleObserver` installed any seam —
/// it published their 20,647-contact cache and ran `notmuch address` over their
/// real notmuch store. `VireoLauncher` now installs a scratch profile first
/// (`TestHostIsolation`), and every seam falls back to it when a test's own
/// override is nil.
@MainActor
final class TestHostIsolationTests: XCTestCase {

    // MARK: - Decision table

    func test_mode_onlyATestHostWithoutADataDirGetsAScratchProfile() {
        XCTAssertEqual(TestHostIsolation.mode(isTestHost: false, environment: [:]), .none)
        XCTAssertEqual(TestHostIsolation.mode(isTestHost: false, environment: ["VIREO_DATA_DIR": "/tmp/x"]),
                       .none, "the shipping app with VIREO_DATA_DIR is a QA profile, not a test host")
        XCTAssertEqual(TestHostIsolation.mode(isTestHost: true, environment: [:]), .scratchProfile)
        XCTAssertEqual(TestHostIsolation.mode(isTestHost: true, environment: ["VIREO_DATA_DIR": ""]),
                       .scratchProfile, "an empty VIREO_DATA_DIR relocates nothing")
        // The ui-smoke harness: its relaunch tests need ONE data dir across launches.
        XCTAssertEqual(TestHostIsolation.mode(isTestHost: true, environment: ["VIREO_DATA_DIR": "/tmp/ui"]),
                       .environmentDataDir)
    }

    // MARK: - The live host

    /// The launcher installed the floor in THIS process, under the temp dir.
    func test_hostProcess_installedAScratchProfile_underTheTempDir() throws {
        let profile = try hostProfile()
        XCTAssertTrue(profile.root.standardizedFileURL.path
                        .hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path),
                      "host profile \(profile.root.path) is not under the temp dir")
        XCTAssertFalse(profile.root.path.hasPrefix(Self.realSupportDirectory.path))
        XCTAssertTrue(profile.keychain is InMemoryKeychain)
        XCTAssertFalse(profile.defaults === UserDefaults.standard)
    }

    /// With NO per-test override in force — what the host's own AppState sees,
    /// and what a test sees after its `tearDown` cleared the seams — every path
    /// resolves into the host profile, never to the developer's real one.
    func test_withNoPerTestOverride_everySeamResolvesToTheHostProfile() throws {
        let profile = try hostProfile()
        try withoutPerTestOverrides {
            let root = profile.root.standardizedFileURL.path
            func assertInProfile(_ url: URL, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
                XCTAssertTrue(url.standardizedFileURL.path.hasPrefix(root),
                              "\(what) resolved to \(url.path), outside the host profile", file: file, line: line)
            }
            XCTAssertEqual(BundledTools.supportDirectory.standardizedFileURL.path, root)
            assertInProfile(ConfigFile.url, "config.json")
            assertInProfile(BundledTools.notmuchConfig, "the notmuch config")
            assertInProfile(BundledTools.mbsyncrc, "the mbsyncrc")
            assertInProfile(DebugLog.url, "the log")
            XCTAssertEqual(MbsyncConfig.maildirRoot, profile.maildirRoot)

            XCTAssertNotEqual(MbsyncConfig.maildirRoot, NSHomeDirectory() + "/Mail")
            XCTAssertNotEqual(DebugLog.url.standardizedFileURL, Self.realLog.standardizedFileURL)
            XCTAssertNotEqual(BundledTools.notmuchConfig.standardizedFileURL,
                              Self.realSupportDirectory.appendingPathComponent("notmuch-config").standardizedFileURL)

            // Keychain: served from the host's in-memory store, never the login keychain.
            let account = "testhost-probe-\(UUID().uuidString)@example.invalid"
            try Keychain.set("probe", account: account, service: "Vireo")
            defer { Keychain.delete(account: account, service: "Vireo") }
            XCTAssertEqual(try profile.keychain.get(account: account, service: "Vireo"), "probe")
            XCTAssertEqual(Self.realKeychainStatus(account: account, service: "Vireo"), errSecItemNotFound,
                           "a credential written with no override landed in the REAL login keychain")

            // Defaults: the teardown reset lands on the host suite, not the real domain.
            AppDefaults.reset()
            XCTAssertTrue(AppDefaults.store === profile.defaults)
            XCTAssertFalse(AppDefaults.store === UserDefaults.standard)
        }
    }

    /// The host's OWN AppState — built by `VireoApp` at launch, before any test
    /// code loaded — came up on the empty scratch profile.
    func test_hostAppState_loadedTheEmptyScratchProfile() async throws {
        _ = try hostProfile()
        let host = try await hostAppState()
        XCTAssertTrue(host.accounts.isEmpty, "the host AppState loaded \(host.accounts.count) real account(s)")
        XCTAssertTrue(host.servers.isEmpty)
        XCTAssertTrue(host.contactStore.contacts.isEmpty,
                      "the host AppState published \(host.contactStore.contacts.count) contact(s)")
        XCTAssertFalse(host.mcpServer.isRunning)
    }

    /// The host is the real, signed app and inherits its Contacts grant; the
    /// address book must read as denied so no AppState in the run enumerates it.
    func test_addressBook_isUnreachable() async throws {
        _ = try hostProfile()
        let contacts = SystemContacts()
        XCTAssertEqual(contacts.authorization, .denied)
        let people = await contacts.allPeople()
        XCTAssertTrue(people.isEmpty)
        let emails = await contacts.allEmails()
        XCTAssertTrue(emails.isEmpty)
    }

    // MARK: - Source scan

    /// Raw roots that resolve to the developer's real home/support/library
    /// directories. Code that names one bypasses every seam above.
    private static let rawRoots = [
        "NSHomeDirectory()", "homeDirectoryForCurrentUser", ".applicationSupportDirectory",
        ".libraryDirectory", ".cachesDirectory", "NSSearchPathForDirectoriesInDomains",
    ]

    /// Files allowed to name a raw root, by path suffix, each with its reason.
    private static let allowedRawRoots = [
        // The seams themselves: each resolves override → VIREO_DATA_DIR →
        // TestHostIsolation → the real location.
        "Vireo/Backend/BundledTools.swift",
        "Vireo/Backend/Sync/MbsyncConfig.swift",
        "Vireo/App/DebugLog.swift",
        // Proton Bridge's OWN certificate (not Vireo data), read only for an
        // account on a Bridge server — a scratch profile has none.
        "Vireo/Models/MailServer.swift",
    ]

    func test_appCodeNamesRealHomePathsOnlyInsideTheSeams() throws {
        let appDir = Self.repoRoot.appendingPathComponent("Vireo", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: appDir.path),
                          "source tree not present next to the test bundle — nothing to scan")
        var offenders: [String] = []
        for file in Self.swiftFiles(under: appDir) {
            let rel = file.path.replacingOccurrences(of: Self.repoRoot.path + "/", with: "")
            if Self.allowedRawRoots.contains(where: { rel.hasSuffix($0) }) { continue }
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), Self.rawRoots.contains(where: trimmed.contains) else { continue }
                offenders.append("\(rel):\(i + 1): \(trimmed)")
            }
        }
        XCTAssertTrue(offenders.isEmpty, """
            \(offenders.count) raw home/support path(s) outside the seams. Resolve app data \
            through `BundledTools.supportDirectory` / `MbsyncConfig.maildirRoot` / `DebugLog.url` \
            — a raw root reaches the DEVELOPER'S real files from inside the test host, whatever \
            the seams are set to. If a use is genuinely not app data, add it to \
            `allowedRawRoots` with a reason.

            \(offenders.joined(separator: "\n"))
            """)
    }

    // MARK: - Helpers

    private func hostProfile() throws -> TestHostIsolation.Profile {
        try XCTSkipIf(!(ProcessInfo.processInfo.environment["VIREO_DATA_DIR"] ?? "").isEmpty,
                      "this run relocates app data with VIREO_DATA_DIR — no scratch profile to check")
        return try XCTUnwrap(TestHostIsolation.profile,
                             "the launcher installed no scratch profile — the host AppState is on REAL data")
    }

    /// Run `body` with the observer's per-test overrides cleared, as after a
    /// test's `tearDown` — then put them back.
    private func withoutPerTestOverrides(_ body: () throws -> Void) rethrows {
        let support = BundledTools.supportDirectoryOverride
        let maildir = MbsyncConfig.maildirRootOverride
        let keychain = Keychain.storeOverride
        let defaults = AppDefaults.store
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        Keychain.storeOverride = nil
        defer {
            BundledTools.supportDirectoryOverride = support
            MbsyncConfig.maildirRootOverride = maildir
            Keychain.storeOverride = keychain
            AppDefaults.store = defaults
        }
        try body()
    }

    /// The host's AppState reaches `NotificationDelegate.state` when its window
    /// appears. A condition wait, not a guess; the window is part of launch, so
    /// this normally returns at once.
    private func hostAppState(timeout: Duration = .seconds(30)) async throws -> AppState {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while NotificationDelegate.state == nil, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let state = NotificationDelegate.state else {
            throw XCTSkip("the host window never appeared, so its AppState is unreachable from a test")
        }
        return state
    }

    private static func realKeychainStatus(account: String, service: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item)
    }

    private static var realSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Vireo", isDirectory: true)
    }

    private static var realLog: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Vireo/vireo.log")
    }

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func swiftFiles(under dir: URL) -> [URL] {
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]) else { return [] }
        return e.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }
}
