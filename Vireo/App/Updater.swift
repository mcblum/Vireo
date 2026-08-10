import SwiftUI
import Combine
import Sparkle

/// Owns Sparkle's updater and the "gentle reminder" UX: a NON-modal in-app pill
/// (the sidebar's `UpdatePill`) instead of Sparkle's dialog. Manual "Check for
/// Updates…" still uses the normal dialog.
/// See https://sparkle-project.org/documentation/gentle-reminders.
///
/// There are TWO paths in, and which one runs depends on `automaticallyDownloadsUpdates`:
///
///  1. **Auto-download ON (the default).** Sparkle's AUTOMATIC driver downloads and
///     stages the update silently, then calls `updater(_:willInstallUpdateOnQuit:
///     immediateInstallationBlock:)` — an **SPUUpdaterDelegate** method. We return
///     `true`, keep the block, and only THEN show the pill: it says "Relaunch to
///     update" and means it, because the bits are already on disk. Clicking runs the
///     block (instant install + relaunch, no download wait, no dialog). Ignore it and
///     Sparkle installs on quit anyway — "In either case Sparkle will always attempt
///     to install the update when the app terminates" — so the next launch is the new
///     version.
///
///  2. **Auto-download OFF** (and the informational/critical updates that skip
///     auto-download via `SPUUpdateRequiresUserAttentionBeforeDownloading`). The
///     update is FOUND but not downloaded, and arrives through the **user driver**
///     (`PillUserDriver.showUpdateFound`). We hold Sparkle's reply block and offer
///     "Install now" / "Install on quit" on the pill.
///
/// HISTORY — two field bugs this shape fixes, so nobody re-breaks it:
///
///  - 2026-07-07 "every version silently installs on quit; I never see a
///    notification" was blamed on `SUAutomaticallyUpdate` and the flag was pinned
///    false. The real cause was `delegate: nil` on the SPUUpdater: the automatic
///    driver's `showingUpdate` is `NO`, so it never talks to the *user driver*
///    delegate where all our gentle-reminder code lived, and with no *updater*
///    delegate to answer `willInstallUpdateOnQuit`, Sparkle took its silent
///    install-on-quit branch (SPUAutomaticUpdateDriver.m). Auto-download is safe
///    precisely BECAUSE we now implement that delegate method.
///  - 2026-07-22 the pill popped Sparkle's dialog instead of installing. The old
///    pill re-ran `checkForUpdates()` hoping to intercept the found-update step,
///    but `SPUUpdater.checkForUpdates` early-returns to `showUpdateInFocus` while a
///    session is live — so the interception could never fire and the standard alert
///    (built by `super.showUpdateFound`) was shown instead. We now hold the reply
///    block and answer it directly; there is no second check.
final class AppUpdater: NSObject, ObservableObject, SPUStandardUserDriverDelegate, SPUUpdaterDelegate {
    /// The display version of a ready update (e.g. "0.0.31"), or nil when none is
    /// pending. Drives the sidebar pill. Holding just the version string (not the
    /// `SUAppcastItem`) keeps the UI decoupled from Sparkle's type and makes the
    /// `--demo-update-pill` seam trivial.
    @Published var updateReady: String?
    /// Whether `updateReady` is already DOWNLOADED (path 1) rather than merely found
    /// (path 2). Drives which pill the sidebar shows — "Relaunch to update" must
    /// never appear over an update that still has to be fetched.
    @Published var updateIsDownloaded = false

    /// Sparkle's "install the staged update and relaunch now" block, from
    /// `willInstallUpdateOnQuit`. Non-nil exactly when path 1 is pending.
    private var immediateInstall: (() -> Void)?

    private var userDriver: PillUserDriver!
    private var sparkleUpdater: SPUUpdater!

