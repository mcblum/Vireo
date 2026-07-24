import SwiftUI

/// High-frequency sync progress, deliberately OUTSIDE AppState: mbsync reports
/// download progress at ~1% granularity (about a hundred updates on a big pull),
/// and a @Published on AppState invalidates every @EnvironmentObject observer —
/// sidebar, list, reader — on each tick. As its own object, only the small footer
/// views that declare it re-render; everything else stays quiet during a sync.
/// RootView injects it alongside AppState (`.environmentObject(state.syncActivity)`).
@MainActor
final class SyncActivity: ObservableObject {
    struct Progress: Equatable { var done: Int; var total: Int }
    @Published var progress: Progress?
    /// A long-running background pass the user would otherwise only feel as
    /// mystery slowness — the daily whole-index contact scan, a big screening
    /// pass. Shown in the list footer so "it's crunching" reads as temporary.
    @Published var backgroundWork: String?

    /// A bulk Purgatory restore in flight (BACKUPS.md §2.4), `nil` when idle.
    /// Its OWN field rather than sharing `progress` or `backgroundWork`: a
    /// DR-scale restore takes long enough that syncs land during it, and both
    /// need to be legible at once — `backgroundWork` is hidden while syncing,
    /// and `progress` belongs to the sync. Updated once per chunk.
    struct Restore: Equatable { var done: Int; var total: Int }
    @Published var restore: Restore?
}
