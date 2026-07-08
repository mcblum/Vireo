import Foundation

/// An outgoing message held for a short undo window before SMTP fires (see
/// `AppState.queueSend`). The composer closes the moment Send is clicked; this
/// object is the send's presence until the mail is actually on the wire — the
/// draft stays alive inside it so Undo can reopen the composer with everything
/// intact. Multiple can be in flight (one per draft).
@MainActor
final class PendingSend: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case counting   // undo window open; SMTP hasn't fired
        case sending    // SMTP in flight — too late to undo
        case sent       // delivered; the toast shows a brief confirmation then fades
    }

    nonisolated let id: UUID          // == draft.id
    let draft: ComposeDraft
    let outgoing: Mailer.Outgoing
    let account: Account
    /// When the hold expires and SMTP fires.
    let fireDate: Date
    @Published var phase: Phase = .counting
    /// The hold timer; cancelled by Undo and by the quit-flush.
    var countdown: Task<Void, Never>?

    init(draft: ComposeDraft, outgoing: Mailer.Outgoing, account: Account, fireDate: Date) {
        self.id = draft.id
        self.draft = draft
        self.outgoing = outgoing
        self.account = account
        self.fireDate = fireDate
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
