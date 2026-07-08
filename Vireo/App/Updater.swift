import SwiftUI
import Combine
import Sparkle

/// Owns Sparkle's updater and the "gentle reminder" UX: it auto-checks on a schedule,
/// downloads found updates silently in the background, then surfaces a NON-modal in-app
/// pill (the sidebar's "Relaunch to update", see SidebarView's `UpdatePill`) instead of
/// Sparkle's dialog. The pill's tap resumes Sparkle to install + relaunch. Manual
/// "Check for Updates…" still uses the normal dialog.
/// See https://sparkle-project.org/documentation/gentle-reminders.
final class AppUpdater: NSObject, ObservableObject, SPUStandardUserDriverDelegate {
    /// The display version of a downloaded-and-ready update (e.g. "0.0.31"), or nil
    /// when none is staged. Drives the sidebar pill. Holding just the version string
    /// (not the `SUAppcastItem`) keeps the UI decoupled from Sparkle's type — nothing
    /// downstream needs the item itself (install just resumes Sparkle), and it makes
    /// the `--demo-update-pill` seam trivial.
    @Published var updateReady: String?

    private var controller: SPUStandardUpdaterController!

    override init() {
        super.init()
        UserDefaults.standard.register(defaults: [
            "SUEnableAutomaticChecks": true,        // check on a schedule by default
            // MUST be false. With SUAutomaticallyUpdate=true, Sparkle silently
            // downloads and INSTALLS-ON-QUIT and never routes the update through its
            // "showing" flow — so the gentle-reminder delegates
            // (standardUserDriverShouldHandleShowingScheduledUpdate /
            // willHandleShowingUpdate) never fire, `updateReady` never gets set, and
            // the sidebar pill can never appear. That is the root cause of "every
            // version just silently swaps in on quit; I never see a notification"
            // (confirmed 2026-07-07: 0.29→0.32 all installed silently). With it
            // false, a scheduled check that finds an update makes Sparkle *show* it,
            // our delegate returns NO ("we'll show it"), willHandleShowingUpdate fires
            // with handled=false, we set updateReady, and the pill appears. Clicking
            // the pill (installNow → checkForUpdates) then downloads + installs.
            "SUAutomaticallyUpdate": false,
            "SUScheduledCheckInterval": 1800,       // 30 min during the beta (surfaces updates promptly)
        ])
        controller = SPUStandardUpdaterController(startingUpdater: true,
                                                  updaterDelegate: nil, userDriverDelegate: self)
        // Dev seam: `--demo-update-pill` stages a fake "ready" item so the sidebar
        // update pill can be summoned on demand for a look (the real trigger is a
        // background download, which is exactly what's been impossible to witness).
        // Harmless in production — it only acts on the explicit launch argument.
        if CommandLine.arguments.contains("--demo-update-pill") {
            updateReady = "0.0.31"
        }
        // Also check shortly after launch so updates surface promptly (and so the pill is
        // easy to see during the beta) — goes through the gentle/background path below.
        // Respects the Settings ▸ Diagnostics toggle: if the user turned automatic
        // checks off, launch must not sneak one in (the toggle would be a lie).
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.updater.automaticallyChecksForUpdates else { return }
            self.updater.checkForUpdatesInBackground()
        }
    }

    var updater: SPUUpdater { controller.updater }

    /// Install the downloaded update and relaunch (resumes Sparkle's install flow).
    func installNow() { updateReady = nil; updater.checkForUpdates() }
    func dismiss() { updateReady = nil }

    // MARK: - SPUStandardUserDriverDelegate (gentle reminders)

    var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Background-found updates: we present our own toast → tell Sparkle's standard driver
    /// not to pop its modal.
    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                              andInImmediateFocus immediateFocus: Bool) -> Bool {
        DebugLog.info("sparkle: shouldHandleShowingScheduledUpdate v=\(update.displayVersionString) immediateFocus=\(immediateFocus)")
        return false
    }

    /// `handleShowingUpdate == false` means Sparkle is deferring to us (a scheduled update) —
    /// surface the toast. A user-initiated check passes `true`, leaving the normal dialog.
    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool,
                                                   forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        DebugLog.info("sparkle: willHandleShowingUpdate handled=\(handleShowingUpdate) v=\(update.displayVersionString) stage=\(state.stage.rawValue)")
        if !handleShowingUpdate { updateReady = update.displayVersionString }
    }

    /// Sparkle fires this when the app is ACTIVATED while an update session is
    /// live — it exists so hosts can clear a dock badge. It used to also clear
    /// `updateReady`, which killed the in-app toast the instant the user gave
    /// the app any attention: almost certainly why the "update is ready" toast
    /// was never seen in the field despite months of silent updates. The
    /// update-ready state must persist until the user acts (relaunch/dismiss).
    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        DebugLog.info("sparkle: didReceiveUserAttention v=\(update.displayVersionString) — keeping updateReady visible")
    }
}

/// Publishes Sparkle's `canCheckForUpdates` (drives the menu item's enabled state)
/// and `sessionInProgress` (so the item can read as *busy* rather than *broken*
/// while the launch auto-check runs — see CheckForUpdatesCommand).
final class UpdaterMenuModel: ObservableObject {
    @Published var canCheckForUpdates = false
    @Published var sessionInProgress = false
    init(_ updater: SPUUpdater) {
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
        updater.publisher(for: \.sessionInProgress).assign(to: &$sessionInProgress)
    }
}

/// "Check for Updates…" menu command — a manual check uses Sparkle's normal dialog.
struct CheckForUpdatesCommand: View {
    @ObservedObject private var model: UpdaterMenuModel
    private let updater: SPUUpdater
    init(updater: SPUUpdater) {
        self.updater = updater
        self.model = UpdaterMenuModel(updater)
    }
    var body: some View {
        // During the background auto-check right after launch, Sparkle disables
        // checking for a stretch. A greyed "Check for Updates…" reads as broken and
        // invites a click; "Checking for Updates…" reads as activity (and the gentle
        // "update ready" toast still arrives on its own when a check finds something).
        Button(model.sessionInProgress ? "Checking for Updates…" : "Check for Updates…") {
            updater.checkForUpdates()
        }
        .disabled(!model.canCheckForUpdates)
    }
}
