import Foundation

/// The per-sync / per-triage list signals, on their own ObservableObject
/// (#13; DESIGN.md "AppState stays spare", rule 2).
///
/// `inboxVersion` bumps on every index pass that changed something and after
/// every triage verb; `mailArrived` on every pass that indexed new mail. As
/// `@Published` on AppState, each bump invalidated every view holding the
/// root store wholesale (69 declarations, ARCHITECTURE-REVIEW-2026-10 §2.4)
/// right as a sync finished — while only three views read them: the message
/// list (re-query), the sidebar (folder rescan + badge recount) and the reader
/// (refresh the open thread). Those three observe this object; everything
/// else stops re-rendering per sync.
///
/// AppState keeps `inboxVersion` / `mailArrived` as plain forwarders, so the
/// writers (`inboxVersion += 1`, the engines' `bumpInboxVersion` hooks) and
/// pull readers (the MCP `sync_now` tool, `reloadKey`) are unchanged.
@MainActor
final class MailTicker: ObservableObject {
    /// Bump → the message list reloads (triage OR new mail).
    @Published var inboxVersion = 0
    /// Bump ONLY when sync indexes new mail — lets the list tell "new mail"
    /// (whole re-query) from "you triaged" (reconcile just the touched threads).
    @Published var mailArrived = 0
}
