import Foundation

/// THE availability oracle for message-level actions — every context menu,
/// triage icon, and overflow menu asks this one type "should I show, and what
/// do I say?" instead of hand-rolling the decision (field find 2026-07-16: the
/// same read/spam/draft branches were reimplemented five times and had drifted
/// — the shared sub-row menu offered "Mark as Spam" inside the Spam folder,
/// and the reader body menu showed "Mark as Read" on the message being read).
///
/// PURE: built from explicit inputs, no AppState reads — construct it through
/// `AppState.messageActions(...)`, which resolves the LIVE inputs (optimistic
/// read/flag overlays, spam context) at the moment the menu opens. Menus must
/// build their labels when they OPEN, not when the row/view rendered (the
/// eager-menu-rebuild-on-right-click rule).
struct MessageActions {
    /// The label word — acting on one message vs the whole conversation.
    enum Scope { case message, thread }

    let isUnread: Bool
    let isFlagged: Bool
    let isDraft: Bool
    /// In any spam view (smart view OR a junk-role folder) the only meaningful
    /// spam action is rescue — see `AppState.isSpamContext`.
    let inSpamContext: Bool
    /// The Snoozed smart view offers Wake instead of a new snooze.
    let inSnoozedContext: Bool
    /// The message is soft-deleted (in Trash) — the triage surface offers
    /// Restore (un-delete) in place of Trash. Thread-row surfaces don't know a
    /// per-message deleted state, so they leave this false.
    var isTrashed: Bool = false
    /// The message is vault-only (BACKUPS.md §2.2 — tagged `vireo::fallen`)
    /// or the view itself is the Fallen nest: the triage surface offers
    /// Restore to Inbox + Delete Forever instead of Trash. Mutually exclusive
    /// with `isTrashed` by construction — a message can't simultaneously have
    /// a live Trash file (isTrashed) and no live file anywhere (isFallen).
    var isFallen: Bool = false
    let scope: Scope
    /// Selection size (list multi-select); 1 everywhere else.
    var count: Int = 1
    /// The sender is a KNOWN mailing list — a SubscriptionStore entry exists.
    /// `AppState.messageActions` resolves the lookup at menu-open time;
    /// multi-select thread menus leave it false (many senders, no single
    /// list to leave).
    var hasKnownSubscription: Bool = false
    /// That known list is already marked unsubscribed (a one-click 2xx, a DoH
    /// confirm, or the user's word via the drawer row menu).
    var isUnsubscribed: Bool = false
    /// The surface names exactly ONE real message with a file on disk — the
    /// abuse report needs that message's raw bytes and headers.
    ///
    /// True on the reader's message surfaces, and on a list row whose thread
    /// holds a single message (`ThreadSummary.topMessageID` then names it
    /// unambiguously). False for a MULTI-message thread, where there is no
    /// obvious answer to "whose headers get reported", and for a multi-select.
    /// Scoping this to the reader alone was the 2026-08-02 field find: the Spam
    /// folder is a list, so the verb was missing from the one place a user goes
    /// to act on junk.
    var isSingleMessage: Bool = false
    /// Whether the shown Report Spam… verb is ENABLED. False = greyed (owner
    /// ruling 2026-08-03): the forensics found nothing real to report to —
    /// every claim in the message is spoofed and none maps to a known
    /// provider — so the verb states that up front instead of opening a
    /// dead-end alert. Resolved by `AppState.messageActions` from the engine's
    /// reachability cache at menu-open time; unknown reads as enabled (never
    /// grey on a guess — a wrong grey hides a working report).
    var reportAbuseEnabled: Bool = true
    /// This app-run already handed this sender's unsubscribe off without a
    /// knowable outcome (browser tab / mailto draft) — the engine's
    /// acknowledgment note (`UnsubscribeAttempt.Method.label`, e.g. "Opened
    /// in browser"). Consumed ONLY by `headerUnsubscribe`: menus keep the
    /// live verb so retry is never blocked.
    var pendingHandOffNote: String? = nil
    /// The assistant is configured, so Flocks (and thus the Change-Flock correction)
    /// exist. Resolved from `llm.isConfigured` at menu-open time.
    var flocksEnabled: Bool = false
    /// The message's current Flock (its `kind/*` tag), or nil — so the submenu can
    /// disable the one it is already in.
    var currentKind: MailKind? = nil

    // MARK: - Labels (0.0.74)

    /// The account in context has at least one CUSTOM folder, so there is
    /// something to label with. False → the Label menu is hidden entirely
    /// rather than opening onto nothing.
    var userFoldersAvailable: Bool = false
    /// The labels this message already carries (relativePaths), so the menu can
    /// check them and offer removal. Resolved at menu-open time from the
    /// message's files plus the pending `FolderMembershipOverlay`.
    var currentFolders: [String] = []

