import Foundation

/// Pure decisioning seams for the assistant pipeline's correctness guards —
/// the rules that keep the spam-feedback loop closed:
///
///  - a USER decision is inviolable (no automatic verdict may overwrite it),
///  - one classification per MESSAGE, not per file (Gmail keeps 2+ copies),
///  - the persisted verdict store is the durable watermark (notmuch tags die
///    with a maildir re-download).
///
/// All statics here are pure and `nonisolated` so they're testable without an
/// AppState harness (see AssistantGuardTests).
extension AppState {

    // MARK: - User decisions are inviolable (notmuch side)

    /// Selector for an `llm-*` tag write. An AUTOMATIC verdict must never
    /// overwrite a user decision, so it carries `and not tag:llm-user` — the
    /// write silently no-ops on any message the user has ruled on. A USER
    /// decision writes unconditionally (it IS the ground truth being recorded).
    nonisolated static func llmTagSelector(messageID mid: String, userDecided: Bool) -> String {
        let base = NotmuchClient.idTerm(mid)
        return userDecided ? base : "\(base) and not tag:llm-user"
    }
}
