import Foundation
import Combine

/// Message-selection state — the list's selected rows, the reader's sub-message
/// focus, and the reveal/advance request ticks — isolated from AppState (the
/// SearchFieldModel / SyncActivity pattern): `selectedMessageIDs` publishes on
/// EVERY click and arrow-key step, and with it `@Published` on the root store
/// each keystroke of navigation invalidated all ~40 AppState observers in the
/// window. Only the views that genuinely REACT to selection observe this model
/// (message list, reader, menu commands, the workflow-activity context scope);
/// AppState keeps non-published forwarders so pull readers — triage verbs, the
/// MessageActions oracle inputs, export/reply intents — are unchanged.
///
/// Composite intents that also touch AppState-owned state stay on AppState
/// (`selectThread` clears the Query Workbench; `revealMessage` may switch the
/// sidebar) and write through here.
@MainActor
final class SelectionModel: ObservableObject {
    /// Multi-selection of thread rows (⌘-click, ⇧-click, ⌘A). Drives the list
    /// highlight and bulk triage.
    @Published var selectedMessageIDs: Set<Message.ID> = []

    /// The single open message — the reader opens one only when exactly one row
    /// is selected. Setting it replaces the whole selection (keeps existing
    /// single-selection call sites working).
    var selectedMessageID: Message.ID? {
        get { selectedMessageIDs.count == 1 ? selectedMessageIDs.first : nil }
        set { selectedMessageIDs = newValue.map { [$0] } ?? [] }
    }

    /// The ACTIVE message *within* the open thread (so you can reply to a
    /// non-latest message); nil = the conversation as a whole. Set by clicking a
    /// sub-message in an expanded thread (the reader jumps to it — the
    /// conversation itself always shows whole, 2026-10-02) or a block in the
    /// reader's conversation; cleared by selecting a thread.
    @Published var focusedMessageID: Message.ID?

    /// Bump to ask the message list to scroll to + open the current selection.
    @Published var revealTick = 0

    /// Bump to ask the message list to advance the selection to the message AFTER the
    /// given thread — used when triage (delete / spam / archive / move) happens from the
    /// reader, which doesn't know the list order. Keeps triage flowing to the next
    /// message (in both the list and the reader) instead of dumping you on empty.
    @Published var advanceTick = 0
    private(set) var advancePastThreadID: String?
    func advanceSelection(pastThreadID id: String) { advancePastThreadID = id; advanceTick += 1 }
}