    // MARK: - Collapses

    /// Drafts collapse to Edit / Discard + inspection: reply and triage verbs
    /// are meaningless or misleading on unsent mail.
    var showsDraftVerbs: Bool { isDraft }
    /// Reply/Forward from Fallen: suppressed for now (owner ruling
    /// 2026-07-23 — strict reading of "the only actions offered are Restore
    /// to Inbox and Delete Forever"). Flip this ONE flag to `true` to bring
    /// Reply/Forward back for vault-only mail (e.g. forward-from-fallen);
    /// no other code needs to change.
    static let fallenAllowsReplyForward = false
    var showsReplyCluster: Bool { !isDraft && (!isFallen || Self.fallenAllowsReplyForward) }
    /// Fallen collapses the ENTIRE triage cluster to Restore to Inbox +
    /// Delete Forever (owner ruling 2026-07-23): archive/move/spam/trash/
    /// snooze/reminders/workflows/mark-read-unread all assume a live server
    /// copy and would no-op or corrupt state on vault-only mail. Reading is
    /// unaffected — this governs the ACTION surfaces only.
    var showsTriage: Bool { !isDraft && !isFallen }
    /// The "Change Flock" correction — offered on live, triageable messages when
    /// the assistant is on. Multi-select re-files the whole selection (owner
    /// request 2026-08-21); drafts and fallen mail don't get it.
    var showsChangeFlock: Bool { flocksEnabled && showsTriage }
    var changeFlockLabel: String { count > 1 ? "Change Flock for \(count)" : "Change Flock" }

    // MARK: - State-toggling verbs

    /// Read/unread toggle. `markUnread` is the action the button performs.
    /// SINGLE-message surfaces only — for a multi-select, use the explicit
    /// pair below (`showsBothReadActions`).
    var readToggle: (label: String, systemImage: String, markUnread: Bool) {
        isUnread ? ("Mark as Read", "envelope.open", false)
                 : ("Mark as Unread", "envelope.badge", true)
    }

    /// A multi-selection gets BOTH read verbs, unconditionally (owner ruling
    /// 2026-08-03). A selection can be mixed, and the clicked row's state
    /// routinely misrepresents the rest — worse, the old menu's label came
    /// from the clicked row while the batched action took its own vote
    /// ("any unread → mark all read"), so the menu could SAY "Mark as
    /// Unread" and DO mark-all-read. Two explicit verbs cannot lie.
    var showsBothReadActions: Bool { count > 1 }
    var markReadAction: (label: String, systemImage: String) {
        ("Mark \(count) as Read", "envelope.open")
    }
    var markUnreadAction: (label: String, systemImage: String) {
        ("Mark \(count) as Unread", "envelope.badge")
    }

    /// Flag/unflag toggle. `flag` is the action the button performs.
    var flagToggle: (label: String, systemImage: String, flag: Bool) {
        isFlagged ? ("Unflag", "star.slash", false)
                  : ("Flag", "star", true)
    }

    /// Spam files; in a spam context it rescues instead.
    var spamAction: (label: String, systemImage: String, isRescue: Bool) {
        if inSpamContext {
            return (count > 1 ? "Not Spam (\(count))" : "Not Spam", "checkmark.shield", true)
        }
        return (count > 1 ? "Mark \(count) as Spam" : "Mark as Spam", "xmark.bin", false)
    }

    /// The snooze slot: a fresh snooze, or Wake inside the Snoozed view.
    var snoozeIsWake: Bool { inSnoozedContext }

    // MARK: - Unsubscribe

    /// Unsubscribe rides the MENU surfaces (context/sub-row/overflow menus)
    /// and the reader header link for known list senders — deliberately no
    /// triage-cluster icon (owner spacing ruling 2026-07-19). Hidden on
    /// drafts (the triage collapse) and in spam contexts — unsubscribing from
    /// spam confirms a live address, so the spam-family verbs own that
    /// surface. Trash still shows it: the list outlives one trashed mail.
    var showsUnsubscribe: Bool { hasKnownSubscription && !isDraft && !inSpamContext }

    /// The verb stays LIVE after an unsubscribe (the `spamAction` pattern —
    /// an actionable flip, never a dead disabled label): this surface is seen
    /// again exactly when mail keeps arriving, and "Unsubscribe Again" both
    /// names the state and re-runs the flow.
    var unsubscribeAction: (label: String, systemImage: String, help: String) {
        isUnsubscribed
            ? ("Unsubscribe Again", "bell.slash", "Marked unsubscribed, but mail keeps coming — run it again")
            : ("Unsubscribe", "bell.slash", "Unsubscribe from this list")
    }