    override init() {
        super.init()
        UserDefaults.standard.register(defaults: [
            "SUEnableAutomaticChecks": true,        // check on a schedule by default
            // Auto-DOWNLOAD (this is Sparkle's `automaticallyDownloadsUpdates`), so
            // the pill can appear only once the update is actually staged and its
            // click is instant. Safe ONLY because we implement the SPUUpdaterDelegate
            // method `willInstallUpdateOnQuit` below — without it Sparkle silently
            // installs on quit and the pill never appears (the 2026-07-07 bug; see
            // the class docs). User-settable in Settings ▸ Updates.
            "SUAutomaticallyUpdate": true,
            "SUScheduledCheckInterval": 1800,       // 30 min during the beta (surfaces updates promptly)
        ])
        // SPUUpdater constructed DIRECTLY (not SPUStandardUpdaterController) so the
        // user driver can be our subclass: the pill's install must answer Sparkle's
        // "found update" step with .install itself instead of popping the dialog
        // (SPUStandardUpdaterController hardwires the stock SPUStandardUserDriver).
        userDriver = PillUserDriver(hostBundle: .main, delegate: self)
        // `delegate: self` is LOad-BEARING, not decoration: it is the only channel the
        // automatic (auto-download) driver ever calls. With nil here, a downloaded
        // update installs silently on quit and no pill is ever shown (2026-07-07).
        sparkleUpdater = SPUUpdater(hostBundle: .main, applicationBundle: .main,
                                    userDriver: userDriver, delegate: self)
        // Found-but-not-downloaded updates (auto-download off, or an update Sparkle
        // won't fetch unattended) surface through the user driver — it holds the
        // reply block; we just show the pill.
        userDriver.onGentleUpdateFound = { [weak self] version in
            self?.updateIsDownloaded = false
            self?.updateReady = version
        }
        #if DEBUG
        // A DEBUG build must NEVER self-update. Sparkle in a dev/test-host
        // instance once found the public appcast ahead of the dev version,
        // staged the release DMG, and installed it OVER the build products on
        // quit (2026-08-10) — the dev build silently became the release and
        // "the new feature isn't there" cost a debugging session. The updater
        // is never started, so scheduled checks, the launch check below, and
        // install-on-quit are all inert; "Check for Updates…" stays disabled
        // via canCheckForUpdates. Release builds are unaffected.
        DebugLog.info("sparkle: DEBUG build — updater deliberately not started")
        #else
        do { try sparkleUpdater.start() } catch {
            // No fallback UI: updates just won't check this launch (the menu item
            // stays disabled via canCheckForUpdates). Log loudly — this is the
            // failure a broken Info.plist (missing SUFeedURL/SUPublicEDKey) causes.
            DebugLog.error("sparkle: updater failed to start: \(error)")
        }
        #endif
        // Dev seam: `--demo-update-pill` stages a fake "ready" item so the sidebar
        // update pill can be summoned on demand for a look (the real trigger is a
        // background download, which is exactly what's been impossible to witness).
        // Harmless in production — it only acts on the explicit launch argument.
        // `--demo-update-pill` stages the DOWNLOADED variant ("Relaunch to update"),
        // `--demo-update-pill-found` the not-yet-downloaded one ("Install now" /
        // "Install on quit"). Both pills are otherwise only reachable by living
        // through a real release cycle, which is exactly why they went years
        // unverified.
        if CommandLine.arguments.contains("--demo-update-pill-found") {
            updateIsDownloaded = false
            updateReady = "0.0.31"
        } else if CommandLine.arguments.contains("--demo-update-pill") {
            updateIsDownloaded = true
            updateReady = "0.0.31"
        }
        // Also check shortly after launch so updates surface promptly (and so the pill is
        // easy to see during the beta) — goes through the gentle/background path below.
        // Respects the Settings ▸ Diagnostics toggle: if the user turned automatic
        // checks off, launch must not sneak one in (the toggle would be a lie).
        #if !DEBUG
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.updater.automaticallyChecksForUpdates else { return }
            self.updater.checkForUpdatesInBackground()
        }
        #endif
    }

    var updater: SPUUpdater { sparkleUpdater }

    /// Install and relaunch NOW. A staged update (path 1) installs instantly via
    /// Sparkle's block; a found-only update (path 2) answers the held reply with
    /// `.install`, which downloads first (progress UI) and then relaunches.
    func installNow() {
        updateReady = nil
        if let install = immediateInstall {
            immediateInstall = nil
            install()
            return
        }
        userDriver.respondToFoundUpdate(.install, then: .now)
    }

    /// Install when the app next quits — no relaunch, no interruption. A staged
    /// update already behaves this way (Sparkle installs on terminate), so this
    /// just retires the pill; a found-only update downloads now and defers the
    /// install by answering the ready step with `.dismiss`.
    func installOnQuit() {
        updateReady = nil
        guard immediateInstall == nil else { return }
        userDriver.respondToFoundUpdate(.install, then: .onQuit)
    }

    /// Dismiss the pill. A staged update still installs on quit (Sparkle owns
    /// that); a found-only update is dismissed until Sparkle raises it again.
    func dismiss() {
        updateReady = nil
        guard immediateInstall == nil else { return }
        userDriver.respondToFoundUpdate(.dismiss, then: nil)
    }

    // MARK: - SPUUpdaterDelegate

    /// Path 1: the automatic driver has DOWNLOADED and staged an update. Returning
    /// `true` claims the install so Sparkle doesn't quietly do it behind the user's
    /// back, and hands us the block that installs + relaunches on demand — which is
    /// what makes the pill's "Relaunch to update" honest. Sparkle still installs on
    /// terminate if the user never clicks, so a quit-and-reopen lands on the new
    /// version either way.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        DebugLog.info("sparkle: update \(item.displayVersionString) downloaded + staged — showing the relaunch pill")
        immediateInstall = immediateInstallHandler
        updateIsDownloaded = true
        updateReady = item.displayVersionString
        return true
    }

    // MARK: - SPUStandardUserDriverDelegate (gentle reminders)

    var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Kept `true` (see `supportsGentleScheduledUpdateReminders`) so Sparkle never
    /// steals focus for a scheduled update. Both of the callbacks below are now
    /// INFORMATIONAL: `PillUserDriver.showUpdateFound` returns before `super`, so
    /// they don't fire on the scheduled path at all, and `updateReady` is set by the
    /// driver's `onGentleUpdateFound` / the updater delegate instead. They stay for
    /// the log trail and for the manual-check path.
    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                              andInImmediateFocus immediateFocus: Bool) -> Bool {
        DebugLog.info("sparkle: shouldHandleShowingScheduledUpdate v=\(update.displayVersionString) immediateFocus=\(immediateFocus)")
        return false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool,
                                                   forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        DebugLog.info("sparkle: willHandleShowingUpdate handled=\(handleShowingUpdate) v=\(update.displayVersionString) stage=\(state.stage.rawValue)")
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

/// The stock Sparkle UI with one deviation: a SCHEDULED found-update is never
/// shown as a dialog. We hold Sparkle's reply block and let the sidebar pill be
/// the choice; the pill's buttons answer the block directly.
///
/// Why hold the block instead of re-checking (the 0.0.34–0.0.50 approach): once
/// Sparkle has an update session open, `SPUUpdater.checkForUpdates` early-returns
/// into `showUpdateInFocus` and never re-runs the found-update step, so a driver
/// armed to intercept it can never fire — and `super.showUpdateFound` has already
/// built the standard alert that `showUpdateInFocus` then displays. That is
/// exactly the "the pill pops Sparkle's dialog" bug. Not calling super means no
/// alert exists to be surfaced, and the reply is ours to answer.
///
/// Everything downstream (download progress, install, errors) stays
/// Sparkle-standard: those steps drive `_statusController`, not the alert, so
/// skipping the alert costs nothing.
final class PillUserDriver: SPUStandardUserDriver {
    /// What the user chose on the pill, applied when Sparkle reaches its
    /// ready-to-install step (after the download it does for us).
    enum InstallIntent { case now, onQuit }

    /// Called when a scheduled update is found but NOT downloaded — the host shows
    /// its pill. (The downloaded path never comes through here; it arrives on the
    /// SPUUpdaterDelegate instead — see AppUpdater.)
    var onGentleUpdateFound: ((String) -> Void)?

    /// Sparkle's pending answer for the found update, held until the user acts.
    private var foundReply: ((SPUUserUpdateChoice) -> Void)?
    private var intent: InstallIntent?

    /// How a pill choice maps onto Sparkle's ready-to-install reply. `.dismiss`
    /// there means "leave it staged" — Sparkle installs it on terminate — which is
    /// precisely "install on quit". Pure + internal so the mapping is unit-testable.
    static func readyChoice(for intent: InstallIntent) -> SPUUserUpdateChoice {
        switch intent {
        case .now:    return .install
        case .onQuit: return .dismiss
        }
    }

    /// Answer the held found-update reply. `then` records what to do once the
    /// download finishes (nil for a dismissal).
    func respondToFoundUpdate(_ choice: SPUUserUpdateChoice, then intent: InstallIntent?) {
        guard let reply = foundReply else { return }   // nothing pending (e.g. staged path)
        foundReply = nil
        self.intent = intent
        DebugLog.info("sparkle: pill answered found update with \(choice.rawValue) intent=\(String(describing: intent))")
        reply(choice)
    }

    override func showUpdateFound(with appcastItem: SUAppcastItem,
                                  state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // A user-initiated check ("Check for Updates…") keeps Sparkle's dialog —
        // the user asked a question and expects an answer in a window.
        guard !state.userInitiated else {
            super.showUpdateFound(with: appcastItem, state: state, reply: reply)
            return
        }
        DebugLog.info("sparkle: scheduled update \(appcastItem.displayVersionString) found (stage=\(state.stage.rawValue)) — holding reply, showing the pill")
        foundReply = reply
        onGentleUpdateFound?(appcastItem.displayVersionString)
        // Deliberately NOT calling super: see the type docs.
    }

    /// The download we asked for has finished. Apply the pill's choice instead of
    /// Sparkle's "ready to install" window; a manual check (no intent) keeps it.
    /// (Swift imports this single-completion-handler selector as `async`.)
    override func showReadyToInstallAndRelaunch() async -> SPUUserUpdateChoice {
        guard let intent else { return await super.showReadyToInstallAndRelaunch() }
        self.intent = nil
        return Self.readyChoice(for: intent)
    }

    override func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        foundReply = nil; intent = nil
        super.showUpdateNotFoundWithError(error, acknowledgement: acknowledgement)
    }

    override func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        foundReply = nil; intent = nil
        super.showUpdaterError(error, acknowledgement: acknowledgement)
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
