import XCTest
@testable import Vireo

/// Keeps test isolation from rotting back.
///
/// The defaults domain is the one piece of app state no override can relocate
/// (CFPreferences resolves it through `cfprefsd` from the user record, not from
/// the environment), so `AppDefaults.store` is the only seam there is. A single
/// `UserDefaults.standard` reintroduced anywhere in the app puts that key back
/// in the developer's real preferences, silently — exactly the class of drift
/// that let the ui-smoke suite rot for 55 releases. A grep in CI is cheap; a
/// human remembering is not.
final class DefaultsIsolationTests: XCTestCase {

    /// Files allowed to name `UserDefaults.standard`, by path suffix, each with
    /// the reason it genuinely cannot go through the seam.
    private static let allowed = [
        // IS the seam.
        "Vireo/App/AppDefaults.swift",
        // Sparkle reads SU* keys from the host bundle's own `.standard`, so
        // registering them anywhere else would simply not reach it. Safe to
        // exempt: `register(defaults:)` writes the VOLATILE registration
        // domain, which is never persisted, so it cannot pollute a real plist.
        "Vireo/App/Updater.swift",
        // Removes the isolated suite FROM the real domain.
        "VireoTests/TestBundleObserver.swift",
        // Asserts writes are ABSENT from the real domain.
        "VireoTests/DefaultsIsolationTests.swift",
        // Asserts the test host's own store is NOT the real domain.
        "VireoTests/TestHostIsolationTests.swift",
    ]

    /// Scanned directories. The TEST target is included deliberately: a test
    /// that reads or writes `UserDefaults.standard` is the same leak as one in
    /// the app, and it also silently stops working now that the app reads the
    /// seam — six tests failed exactly that way when the seam landed, because
    /// they set a pref in the real domain the app no longer reads.
    private static let scanned = ["Vireo", "VireoTests"]

    func test_appNeverTouchesUserDefaultsStandardDirectly() throws {
        let roots = Self.scanned.map { Self.repoRoot.appendingPathComponent($0, isDirectory: true) }
        try XCTSkipUnless(roots.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
                          "source tree not present next to the test bundle — nothing to scan")

        var offenders: [String] = []
        for file in roots.flatMap(Self.swiftFiles(under:)) {
            let rel = file.path.replacingOccurrences(of: Self.repoRoot.path + "/", with: "")
            if Self.allowed.contains(where: { rel.hasSuffix($0) }) { continue }
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                // Prose is fine — several comments explain this very hazard and
                // must survive, notably MbsyncRunner's account of a test run
                // that "learned" exclusions into the developer's real defaults.
                guard !trimmed.hasPrefix("//"), trimmed.contains("UserDefaults.standard") else { continue }
                offenders.append("\(rel):\(i + 1): \(trimmed)")
            }
        }

        XCTAssertTrue(offenders.isEmpty, """
            \(offenders.count) direct use(s) of UserDefaults.standard in the app target. \
            Use `AppDefaults.store` instead — otherwise this key is written into the \
            DEVELOPER'S real Vireo preferences whenever the suite runs, because no test \
            seam can relocate the defaults domain. If a use is genuinely legitimate, add \
            it to `DefaultsIsolationTests.allowed` with a reason.

            \(offenders.joined(separator: "\n"))
            """)
    }

    // MARK: - The isolation actually holding at runtime

    /// Proves the seam is live, not merely present.
    ///
    /// Deliberately an in-process assertion rather than a before/after diff of
    /// the real plist: on a developer's Mac the real Vireo is usually RUNNING
    /// and rewrites its own defaults every sync, so an external diff measures
    /// the app, not the tests. (That confounded the first attempt at verifying
    /// this: `inboxAdoptDate`, `contactsScanWatermark` and a window frame all
    /// moved during a test run and none of it was the tests.)
    func test_defaultsWritesDoNotReachTheRealDomain() throws {
        XCTAssertNotEqual(AppDefaults.store, UserDefaults.standard,
                          "TestBundleObserver did not swap the store — is NSPrincipalClass still "
                          + "set in project.yml?")

        let key = "isolationProbe-\(UUID().uuidString)"
        AppDefaults.store.set("written-by-the-test-suite", forKey: key)

        XCTAssertNil(UserDefaults.standard.object(forKey: key),
                     "a write through AppDefaults.store landed in the REAL defaults domain")
    }

    /// The scratch profile the observer installs for every test, so the ~180
    /// files that never set their own override cannot read the developer's real
    /// config.json or write their real ~/Library/Logs/Vireo/vireo.log.
    func test_scratchProfileIsInstalledForEveryTest() throws {
        let support = try XCTUnwrap(BundledTools.supportDirectoryOverride,
                                    "no scratch support dir — the observer did not run")
        let real = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Vireo", isDirectory: true)
        XCTAssertNotEqual(support.standardizedFileURL, real.standardizedFileURL)

        // And the log follows it, rather than the developer's real one.
        XCTAssertTrue(DebugLog.url.path.hasPrefix(support.path),
                      "DebugLog resolved to \(DebugLog.url.path), outside the test profile")
    }

    // MARK: - Helpers

    /// The repo root, derived from this file's compile-time path
    /// (`<root>/VireoTests/DefaultsIsolationTests.swift`).
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // VireoTests/
            .deletingLastPathComponent()   // repo root
    }

    private static func swiftFiles(under dir: URL) -> [URL] {
        guard let e = FileManager.default.enumerator(at: dir,
                                                     includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]) else { return [] }
        return e.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }
}