    /// The reader metadata header's quiet affordance (owner's ruling
    /// 2026-07-19): while subscribed, an actionable text LINK; once
    /// unsubscribed, calm non-interactive state text. In between — an
    /// unverifiable hand-off already happened this app-run — the same calm
    /// treatment acknowledges it ("Opened in browser") instead of silently
    /// re-offering the link right after the click. The menus keep the live
    /// "Unsubscribe" / "Unsubscribe Again" verb via `unsubscribeAction`
    /// throughout. Nil = the header shows nothing.
    var headerUnsubscribe: (text: String, isActionable: Bool)? {
        guard showsUnsubscribe else { return nil }
        if isUnsubscribed { return ("Unsubscribed", false) }
        if let note = pendingHandOffNote { return (note, false) }
        return ("Unsubscribe", true)
    }

    // MARK: - Report abuse

    /// The tier BELOW unsubscribe (0.0.57): report the message to the operator
    /// who put it on the wire. Offered where unsubscribe deliberately is not —
    /// in spam contexts — because a dead unsubscribe is the signature of mail
    /// that was never a real list, and that is exactly when the abuse desk is
    /// the only remaining lever. Also offered outside a spam context: the user
    /// may want to report without filing.
    ///
    /// Single messages only (`isSingleMessage`): a report carries one message's
    /// raw bytes and headers, so there is nothing coherent to send for a
    /// multi-select. Suppressed on drafts and Fallen with the rest of the triage
    /// cluster — a vault-only message has no live copy to report on.
    var showsReportAbuse: Bool { showsTriage && isSingleMessage && count == 1 }

    /// Ellipsis because it opens a review sheet — reporting is never silent.
    var reportAbuseAction: (label: String, systemImage: String, help: String) {
        ("Report Spam…", "exclamationmark.shield",
         "Report this message to the mail host that sent it")
    }

    // MARK: - Count/scope-aware labels

    // MARK: - Labels

    /// The Label menu rides the triage cluster — so it collapses with it on
    /// drafts and Fallen mail (an unsent draft has no server copy to label,
    /// and vault-only mail has no live one).
    var showsAddToFolder: Bool { showsTriage && userFoldersAvailable }
    var addToFolderLabel: String { count > 1 ? "Add \(count) to Folder" : "Add to Folder" }

    var archiveLabel: String { count > 1 ? "Archive \(count)" : "Archive" }
    var trashLabel: String { count > 1 ? "Trash \(count)" : "Trash" }
    var moveLabel: String { count > 1 ? "Move \(count) to Folder" : "Move to Folder" }
    /// Un-delete: shown in place of Trash when the message is already trashed.
    var restoreLabel: String { count > 1 ? "Restore \(count)" : "Restore" }
    /// Fallen's restore verb — a hardlink-back, not an IMAP move (see
    /// `AppState.restoreFromFallen`), but the same wording as the Trash
    /// restore reads correctly in its own (disjoint) context.
    var restoreFallenLabel: String { count > 1 ? "Restore \(count) to Inbox" : "Restore to Inbox" }
    /// §2.4's second restore verb — back into the folder the message was
    /// vaulted from (the sidecar's `orig_folder`; falls back to Inbox when
    /// none is recorded). Same availability as `restoreFallenLabel`.
    var restoreOriginalLabel: String { count > 1 ? "Restore \(count) to Original Folder" : "Restore to Original Folder" }
    /// The permanent-delete escape hatch for other-client deletions haunting
    /// Fallen (BACKUPS.md §2.3): removes the vault copy + sidecar rows too.
    var deleteForeverLabel: String { count > 1 ? "Delete \(count) Forever" : "Delete Forever" }


    /// Reader verbs, worded the same however much they act on.
    enum ReaderVerb { case openInWindow, moveToFolder, addToFolder, archive, trash }

    /// The reader's label for a verb: always the bare verb. It used to name
    /// its target ("Open Thread in New Window", "Move Message to Folder"),
    /// which read wrong on a single email and added nothing on a thread
    /// (owner, 2026-10-04: just "Open in New Window").
    static func readerLabel(_ verb: ReaderVerb) -> String {
        switch verb {
        case .openInWindow: return "Open in New Window"
        case .moveToFolder: return "Move to Folder"
        case .addToFolder:  return "Add to Folder"
        case .archive:      return "Archive"
        case .trash:        return "Trash"
        }
    }
}
