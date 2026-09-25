import Foundation
import Combine

/// Compose/draft state — the open panel draft, the minimized "pill" tray, and
/// drafts popped out into their own windows — isolated from AppState (the
/// SelectionModel / UndoModel pattern): reopening a minimized draft pill
/// measured 500–620ms of main-thread blocking because `composeDraft` was
/// `@Published` on the root store. Setting it fired `AppState.objectWillChange`,
/// which re-evaluated every AppState observer in the window — the message
/// list, the search bar's overflow menu, the reader and its More-actions
/// menu — none of which display anything that changed; SwiftUI then rebuilt
/// those menus' item lists during layout. Only the views that genuinely
/// REACT to compose state observe this model; AppState keeps non-published
/// forwarders so pull readers (menu enable/disable checks, MCPTools,
/// OutboxEngine, UnsubscribeEngine) are unchanged.
@MainActor
final class ComposeModel: ObservableObject {
    /// The compose draft currently shown in the panel (nil = panel closed).
    @Published var composeDraft: ComposeDraft? {
        didSet { if let d = composeDraft { onDraftSet?(d) } }
    }

    /// Drafts the user minimized — kept intact so they can browse and reopen.
    @Published var minimizedDrafts: [ComposeDraft] = []

    /// Drafts that have been popped out into their own window (no pill while open).
    @Published var windowedDrafts: [UUID: ComposeDraft] = [:] {
        didSet { windowedDrafts.values.forEach { onDraftSet?($0) } }
    }

    /// AppState's autosave hook (`observeDraftForAutosave`), wired once at
    /// AppState init. A closure rather than a back-reference to AppState —
    /// this model has no AppState dependency of its own, same as UndoModel's
    /// `pushUndo` hook.
    var onDraftSet: ((ComposeDraft) -> Void)?
}
