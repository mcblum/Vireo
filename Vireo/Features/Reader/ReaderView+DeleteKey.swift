import SwiftUI
import AppKit

extension ReaderView {
    // MARK: - Delete key (conversation selection)

    /// What Delete should do in the reader, given the acting selection. Pure
    /// decision seam for tests; the AppKit routing around it is manual-tested.
    enum DeleteKeyAction: Equatable { case none, confirmDiscardDraft, trashMessage }
    nonisolated static func deleteKeyAction(selected: ParsedMessage?,
                                            typingActive: Bool,
                                            composeOpen: Bool) -> DeleteKeyAction {
        guard !typingActive, !composeOpen, let m = selected else { return .none }
        return m.isDraft ? .confirmDiscardDraft : .trashMessage
    }

    /// Delete/forward-delete acts on the message singled out in the reader (the
    /// accent-highlighted conversation block, or a collapsed sub-message focus) —
    /// the same target the toolbar verbs act on: a draft asks to be discarded,
    /// anything else trashes message-scoped. A LOCAL key monitor because nothing
    /// in the reader pane is reliably first responder: clicking a block moves
    /// focus off the message list's NSTableView (which owns the list's keyboard
    /// triage) into the hosting view / WKWebView, where key events previously
    /// died. Scoped hard — only this reader's window, only bare delete keys,
    /// never while a text field or the composer is up, and only when a message
    /// is singled out; otherwise the event passes through untouched, so the
    /// list's Delete/triage behavior is unchanged.
    func installDeleteMonitor() {
        guard deleteMonitor == nil else { return }
        deleteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Esc first — ⌘F dismissal is window-level chrome, checked before
            // the reader's selection-scoped Delete handling.
            if handleEscapeKey(event) { return nil }
            return handleDeleteKey(event)
        }
    }

    /// ⌘F Esc routing — AppKit-level, because SwiftUI's `.onExitCommand` on
    /// the find field only fires while the FIELD itself has key focus, and
    /// proved unreliable even then (owner live test 2026-07-20: Esc left the
    /// bar's paints up). With focus on a conversation block, the toolbar, or
    /// the hosting view, the keypress previously died in the responder chain
    /// and NOTHING closed the bar. This monitor catches every Esc in the main
    /// window while the bar is visible and lands it in the ONE close routine
    /// (`ReaderFindModel.dismiss` — the same routine the ✕ Done button and
    /// the display-change hooks invoke), then consumes the event.
    ///
    /// Scope, deliberately hard: main reader only (standalone windows never
    /// mount the bar), this window's events only (sheets/alerts are their own
    /// windows and pass through), bare Esc only (⌘./modifiers pass through),
    /// never while compose is up (compose opening already dismissed the bar;
    /// its editors own their Esc). Menu tracking runs its own event loop, so
    /// menus still close on Esc before this monitor ever sees the key. While
    /// the bar is visible, Esc means "done finding" EVERYWHERE in the window
    /// — including the find field and the list's search field — the
    /// predictable Mail-style reading of the key. `.onExitCommand` stays on
    /// the field as a belt; `dismiss()` is equality-guarded, so both firing
    /// is a no-op.
    private func handleEscapeKey(_ event: NSEvent) -> Bool {
        guard !isWindow else { return false }
        guard Int(event.keyCode) == 53 else { return false }   // Esc
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
        guard let window = hostWindow, event.window === window else { return false }
        guard state.readerFind.isVisible, state.composeDraft == nil else { return false }
        state.readerFind.dismiss()
        return true
    }

    private func handleDeleteKey(_ event: NSEvent) -> NSEvent? {
        let code = Int(event.keyCode)
        guard code == 51 || code == 117 else { return event }   // delete / forward-delete
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return event }
        guard let window = hostWindow, event.window === window else { return event }
        let target = selectedMessage                            // toolbar's single-message target
        switch Self.deleteKeyAction(selected: target,
                                    typingActive: window.firstResponder is NSText,
                                    composeOpen: state.composeDraft != nil) {
        case .none:
            return event
        case .confirmDiscardDraft:
            draftToDiscard = target
        case .trashMessage:
            if let m = target {
                // Mirror the toolbar's message-scoped trash exactly.
                state.trash(messageID: m.id)
                advancePastCurrent()
            }
        }
        return nil   // handled — don't let it fall through to the list
    }
}
