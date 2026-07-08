import Foundation
import Combine

/// The LIVE search-field text, isolated from AppState so a keystroke
/// re-renders only the views that actually observe it — the search bar and
/// its dropdown — instead of every AppState observer in the window (sidebar,
/// list, reader). Same isolation as SyncActivity (the 0.0.16 lesson), applied
/// to typing: with `searchText` @Published on AppState, each character
/// invalidated the whole window's view tree before it could even echo.
///
/// AppState reads/writes it through its `searchText` proxy, so programmatic
/// code is unchanged; the query layer only ever sees the debounced text
/// (`AppState.debouncedSearchText`). RootView injects this alongside AppState.
@MainActor
final class SearchFieldModel: ObservableObject {
    @Published var text: String = "" {
        didSet { onChange?(text) }
    }
    /// AppState's debounce hook (set once in init). Synchronous on purpose:
    /// programmatic setters rely on schedule-then-commitNow ordering.
    var onChange: ((String) -> Void)?
}
