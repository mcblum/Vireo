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

    /// Quit during an undo-send hold must not lose mail: defer the quit, fire
    /// every held send immediately (see `AppState.flushPendingSends`), then let
    /// the app go. A failed flush keeps the draft saved for next launch.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            // A signature edit's debounced save may still be pending — flush it
            // synchronously so quitting within the debounce window can't drop
            // the last keystrokes.
            Self.state?.flushSignatureBodySave()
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
            case NotificationCategory.snoozeHourAction:
                if let id = userInfo["messageID"] as? String {
                    state.snoozeThread(messageID: id, until: Date().addingTimeInterval(3600),
                                       subject: userInfo["subject"] as? String ?? "",
                                       sender: userInfo["sender"] as? String ?? "")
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
                state.sidebarSelection = nestID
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
