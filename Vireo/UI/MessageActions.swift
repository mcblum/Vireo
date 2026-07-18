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
    let scope: Scope
    /// Selection size (list multi-select); 1 everywhere else.
    var count: Int = 1

    // MARK: - Collapses

    /// Drafts collapse to Edit / Discard + inspection: reply and triage verbs
    /// are meaningless or misleading on unsent mail.
    var showsDraftVerbs: Bool { isDraft }
    var showsReplyCluster: Bool { !isDraft }
    var showsTriage: Bool { !isDraft }

    // MARK: - State-toggling verbs

    /// Read/unread toggle. `markUnread` is the action the button performs.
    var readToggle: (label: String, systemImage: String, markUnread: Bool) {
        isUnread ? ("Mark as Read", "envelope.open", false)
                 : ("Mark as Unread", "envelope.badge", true)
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

    // MARK: - Count/scope-aware labels

    var archiveLabel: String { count > 1 ? "Archive \(count)" : "Archive" }
    var trashLabel: String { count > 1 ? "Trash \(count)" : "Trash" }
    var moveLabel: String { count > 1 ? "Move \(count) to Folder" : "Move to Folder" }
    /// Un-delete: shown in place of Trash when the message is already trashed.
    var restoreLabel: String { count > 1 ? "Restore \(count)" : "Restore" }

    /// Toolbar tooltips — scope names what the verb acts on.
    var archiveHelp: String { scope == .message ? "Archive message" : "Archive thread (e)" }
    var trashHelp: String { scope == .message ? "Trash message" : "Trash thread (#)" }
    var moveHelp: String { scope == .message ? "Move message to folder" : "Move thread to folder" }
}
