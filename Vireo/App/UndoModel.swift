import Foundation
import Combine

/// Undo bookkeeping — the stack of reversible ops and the list's "· Undo"
/// toast — isolated from AppState (the SearchFieldModel / SyncActivity
/// pattern): a push lands on EVERY reversible triage verb and the toast
/// replaces on every gesture, and with these `@Published` on the root store
/// each delete invalidated all ~40 AppState observers in the window. Only the
/// views that actually react observe this model (the Edit ▸ Undo menu item and
/// the message list's toast overlay).
///
/// The STATE lives here; the INTENT stays on AppState: `undo()` still consults
/// `pendingSends.canUndo` first (⌘Z right after Send means "stop that email")
/// and hands popped ops to `TriageEngine.applyInverse`. The engine records via
/// its `pushUndo` hook, which points at `push(_:)`.
@MainActor
final class UndoModel: ObservableObject {
    /// Undo stack of reversible mailbox operations (most recent last), recorded by the
    /// mail-event subscriber (through TriageEngine's `pushUndo` hook) and replayed by
    /// `AppState.undo()`. In-memory / session-only and capped — server state can drift
    /// across launches, so cross-launch undo is out.
    @Published private(set) var stack: [UndoableOperation] = []

    /// The most recent op, surfaced as the list's "· Undo" toast. Cleared when the toast
    /// is dismissed or times out; the op stays on `stack` for ⌘Z regardless.
    @Published var toast: UndoableOperation?

    /// A transient failure notice ("Couldn't apply — …") sharing the toast slot.
    /// Ops must never end in silence: a triage verb whose capture finds nothing
    /// even after the sync-chain retry says so here instead of no-op'ing
    /// invisibly (field find 2026-07-22: Not Spam on a phone-deleted message).
    struct Notice: Identifiable, Equatable {
        let id = UUID()
        let text: String
    }
    @Published var notice: Notice?

    /// Surface a failure notice (replaces any current one — newest wins).
    func showNotice(_ text: String) { notice = Notice(text: text) }

    private let stackLimit = 20

    /// A reversible mailbox op is available (a held send is AppState's concern).
    var canUndo: Bool { !stack.isEmpty }

    /// Push an op onto the (capped) stack and surface it as the list toast.
    /// Grouped (workflow) ops MERGE into their group's existing entry of the
    /// same kind — a 50-message firing is one stack slot, not 50 (the cap
    /// would otherwise silently truncate the batch) — and never toast: the
    /// user isn't mid-gesture; the activity log is their receipt.
    func push(_ op: UndoableOperation) {
        guard !op.messageIDs.isEmpty else { return }
        if let gid = op.groupID {
            if let i = stack.lastIndex(where: { $0.groupID == gid && $0.kind == op.kind }) {
                stack[i].merge(op)
                return
            }
            appendCapped(op)
            return
        }
        appendCapped(op)
        toast = op
    }

    /// Pop the most recent op — plus, when it's grouped, the REST of its group
    /// (a workflow firing that produced ops of different kinds still reverses
    /// as one gesture) — clearing the toast. Empty when there's nothing to undo.
    func popForUndo() -> [UndoableOperation] {
        guard let op = stack.popLast() else { return [] }
        var ops = [op]
        if let gid = op.groupID {
            while let i = stack.lastIndex(where: { $0.groupID == gid }) {
                ops.append(stack.remove(at: i))
            }
        }
        toast = nil
        return ops
    }

    /// Append + enforce the cap — the ONE place the cap logic lives.
    private func appendCapped(_ op: UndoableOperation) {
        stack.append(op)
        if stack.count > stackLimit { stack.removeFirst(stack.count - stackLimit) }
    }
}
