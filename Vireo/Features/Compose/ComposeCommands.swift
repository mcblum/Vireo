import SwiftUI

/// Message ▸ Insert Template (0.0.55): routes to the ACTIVE composer via
/// AppState.requestedTemplateInsertID (key-window guard on the consumer side —
/// panel and pop-out windows both host ComposeView).
struct InsertTemplateMenu: View {
    @ObservedObject var state: AppState
    // Observed directly — AppState's `composeDraft`/`windowedDrafts`
    // forwarders are non-published (see ComposeModel).
    @ObservedObject var compose: ComposeModel
    var body: some View {
        Menu("Insert Template") {
            ForEach(state.templates) { tpl in
                Button(tpl.name) { state.requestedTemplateInsertID = tpl.id }
            }
        }
        .disabled(state.templates.isEmpty ||
                  (compose.composeDraft == nil && compose.windowedDrafts.isEmpty))
    }
}

/// Message ▸ Edit as HTML (0.0.81): hands the open draft's body to the
/// source/preview editor, for a designed message the compose vocabulary can't
/// express. Routes like Insert Template — the composer in the KEY window
/// consumes the token. Absent while a draft is already in HTML mode: that
/// editor carries its own way back.
struct EditAsHTMLButton: View {
    @ObservedObject var state: AppState
    // Observed directly — AppState's `composeDraft`/`windowedDrafts`
    // forwarders are non-published (see ComposeModel).
    @ObservedObject var compose: ComposeModel
    private var openDraftIsHTML: Bool {
        (compose.composeDraft?.isHTMLMode ?? false)
            || compose.windowedDrafts.values.contains { $0.isHTMLMode }
    }
    var body: some View {
        Button("Edit as HTML") { state.requestedEditAsHTMLToken = UUID() }
            .disabled((compose.composeDraft == nil && compose.windowedDrafts.isEmpty) || openDraftIsHTML)
    }
}

/// Message ▸ Add Mailing List (0.0.69) — the browsable path to lists (the
/// Insert Template routing exactly): grouped by folder like the Settings
/// pane, chip lands in the active composer's To field. Observes the STORE
/// (lists live on MailingListStore, not AppState) so the menu stays current.
struct AddMailingListMenu: View {
    @ObservedObject var state: AppState
    @ObservedObject var lists: MailingListStore
    // Observed directly — AppState's `composeDraft`/`windowedDrafts`
    // forwarders are non-published (see ComposeModel).
    @ObservedObject var compose: ComposeModel
    var body: some View {
        Menu("Add Mailing List") {
            ForEach(lists.lists.filter { $0.folder == nil }) { list in
                Button(list.name) { state.requestedMailingListInsertID = list.id }
            }
            ForEach(lists.folders, id: \.self) { folder in
                Menu(folder) {
                    ForEach(lists.lists.filter { $0.folder == folder }) { list in
                        Button(list.name) { state.requestedMailingListInsertID = list.id }
                    }
                }
            }
        }
        .disabled(lists.lists.isEmpty ||
                  (compose.composeDraft == nil && compose.windowedDrafts.isEmpty))
    }
}
