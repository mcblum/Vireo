import AppKit
import UserNotifications

/// Routes system-notification interactions back into the app: a snooze/reminder
/// banner click reveals the conversation; a nest alert selects the nest; the
/// banner ACTION buttons (Snooze 1 Hour / Archive / Mark as Read) run their
/// verb directly — triage without ever opening the window. Also keeps banners
/// visible while Vireo is frontmost (macOS hides them by default).
final class NotificationDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {

    /// Set once at window setup — the adaptor creates this object before the
    /// SwiftUI scene owns an AppState, so the reference arrives via onAppear.
    @MainActor static weak var state: AppState?

    /// What a banner's hour-defer button means, decided by the banner's
    /// ORIGIN (owner ruling 2026-08-07, the Breck reminder that left the
    /// inbox): a REMINDER's ping defers the PING — the mail keeps its place,
    /// only the clock resets. A SNOOZE wake re-snoozes the thread, and so
    /// does a banner with no kind (delivered by an older Vireo). Keyed on
    /// the banner's userInfo, not its category, so banners scheduled before
    /// the category split still resolve correctly. Pure; tests pin it.
    enum HourDefer: Equatable { case reRemind, reSnooze }
    nonisolated static func hourDefer(forBannerKind kind: String?) -> HourDefer {
        kind == MailReminder.Kind.reminder.rawValue ? .reRemind : .reSnooze
    }

