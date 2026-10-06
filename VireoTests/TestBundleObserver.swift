import XCTest
@testable import Vireo

/// Bundle-wide test isolation, applied to every test without touching any of
/// them.
///
/// Registered as the test bundle's `NSPrincipalClass` (see `project.yml` →
/// `INFOPLIST_KEY_NSPrincipalClass`), so XCTest instantiates it once when the
/// bundle loads and it observes every test in the suite. That structure is the
/// point: there are 236 test files and no shared base class, so anything
/// opt-in would be forgotten by the next new test — which is precisely how the
/// ui-smoke suite rotted for 55 releases.
///
/// It sets three things per test, and each matters for a mail client whose
/// test host is the real app running on a developer's own machine:
///
/// 1. **`AppDefaults.store`** — the defaults domain is the one piece of state no
///    path override can relocate (CFPreferences resolves it through `cfprefsd`
///    from the user record, not from the environment or `$HOME`). Before this,
///    any test building a real `AppState` wrote into the developer's OWN Vireo
///    preferences. `MbsyncRunner` documents a real instance: a transient mbsync
///    failure in one test run "learned" `fixture: [Archive, Drafts]` into the
///    real defaults, and every later run silently skipped those folders.
///
/// 2. **`Keychain.storeOverride`** — an in-memory credential store. The real
///    wrapper talks straight to the login keychain with the app's production
///    service name (`"Vireo"`), and the suite already reaches it, so a test
///    written with a realistic address could delete a real mail credential.
///    `SecItemDelete` of a missing item succeeds silently, so that failure would
///    surface much later as an account that just stops authenticating.
///
/// 3. **`BundledTools.supportDirectoryOverride`** (plus the maildir root) — a
///    default scratch profile for the ~180 of 233 test files that never set one.
///    Without it those tests read the developer's real `config.json` (real
///    accounts, real servers) and `DebugLog` writes their real
///    `~/Library/Logs/Vireo/vireo.log`, which carries subject lines and sender
///    names. Tests that set their own override in `setUpWithError` still win —
///    XCTest runs `testCaseWillStart` before `setUp`.
///
/// Everything is restored in `testCaseDidFinish`, so nothing leaks between
/// tests either — restored to the host process's OWN scratch profile, which
/// `VireoLauncher` installs before the host builds its AppState
/// (`TestHostIsolation`, app target). The observer only isolates tests from
/// each other; the launcher is what keeps the whole process off real data.
@objc(TestBundleObserver)
final class TestBundleObserver: NSObject, XCTestObservation {

    /// ONE suite for the whole bundle (and the host's own profile), cleared
    /// before each test.
    ///
    /// Deliberately not a fresh suite per test: that leaves one plist per test
    /// behind in ~/Library/Preferences — `removeSuite(named:)` only unregisters
    /// the suite from the search list and `removePersistentDomain` empties the
    /// values without deleting the file, so a single run littered 160 of them.
    /// Clearing one domain gives the same isolation with one file.
    private static let suiteName = TestHostIsolation.defaultsSuiteName

    private var scratchRoot: URL?

    override init() {
        super.init()
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    func testCaseWillStart(_ testCase: XCTestCase) {
        if let store = TestHostIsolation.isolatedDefaults() {   // emptied: no bleed between tests
            AppDefaults.store = store
        }
        // (A nil store was logged loudly by the helper: better to run than to
        // abort the suite, but it is exactly what this isolation prevents.)

        Keychain.storeOverride = InMemoryKeychain()

        let root = TestHostIsolation.scratchDirectory(prefix: "vireo-test")
        scratchRoot = root
        BundledTools.supportDirectoryOverride = root
        MbsyncConfig.maildirRootOverride = root.appendingPathComponent("Mail", isDirectory: true).path
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        // Store saves land on a background queue since #21: let this test's
        // writes reach ITS scratch profile before the overrides are reset —
        // otherwise a late write (or its failure log line) could land in the
        // next test's profile.
        StoreWriter.shared.drainSynchronously()
        // Back to the PROCESS's own state — which in the test host is its
        // scratch profile (TestHostIsolation), never the developer's real
        // defaults, keychain, support directory or maildir. Anything still in
        // flight after this resolves there.
        AppDefaults.reset()
        Keychain.storeOverride = nil
        UserDefaults(suiteName: Self.suiteName)?.removePersistentDomain(forName: Self.suiteName)
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        if let scratchRoot { try? FileManager.default.removeItem(at: scratchRoot) }
        scratchRoot = nil
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        // Best effort: cfprefsd may rewrite an EMPTY plist after this, so one
        // 42-byte `…tests.isolated.plist` can survive in ~/Library/Preferences.
        // It holds no data, and one empty file beats the 160 the per-test-suite
        // design left behind.
        UserDefaults.standard.removePersistentDomain(forName: Self.suiteName)
        UserDefaults.standard.removeSuite(named: Self.suiteName)
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(Self.suiteName).plist")
        try? FileManager.default.removeItem(at: plist)
    }
}
