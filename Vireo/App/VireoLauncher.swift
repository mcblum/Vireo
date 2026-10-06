import AppKit

/// The process entry point. Decides — before ANY start-up with a side effect —
/// whether this process may run, then either runs the SwiftUI app or a bare
/// refusal that only explains itself and quits.
///
/// Why not decide inside `VireoApp`: SwiftUI builds the App value, its
/// `@StateObject`s (AppState, the Sparkle updater) and the app-delegate
/// adaptor before any delegate callback can veto them, and AppState's init
/// alone loads/re-saves config, touches the notmuch index and binds the MCP
/// listener. The only place that runs before all of that is `main`.
@main
enum VireoLauncher {
    @MainActor
    static func main() {
        let isTestHost = LaunchPlan.isTestHostProcess
        // An XCTest host gets its scratch profile FIRST — before the lock
        // (a file in the support directory), the scrollers' defaults write
        // and the AppState the host builds — so nothing in the test process
        // reads or writes the developer's real config, contacts, notmuch
        // store, defaults, keychain or log (TestHostIsolation).
        TestHostIsolation.installIfTestHost(isTestHost: isTestHost)
        let lockAcquired = SingleInstanceLock.acquire()
        let plan = LaunchPlan.decide(lockAcquired: lockAcquired, isTestHost: isTestHost)
        LaunchPlan.current = plan
        LaunchSequence.run(plan, steps: .live)
    }
}

/// The ordered launch steps, gated by the plan. Closures so `LaunchPlanTests`
/// can prove a refused plan never reaches the app (and so never builds
/// AppState, the MCP listener, sync, IDLE, timers, workflows or telemetry)
/// without performing any of it.
enum LaunchSequence {
    struct Steps {
        var log: (_ message: String, _ isWarning: Bool) -> Void
        var refuse: () -> Void
        var enforceOverlayScrollers: () -> Void
        var startTelemetry: () -> Void
        var startWatchdog: () -> Void
        var runApp: () -> Void
    }

    static func run(_ plan: LaunchPlan, steps: Steps) {
        switch plan.role {
        case .refused:
            steps.log(LaunchLog.refused(), true)
            steps.refuse()
            return
        case .testHost:
            steps.log(LaunchLog.testHost(lockAcquired: plan.lockAcquired), false)
        case .owner:
            break
        }
        steps.enforceOverlayScrollers()   // before any window/scroll view exists
        // Crash reporting starts before AppState is constructed so a crash
        // during app-state init is captured too (opted-in users only).
        if plan.startsTelemetry { steps.startTelemetry() }
        if plan.startsWatchdog { steps.startWatchdog() }   // stall tripwire — ARCHITECTURE.md
        steps.runApp()
    }
}

extension LaunchSequence.Steps {
    @MainActor
    static var live: Self {
        Self(log: { message, isWarning in
                 isWarning ? DebugLog.warn(message) : DebugLog.info(message)
             },
             refuse: { RefusedLaunch.run() },
             enforceOverlayScrollers: { VireoApp.enforceOverlayScrollers() },
             startTelemetry: { Telemetry.startIfEnabled() },
             startWatchdog: { MainThreadWatchdog.start() },
             runApp: { VireoApp.main() })
    }
}

/// The refused process: a bare NSApplication whose only job is
/// `SingleInstanceLock.abortDuplicateLaunch` — focus the owner, or show the
/// "Vireo is already running" alert — and then terminate. No scenes, no
/// AppState, no Sparkle, no notification-center registration.
@MainActor
enum RefusedLaunch {
    static func run() {
        let app = NSApplication.shared
        let delegate = Delegate()
        app.delegate = delegate   // weak — the extended lifetime below keeps it
        withExtendedLifetime(delegate) { app.run() }
    }

    private final class Delegate: NSObject, NSApplicationDelegate {
        func applicationDidFinishLaunching(_ notification: Notification) {
            MainActor.assumeIsolated { SingleInstanceLock.abortDuplicateLaunch() }
        }
    }
}