    /// `--smoke` armor: an abnormal exit history (smoke's own `exit()`, a test
    /// run's kill) makes the NEXT launch block on the "reopen windows?" modal
    /// BEFORE `applicationDidFinishLaunching` — no window, no smoke output, a
    /// wedged CI run. The trigger state has proven uncleanable from outside
    /// (it can fire with the savedState dir already deleted), so smoke defuses
    /// the modal itself: a common-modes timer — which a modal runloop still
    /// pumps — aborts any modal panel that appears during launch. Smoke only;
    /// a real user keeps their restore choice.
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard SmokeTest.isActive else { return }
        let timer = Timer(timeInterval: 0.2, repeats: true) { _ in
            guard let modal = NSApp.modalWindow else { return }
            NSLog("[smoke] dismissing launch modal: \(modal.title)")
            NSApp.abortModal()
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A second Vireo on the same mail store must not run (index/sync
        // corruption) — the lock was checked in VireoApp.init; the alert needs
        // a live NSApp, so the refusal happens here, before anything syncs.
        // EXCEPT under XCTest: the unit-test HOST never syncs or writes the
        // store (startAutoSync's guard), so it may coexist with the installed
        // app — otherwise `xcodebuild test` dies whenever real Vireo is open.
        let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        if !SingleInstanceLock.acquired && !isTestHost { SingleInstanceLock.abortDuplicateLaunch(); return }
        // Session marker — also forces DebugLog's lazy setup (0600 file creation +
        // legacy /tmp/vireo.log removal) to run at launch, not at some later first log.
        DebugLog.info("Vireo \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") launched")
        UNUserNotificationCenter.current().delegate = self
        NotificationCategory.registerAll()
        AppearanceMode.applyCurrent()   // pin light/dark before the window draws
        // `--smoke`: introspect the real menu/window/pane structure, print pass/fail,
        // exit. The CI-safe everyday self-test; never touches mail or steals focus.
        if SmokeTest.isActive { SmokeTest.runAndExit() }
    }

    /// `mailto:` links, when Vireo is the default mail client. Taken HERE, in
    /// AppKit, rather than through SwiftUI's `.onOpenURL` — a `WindowGroup`
    /// reacts to an incoming URL by opening ANOTHER copy of itself, and since
    /// the composer lives on the shared AppState the window already on screen
    /// opened the same draft alongside it: two windows, one message, both
    /// showing it (reported 2026-09-16). The delegate route consumes the URL
    /// before the scene machinery sees it, so the link fills the composer in
    /// the window the user already has.
    ///
    /// Bring Vireo forward the way the old window-spawn used to implicitly:
    /// clicking a mail link in a browser should put the composer in front. If
    /// the user had closed the main window entirely, the draft is still set —
    /// reopening Vireo from the Dock shows the composer already filled in.
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            NSApp.activate(ignoringOtherApps: true)
            urls.forEach { MailtoRouter.shared.open($0) }
        }
    }

    /// Quit during an undo-send hold must not lose mail: defer the quit, fire
    /// every held send immediately (see `AppState.flushPendingSends`), then let
    /// the app go. A failed flush keeps the draft saved for next launch.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            // A signature or template edit's debounced save may still be
            // pending — flush both synchronously so quitting within the
            // debounce window can't drop the last keystrokes (the template
            // half was missed when the pane was cloned — review find).
            Self.state?.flushSignatureBodySave()
            Self.state?.flushTemplateBodySave()
            guard let state = Self.state, !state.pendingSends.isEmpty else { return .terminateNow }
            Task { @MainActor in
                await state.flushPendingSends()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    /// Foreground delivery: still show the banner (a snooze coming due while
    /// you're in the app is exactly when you want the nudge).
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    /// An action button can LAUNCH the app cold — the scene (and `state`) may
    /// not exist yet when the response arrives. Wait briefly instead of
    /// dropping the user's click on the floor.
    @MainActor
    private func awaitState() async -> AppState? {
        for _ in 0..<50 where Self.state == nil {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return Self.state
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        let userInfo = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        guard let state = await awaitState() else { return }
        await MainActor.run {
            // Any overdue tag restores first (the app may have been closed at
            // fire time) so actions and reveals land on live inbox rows.
            state.processDueReminders()

            switch action {
            case NotificationCategory.snoozeHourAction, NotificationCategory.remindHourAction:
                if let id = userInfo["messageID"] as? String {
                    let subject = userInfo["subject"] as? String ?? ""
                    let sender = userInfo["sender"] as? String ?? ""
                    switch Self.hourDefer(forBannerKind: userInfo["kind"] as? String) {
                    case .reRemind:
                        state.remindThread(messageID: id, at: Date().addingTimeInterval(3600),
                                           subject: subject, sender: sender)
                    case .reSnooze:
                        state.snoozeThread(messageID: id, until: Date().addingTimeInterval(3600),
                                           subject: subject, sender: sender)
                    }
                }
                return
            case NotificationCategory.archiveAction:
                if let id = userInfo["messageID"] as? String {
                    state.archiveThread(messageID: id)
                }
                return
            case NotificationCategory.markReadAction:
                if let ids = userInfo["messageIDs"] as? [String], !ids.isEmpty {
                    state.markThreadsRead(messageIDs: ids)
                }
                return
            default:
                break   // plain banner click → reveal below
            }

            NSApp.activate(ignoringOtherApps: true)
            if let nestID = userInfo["nestID"] as? String {
                // Resolve defensively: nest ids are uuid-keyed, but a banner
                // delivered by a pre-uuid Vireo carries "saved:<Name>" — match
                // by id, then by legacy name; an unresolvable id is dropped
                // (never set a selection nothing can answer to).
                let legacyName = String(nestID.dropFirst("saved:".count))
                if let nest = state.savedSearches.first(where: { $0.id == nestID })
                    ?? state.savedSearches.first(where: { nestID.hasPrefix("saved:") && $0.name == legacyName }) {
                    state.sidebarSelection = nest.id
                }
                return
            }
            if let query = userInfo["pipelineQuery"] as? String {
                state.revealSearch(query)
                return
            }
            if let messageID = userInfo["messageID"] as? String {
                let kind = userInfo["kind"] as? String
                state.revealMessage(messageID, in: kind == MailReminder.Kind.snooze.rawValue ? "inbox" : nil)
            }
        }
    }
}
