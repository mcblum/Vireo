import Foundation

/// Which assistant-badge kinds are worth a mark beside a message-list row.
///
/// Design pass (0.0.76): repeated "Trusted"/"OK" text pills read as noise
/// across a full mailbox — nearly every message got a capsule, and what it
/// actually meant (an authenticated sender? a known contact? an AI
/// assessment?) wasn't obvious at a glance. Routine outcomes now draw NOTHING
/// in the list; the full verdict is still one click away — the reader's
/// assistant strip, and the Assistant panel's per-message detail
/// (`AssistantMessageDetailView`) and activity feed (`AssistantActivityView`)
/// — for anyone who wants the precise story. Only EXCEPTIONS — states that ask
/// the user to look — keep a mark in the list.
///
/// Pure and static so the noise-reduction rule is unit-testable independent of
/// the view (STYLEGUIDE ▸ "extract logic into testable pure functions").
enum BadgePolicy {
    /// Whether `kind` draws a mark beside a list row's subject.
    /// `.ok`/`.trusted` are routine — no mark. `.summaryOnly` never had a
    /// verdict to show (a body-preview snippet, not an AI assessment) — no
    /// mark either, same as always. Everything else — an exception worth
    /// flagging, or a live in-progress state — keeps showing one.
    static func shouldShowInList(_ kind: AssistantBadge.Kind) -> Bool {
        switch kind {
        case .ok, .trusted, .summaryOnly:
            return false
        case .wouldFlag, .spam, .error, .summarized, .queued, .working:
            return true
        }
    }
}
