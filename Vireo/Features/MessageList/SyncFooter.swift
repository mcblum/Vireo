import SwiftUI

/// The bottom layout's footer relocation: the list publishes its footer inputs
/// up this preference and RootView.stackedDetail hosts the SyncFooter at the
/// WINDOW bottom (below the reader) — the status-bar position every
/// bottom-preview client uses. The closure is excluded from equality so
/// per-body closure identity never churns the ancestor.
struct ListFooterPreference: Equatable {
    var messageCount = 0
    var isCapped = false
    var isLoadingAll = false
    var onLoadAll: () -> Void = {}
    static func == (a: Self, b: Self) -> Bool {
        a.messageCount == b.messageCount && a.isCapped == b.isCapped
            && a.isLoadingAll == b.isLoadingAll
    }
    struct Key: PreferenceKey {
        static let defaultValue: ListFooterPreference? = nil
        static func reduce(value: inout ListFooterPreference?, nextValue: () -> ListFooterPreference?) {
            value = value ?? nextValue()
        }
    }
}

/// Bottom bar: a determinate sync bar (while pulling) over a row with the sync
/// status on the left and the message total on the right. Split out of
/// MessageListView so the high-frequency SyncActivity progress ticks (~100 per
/// big pull) re-render only this small view — the list body never reads them.
/// Internal (not private): RootView.stackedDetail re-hosts it at the window
/// bottom in the bottom reading-pane layout (see ListFooterPreference).
struct SyncFooter: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var syncEngine: SyncEngine
    @EnvironmentObject var syncActivity: SyncActivity
    let messageCount: Int
    let isCapped: Bool
    /// "Load all" was clicked and the uncapped reload hasn't committed yet — the
    /// pill's spot shows a spinner so the click visibly does something.
    let isLoadingAll: Bool
    @Binding var loadAll: Bool

    /// Only surface a numeric sync progress bar/count for a substantial pull. Routine
    /// background syncs — a spam/trash message or two arriving, a flag change — are just
    /// a quiet spinner, not a "Synced 1/1" flash the user doesn't care about.
    private static let syncProgressThreshold = 25

    /// The same idea for bulk Fallen restores (BACKUPS.md §2.4): a
    /// right-clicked three-message restore is over before the eye reaches the
    /// footer, so only a substantial job — the DR case this UI exists for —
    /// takes over the row.
    private static let restoreProgressThreshold = 25

    /// What the footer's status slot leads with. The slot holds exactly ONE
    /// thing: before 0.0.79 a background pass rendered *beside* the sync line,
    /// so an idle mailbox showed "Last synced 2 minutes ago" and a second
    /// spinner reading "Screening senders…" side by side — two status items
    /// competing in a caption-sized row.
    ///
    /// Precedence: a bulk restore is the longest, user-initiated job and always
    /// wins. An active sync outranks a background pass — the pass is the
    /// quieter, longer-running one and reads fine as "later". Otherwise a
    /// background pass REPLACES the sync line rather than crowding in beside it
    /// — unless sync is STUCK (`SyncEngine.isStalled`): "no mail is arriving"
    /// is the one thing a routine "Screening senders…" must never cover.
    /// Pure, so FooterStatusLeadTests can pin it.
    enum StatusLead: Equatable { case restore, loadingAll, backgroundWork, sync }

    nonisolated static func statusLead(restoring: Bool, loadingAll: Bool,
                                       syncing: Bool, backgroundWork: Bool,
                                       stalled: Bool = false) -> StatusLead {
        if restoring { return .restore }
        // User-initiated and immediate: they just clicked "Load all" and need
        // to see the click land.
        if loadingAll { return .loadingAll }
        if backgroundWork && !syncing && !stalled { return .backgroundWork }
        return .sync
    }

    /// The footer's one spinner: a mini ProgressView and a line of text. Every
    /// transient state reuses it and only the words change.
    private func spinnerLine(_ text: String) -> some View {
        HStack(spacing: 5) {
            ProgressView().controlSize(.mini)
            Text(text)
        }
        .foregroundStyle(.secondary)
    }

    /// A bulk restore big enough to show, if one is running.
    private var activeRestore: SyncActivity.Restore? {
        guard let r = syncActivity.restore, r.total >= Self.restoreProgressThreshold else { return nil }
        return r
    }

    var body: some View {
        VStack(spacing: 5) {
            // A bulk restore owns the bar slot while it runs: it's the longer,
            // user-initiated job, and it's the one you'd quit the app over.
            if let r = activeRestore {
                ProgressView(value: Double(min(r.done, r.total)), total: Double(max(r.total, 1)))
                    .progressViewStyle(.linear)
            } else if syncEngine.status == .syncing, let p = syncActivity.progress, p.total >= Self.syncProgressThreshold {
                ProgressView(value: Double(min(p.done, p.total)), total: Double(p.total))
                    .progressViewStyle(.linear)
            }
            HStack(spacing: 8) {
                switch Self.statusLead(restoring: activeRestore != nil,
                                       loadingAll: isLoadingAll,
                                       syncing: syncEngine.status == .syncing,
                                       backgroundWork: syncActivity.backgroundWork != nil,
                                       stalled: syncEngine.isStalled) {
                case .restore:
                    if let r = activeRestore { restoreStatusLine(r) }
                case .loadingAll:
                    spinnerLine("Loading all messages…")
                case .backgroundWork:
                    if let work = syncActivity.backgroundWork { spinnerLine(work) }
                case .sync:
                    syncStatusLine
                }
                Spacer(minLength: 8)
                // Hide the count while syncing or restoring — that line owns this
                // row then, and a partially-indexed count is misleading noise.
                if messageCount > 0, syncEngine.status != .syncing, activeRestore == nil {
                    Text("\(messageCount.formatted()) messages").monospacedDigit()
                }
                // Lift the newest-N cap for this view so the whole timeline is in context
                // (e.g. after clearing a search). Right-justified pill, only when capped.
                if isCapped, syncEngine.status != .syncing {
                    TextPillButton(title: "Load all", tint: Theme.accent, filled: true) { loadAll = true }
                }
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        // Taller by the sidebar's floating bottom inset so the top divider meets
        // the sidebar's Settings row (see Theme.sidebarBottomInset).
        .frame(height: Theme.bottomBarHeight + Theme.sidebarBottomInset)
    }

    /// "Restoring 12,340 of 100,000 · Stop" — a bulk Fallen restore in
    /// flight. Stop just ends the run; the work queue is durable, so stopping
    /// and quitting are the same thing and either resumes on next launch.
    @ViewBuilder private func restoreStatusLine(_ r: SyncActivity.Restore) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("Restoring \(r.done.formatted()) of \(r.total.formatted())").monospacedDigit()
            TextPillButton(title: "Stop", tint: Theme.accent) { state.stopFallenRestore() }
        }
    }

    /// What the stuck-sync line says. Deliberately names the only thing that
    /// helps: a stuck pass can't be retried from here (a new sync would queue
    /// behind it), so there is no Retry pill to offer.
    /// Nonisolated (computed) so FooterStatusLeadTests can pin the wording.
    nonisolated static var stalledMessage: String {
        "Sync is stuck. Quit and reopen Vireo to get mail moving again."
    }
    nonisolated static var stalledHelp: String {
        "A sync has made no progress for \(Int(SyncStallMonitor.threshold / 60)) minutes, "
            + "so new mail isn't arriving and nothing queued behind it can run. "
            + "Quitting and reopening Vireo restarts it. The log (Settings ▸ Logs) names where it stopped."
    }

    @ViewBuilder private var syncStatusLine: some View {
        if syncEngine.isStalled {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(Self.stalledMessage).lineLimit(1)
            }
            .help(Self.stalledHelp)
        } else {
            liveSyncStatusLine
        }
    }

    @ViewBuilder private var liveSyncStatusLine: some View {
        switch syncEngine.status {
        case .syncing:
            // Numeric count only for substantial pulls; routine background syncs stay a
            // quiet spinner (no "Synced 1/1" for a stray spam/trash message).
            if let p = syncActivity.progress, p.total >= Self.syncProgressThreshold {
                Text("Synced \(p.done.formatted())/\(p.total.formatted())")
            } else {
                HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Syncing…") }
            }
        case .failed(let message):
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("Sync failed: \(message)").lineLimit(1)
                TextPillButton(title: "Retry", tint: Theme.accent) { state.refreshMail() }
            }
            // The single caption line truncates real errors — the tooltip carries
            // the whole message.
            .help("Sync failed: \(message)")
        case .idle:
            if let last = syncEngine.lastSyncDate {
                LastSyncedLabel(date: last)
            }
        }
    }

    /// "Synchronized just now" right after a sync, then "Last synced 2 minutes ago".
    /// `now` is a parameter so tests can pin the wording.
    nonisolated static func syncedLabel(_ date: Date, now: Date = Date()) -> String {
        let elapsed = now.timeIntervalSince(date)
        guard elapsed >= 12 else { return "Synchronized just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return "Last synced " + f.localizedString(for: date, relativeTo: now)
    }
}

/// The idle footer line: a green check and "Last synced 2 minutes ago".
///
/// The relative time is only as true as its last render. A `TimelineView`
/// re-renders it each minute, but that schedule is not guaranteed to run
/// while the window is covered or the app is in the background — so on
/// coming back to Vireo the line could still read what it read when you left
/// ("16 minutes ago", hours later). Normally the next sync repaints it within
/// the minute; when sync was stuck, nothing did. So it also re-renders the
/// moment the app comes forward or a window is uncovered.
private struct LastSyncedLabel: View {
    let date: Date
    /// Bumped to rebuild the timeline (and so recompute the text) on demand.
    @State private var refreshTick = 0

    var body: some View {
        // Re-render each minute so the relative time stays current.
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green.opacity(0.7))
                Text(SyncFooter.syncedLabel(date))
            }
        }
        .id(refreshTick)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshTick &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in
            refreshTick &+= 1
        }
    }
}
