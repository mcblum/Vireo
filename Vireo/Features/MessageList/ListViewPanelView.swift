import SwiftUI

/// The View chip's popover content: `ListViewPanel`'s rows in a `MenuPanel`.
/// Observes `AppState` itself (passed in, not from the environment) so the
/// open panel re-renders the moment a pick changes the filters or the sort.
/// Picks write the same `state.listFilters` / `state.sortNewestFirst` the
/// NSMenu toggles did — behaviour unchanged, only the drawing moved.
struct ListViewPanelView: View {
    @ObservedObject var state: AppState

    var body: some View {
        MenuPanel(sections: ListViewPanel.sections(filters: state.listFilters,
                                                   newestFirst: state.sortNewestFirst)) { id in
            guard let action = ListViewPanel.action(for: id) else { return }
            let next = ListViewPanel.apply(action, filters: state.listFilters,
                                           newestFirst: state.sortNewestFirst)
            if next.filters != state.listFilters { state.listFilters = next.filters }
            if next.newestFirst != state.sortNewestFirst { state.sortNewestFirst = next.newestFirst }
        }
    }
}
