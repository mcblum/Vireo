import Foundation

/// Which visible rows an incoming `MailEvent` should veil IMMEDIATELY — the
/// event-driven twin of the keypress `dismiss()` veil (0.0.64).
///
/// The keypress paths veil at click time, but every OTHER publisher of the
/// canonical triage verbs — the workflow arrival pass, "Run Workflow ▸",
/// MCP retroactive apply, a reminder pipeline — used to leave its rows
/// visible until the next full re-query landed. The verbs already publish
/// `.outcome`/`.spamDecision` the moment they act (DESIGN.md's pub-sub
/// contract), so the list subscribes and veils the affected rows NOW; the
/// existing veil lifecycle (reload reconcile keeps a veiled row hidden until
/// its tag commits, `.undone` un-veils, query changes clear) is unchanged.
///
/// Scope rules, deliberate:
///  - every `.outcome` kind veils — archived / trashed / moved all REMOVE
///    mail from the view it's sitting in (the kinds are defined as "a message
///    left the inbox another way"),
///  - a spam decision veils only when it IS spam — not-spam restores
///    visibility, never removes it,
///  - `.undone` is the caller's separate un-veil path, `.purged` flows
///    (Empty Folder, Delete Forever) already dismiss explicitly at their
///    confirmation point.
///
/// Pure so tests pin it. Ids are thread ROW ids (`ThreadSummary.id`, the
/// thread's top message id): a sub-message acted on alone doesn't hide its
/// parent row — the row still has mail in the view; the reload settles it.
enum ListEventVeil {
    static func rowIDs(for event: MailEvent, displayedRowIDs: [String]) -> [String] {
        let acted: Set<String>
        switch event {
        case .outcome(let outcome):
            acted = Set(outcome.messageIDs)
        case .spamDecision(let messageIDs, _, let isSpam, _, _) where isSpam:
            acted = Set(messageIDs)
        default:
            return []
        }
        guard !acted.isEmpty else { return [] }
        return displayedRowIDs.filter { acted.contains($0) }
    }
}
