import Foundation

/// The `UserDefaults` store the app reads and writes. **Never use
/// `UserDefaults.standard` directly** — `DefaultsIsolationTests` fails the build
/// of anything that does.
///
/// This exists for one reason: the app has two thorough test seams for its
/// on-disk state — `BundledTools.supportDirectoryOverride` (and the
/// `VIREO_DATA_DIR` env var behind it) and `MbsyncConfig.maildirRootOverride` —
/// and **neither can relocate the defaults domain.** CFPreferences resolves the
/// domain through `cfprefsd` from the user record, not from the environment, the
/// working directory, or `$HOME`. So every suite that constructs a real
/// `AppState` wrote into the developer's OWN Vireo preferences.
///
/// That was not theoretical: after a `unit-tests` CI job the runner's real
/// defaults domain carried `inboxAdoptDate`, `inboxAdoptDBUUID`,
/// `inboxAdoptLastmod` and `sidebarSelection` — written by the suite, into the
/// same domain a human's app reads (2026-09-20).
///
/// Production leaves this at `.standard`. Tests point it at a throwaway suite
/// and delete that suite afterwards — see `VireoTests/TestBundleObserver.swift`.
enum AppDefaults {

    /// Test seam, mirroring `BundledTools.supportDirectoryOverride`: a process
    /// global, because the defaults store is reached from everywhere and
    /// threading it through every call site would be a far larger change than
    /// the isolation it buys. The scheme runs tests serially (the same
    /// assumption the other two overrides already rest on) and the harness
    /// resets it in `tearDown`.
    nonisolated(unsafe) static var store: UserDefaults = .standard

    /// Restore this process's own store after a test swapped it: the XCTest
    /// host's isolated suite (`TestHostIsolation`) when there is one — never
    /// the real domain from inside a test host — else `.standard`. Called from
    /// test teardown; the shipping app never moves off `.standard`.
    static func reset() { store = TestHostIsolation.profile?.defaults ?? .standard }
}
