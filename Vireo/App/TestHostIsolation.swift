import Foundation

/// The XCTest host's scratch profile: where a test-host process keeps its
/// config, maildir, notmuch store, contacts cache, log, defaults and
/// credentials — so nothing in that process can reach the developer's real ones.
///
/// Why this lives in the APP and runs from `VireoLauncher.main`: the unit suite
/// runs INSIDE the real app binary, and the host builds its own `AppState`
/// before the test bundle (and `TestBundleObserver`'s per-test seams) is even
/// loaded. Before this, that host AppState read the developer's REAL
/// `config.json`, published their contacts cache (20,647 contacts during a perf
/// run, 2026-10-06), ran `notmuch address` against their real notmuch store,
/// read their macOS address book, wrote their real defaults (the window frame,
/// `lastSeenWhatsNewVersion` — which a newer dev build moves forward for the
/// installed app too) and appended to their real `~/Library/Logs/Vireo/vireo.log`.
///
/// It is a process FLOOR, not just a launch-time override: every seam falls
/// back to this profile when its per-test override is nil —
/// `BundledTools.supportDirectory`, `MbsyncConfig.maildirRoot`, `DebugLog.url`,
/// `Keychain` and `AppDefaults.reset()`. That matters because 62 test files
/// set the overrides back to nil in `tearDown`, and work still in flight (a
/// debounced draft save, a store write, the host AppState's own tasks) used to
/// resolve against the real directories in that gap.
///
/// Precedence everywhere: per-test override → `VIREO_DATA_DIR` → this floor →
/// the real location. The floor is only installed when `VIREO_DATA_DIR` is
/// unset, so the two never compete: the ui-smoke harness launches the app as a
/// test host WITH `VIREO_DATA_DIR` (its relaunch tests need the same data dir
/// across launches), and that path is left exactly as it was.
enum TestHostIsolation {

    /// What a launch does about isolation. Pure; `TestHostIsolationTests` pins it.
    enum Mode: Equatable {
        /// Not a test host — the shipping app. Nothing is installed.
        case none
        /// A test host whose environment already relocates all app data
        /// (`VIREO_DATA_DIR` — the ui-smoke harness). Honoured as is.
        case environmentDataDir
        /// A test host with nothing relocated (`xcodebuild test`): install a
        /// fresh scratch profile before anything reads app state.
        case scratchProfile
    }

    struct Profile {
        let root: URL
        let defaults: UserDefaults
        let keychain: KeychainStore
        var maildirRoot: String { root.appendingPathComponent("Mail", isDirectory: true).path }
    }

    /// ONE defaults suite for the host profile and every test (the observer
    /// clears it before each test): a fresh suite per use leaves one plist per
    /// use in ~/Library/Preferences, and `removeSuite` never deletes them.
    static let defaultsSuiteName = "io.nationalmachine.vireo.tests.isolated"

    /// The installed floor; nil in the shipping app and in a `VIREO_DATA_DIR`
    /// test host. Written once, by the launcher, before any other thread exists.
    nonisolated(unsafe) private(set) static var profile: Profile?

    static var isActive: Bool { profile != nil }

    static func mode(isTestHost: Bool, environment: [String: String]) -> Mode {
        guard isTestHost else { return .none }
        if let dir = environment["VIREO_DATA_DIR"], !dir.isEmpty { return .environmentDataDir }
        return .scratchProfile
    }

    /// Called first thing in `VireoLauncher.main` — before the single-instance
    /// lock (which lives in the support directory), the defaults write in
    /// `enforceOverlayScrollers`, and the `AppState` the host builds.
    @discardableResult
    static func installIfTestHost(isTestHost: Bool,
                                  environment: [String: String] = ProcessInfo.processInfo.environment) -> Mode {
        let mode = mode(isTestHost: isTestHost, environment: environment)
        guard mode == .scratchProfile, profile == nil else { return mode }
        let root = scratchDirectory(prefix: "vireo-testhost-\(ProcessInfo.processInfo.processIdentifier)")
        let installed = Profile(root: root, defaults: isolatedDefaults() ?? .standard,
                                keychain: InMemoryKeychain())
        profile = installed
        AppDefaults.store = installed.defaults
        return mode
    }

    // MARK: - Helpers shared with TestBundleObserver

    /// A fresh, empty directory under the system temp dir.
    static func scratchDirectory(prefix: String) -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// The isolated defaults suite, emptied. nil only if the suite can't be
    /// opened — loudly, because that means the REAL domain is in play.
    static func isolatedDefaults() -> UserDefaults? {
        guard let store = UserDefaults(suiteName: defaultsSuiteName) else {
            NSLog("[TestHostIsolation] could not open defaults suite %@; the REAL defaults "
                  + "domain is in play", defaultsSuiteName)
            return nil
        }
        store.removePersistentDomain(forName: defaultsSuiteName)
        return store
    }
}
