import Foundation

/// An outgoing message held for a short undo window before SMTP fires (see
/// `AppState.queueSend`). The composer closes the moment Send is clicked; this
/// object is the send's presence until the mail is actually on the wire — the
/// draft stays alive inside it so Undo can reopen the composer with everything
/// intact. Multiple can be in flight (one per draft).
///
/// A send can also be DRAFTLESS — a message the app assembled without a
/// composer session (the invite bar's RSVP reply). Same hold, same toast, same
/// Undo; there's just no draft to reopen, so Undo/failure run the `onUndone` /
/// `onFailure` hooks instead (the RSVP path uses them to clear its recorded
/// response, so the bar honestly returns to unanswered).
@MainActor
final class PendingSend: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case counting   // undo window open; SMTP hasn't fired
        case sending    // SMTP in flight — too late to undo
        case sent       // delivered; the toast shows a brief confirmation then fades
    }

    nonisolated let id: UUID          // == draft.id when there is a draft
    /// nil = a draftless send (see the type doc) — Undo cancels, nothing reopens.
    let draft: ComposeDraft?
    let outgoing: Mailer.Outgoing
    let account: Account
    /// When the hold expires and SMTP fires.
    let fireDate: Date
    /// For an RSVP send: the invite UID it answers. Lets a changed response
    /// within the hold replace the still-counting send instead of stacking a
    /// second reply behind it.
    let calendarUID: String?
    /// Draftless sends only: run when Undo cancels the hold.
    var onUndone: (() -> Void)?
    /// Draftless sends only: run when the send fails (the composer reopen path
    /// doesn't exist without a draft).
    var onFailure: ((String) -> Void)?
    /// This hold is a SCHEDULED fire (Send Later, 0.0.55) — its failure parks
    /// the draft back in the Scheduled nest instead of reopening a composer
    /// into an unattended session. Carried on the pending itself because the
    /// draft's `scheduledAt` was already claimed (cleared + persisted) at fire
    /// time — the crash-safe ordering that prevents a relaunch double-send.
    let isScheduledFire: Bool
    @Published var phase: Phase = .counting
    /// Why opening this draft from the list/reader did nothing while it's
    /// held or in flight (see `AppState.editDraft`). Rendered by SendToast in
    /// the window-level send slot, so it shows in every layout — the list
    /// column's notice overlay is gone when only the reader is visible.
    @Published var editBlockedNotice: UndoModel.Notice?
    /// The hold timer; cancelled by Undo and by the quit-flush.
    var countdown: Task<Void, Never>?

    init(draft: ComposeDraft, outgoing: Mailer.Outgoing, account: Account, fireDate: Date,
         isScheduledFire: Bool = false) {
        self.id = draft.id
        self.draft = draft
        self.outgoing = outgoing
        self.account = account
        self.fireDate = fireDate
        self.calendarUID = nil
        self.isScheduledFire = isScheduledFire
    }

    /// A draftless send (RSVP replies) — no composer session behind it.
    init(outgoing: Mailer.Outgoing, account: Account, fireDate: Date, calendarUID: String? = nil) {
        self.id = UUID()
        self.draft = nil
        self.outgoing = outgoing
        self.account = account
        self.fireDate = fireDate
        self.calendarUID = calendarUID
        self.isScheduledFire = false
    }

    /// Undo is only honored while the hold is still counting down.
    var canUndo: Bool { phase == .counting }

    /// Whole seconds left on the hold, for the toast's countdown text. Never
    /// negative; rounds up so the label starts at the full hold and "1s" is the
    /// last thing shown before the send fires.
    func secondsRemaining(now: Date = Date()) -> Int {
        max(0, Int(fireDate.timeIntervalSince(now).rounded(.up)))
    }
}
