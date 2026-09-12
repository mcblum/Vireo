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
///  - an `.outcome` veils only when the message actually LEFT the view —
///    archived / trashed / moved always do. **Labelling does not** (0.0.74):
///    applying a label is additive, so a labelled row must stay exactly where
///    it is. Removing a label empties the view only when the view IS that
///    label. `Outcome.removesRow(fromFolderPath:)` owns that decision so no
///    caller branches on the kind itself,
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
    /// `viewingFolderPath` is the notmuch path of the folder currently on
    /// screen, when the view IS a folder — only a label removal needs it.
    static func rowIDs(for event: MailEvent, displayedRowIDs: [String],
                       viewingFolderPath: String? = nil) -> [String] {
        let acted: Set<String>
        switch event {
        case .outcome(let outcome):
            guard outcome.removesRow(fromFolderPath: viewingFolderPath) else { return [] }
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
