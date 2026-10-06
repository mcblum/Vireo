import AppKit

/// Two Vireo processes on one mail store corrupt state in ways no single
/// instance can: racing mbsync runs on the same channels, and two notmuch
/// writers interleaving tag/flag sync. Field case 2026-07-07: the installed
/// release and a dev build ran side by side for hours — messages ended up
/// tagged `deleted` AND `unread` simultaneously, invisible locally while
/// unread on the phone, plus all-day index contention.
///
/// macOS's own double-launch protection only covers the SAME bundle; release
/// and dev builds are different bundles. So this guards the DATA instead: an
/// exclusive flock on a file in the support directory. Per data dir, so a
/// `--smoke` run against a temp VIREO_DATA_DIR never collides with the real app.
enum SingleInstanceLock {
    private static var fd: Int32 = -1
    private(set) static var acquired = true

    /// Try to own the mail store. Called FIRST in `VireoLauncher.main`, before
    /// anything touches the maildir, index, config or network — the launcher
    /// turns the answer into a `LaunchPlan` and logs it (with the pid). The
    /// lock releases automatically when the process exits (flock semantics) —
    /// no cleanup, no stale-lock problem.
    @discardableResult
    static func acquire() -> Bool {
        let url = BundledTools.supportDirectory.appendingPathComponent(".vireo-instance.lock")
        fd = open(url.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return true }   // can't even open → don't brick the app
        acquired = flock(fd, LOCK_EX | LOCK_NB) == 0
        return acquired
    }

    /// Yield to the copy that owns the store — the refused process's only work
    /// (`RefusedLaunch`, from applicationDidFinishLaunching: it needs a live
    /// NSApp). Nothing else has started by then. If the owner is findable, FOCUS it and exit silently — standard
    /// single-instance behavior, and what a notification click through
    /// LaunchServices should feel like (field case 2026-07-08: clicking a
    /// reminder banner launched the installed copy beside a running dev build
    /// and greeted the user with a scary error). The alert remains only for
    /// the can't-find-it case.
    @MainActor
    static func abortDuplicateLaunch() {
        // Another process with our bundle id (installed vs dev builds share it).
        let me = NSRunningApplication.current
        if let owner = NSRunningApplication
            .runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .first(where: { $0 != me }) {
            owner.activate()
            DebugLog.info(LaunchLog.yielded(to: owner.processIdentifier))
            NSApp.terminate(nil)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Vireo is already running"
        alert.informativeText = """
        Another copy of Vireo — for example the installed app alongside a \
        development build — is already syncing this mail store. Running two at \
        once corrupts sync state, so this copy will quit. Close the other copy \
        first if you meant to use this one.
        """
        alert.addButton(withTitle: "Quit")
        NSApp.activate(ignoringOtherApps: true)   // a bare NSApplication; bring the alert forward
        alert.runModal()
        NSApp.terminate(nil)
    }
}
