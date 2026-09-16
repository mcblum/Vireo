import Foundation
import Combine

/// Posted by `AppState.observeDraftForAutosave` after each debounced autosave
/// attempt. A plain `NotificationCenter` signal on purpose — the Telemetry
/// crash-flag precedent (`App/Telemetry.swift`) — rather than a new
/// `@Published` on AppState (DESIGN.md "AppState stays spare": this is
/// per-keystroke-adjacent churn, and only the one open composer cares).
/// `userInfo`: `"draftID": UUID` always; then either `"empty": true` (the
/// debounce fired but there was nothing to save — the draft went back to
/// blank) or `"success": Bool` (+ `"date": Date"` on success).
extension Notification.Name {
    static let composeDraftDidSave = Notification.Name("VireoComposeDraftDidSave")
}

/// Composer-local view model surfacing autosave state in the top bar
/// (design review, 0.0.76: "I don't see a 'Saved to Drafts' state... users
/// should feel confident leaving a half-written message"). Feature-local per
/// DESIGN.md — this is exactly the hot, per-composer churn AppState must NOT
/// carry — and it rides on state the draft engine already publishes: the
/// draft's own `objectWillChange` (the same signal `observeDraftForAutosave`
/// debounces on) marks an edit as pending, and `.composeDraftDidSave`
/// resolves it to saved/failed/nothing-to-save once the debounced attempt
/// actually runs. No new AppState state; no double-saving.
@MainActor
final class ComposeSaveStatusModel: ObservableObject {
    enum State: Equatable {
        /// Never saved — a brand-new, untouched draft.
        case notSaved
        /// An edit landed; the debounced autosave (1.5s, AppState) hasn't fired yet.
        case saving
        /// Last successful save, so the relative time can tick forward.
        case saved(Date)
        /// The last save attempt failed (disk full, permissions, …) — shown
        /// quietly; the debounce keeps retrying on the next edit.
        case failed
    }

    @Published private(set) var state: State
    private var cancellables: Set<AnyCancellable> = []
    private var refreshTimer: Timer?

    private let draftID: UUID

    /// Starts `.notSaved` — a brand-new, untouched draft. A caller that
    /// knows this session RESUMED a draft already on disk somewhere (a
    /// reopened pill, a foreign/server draft) should call
    /// `markAlreadyOnDisk()` right away — see `ComposeView.onAppear`, the
    /// only place AppState (and so `DraftStore.exists`) is reachable.
    init(draft: ComposeDraft) {
        draftID = draft.id
        state = .notSaved

        // No `.receive(on:)`: both producers already run on the main actor in
        // practice (`ComposeDraft` is only ever mutated from SwiftUI/AppState
        // on main; the notification below is posted from AppState's autosave
        // sink, itself scheduled on `DispatchQueue.main`) — this model is
        // `@MainActor` too, so subscribing plainly keeps delivery synchronous
        // instead of deferring a run-loop turn (and makes the state
        // transitions deterministic to test).
        draft.objectWillChange
            .sink { [weak self] in self?.state = .saving }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .composeDraftDidSave)
            .sink { [weak self, draftID] note in
                guard let id = note.userInfo?["draftID"] as? UUID, id == draftID else { return }
                if note.userInfo?["empty"] as? Bool == true {
                    self?.state = .notSaved
                } else if note.userInfo?["success"] as? Bool == true {
                    self?.state = .saved((note.userInfo?["date"] as? Date) ?? Date())
                } else {
                    self?.state = .failed
                }
            }
            .store(in: &cancellables)

        // The relative-time text ("just now" → "2m ago") has nothing else to
        // trigger a re-render while the draft sits untouched — nudge the
        // view every 20s so it keeps ticking forward instead of freezing at
        // whatever it said when the save landed.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, case .saved = self.state else { return }
                self.objectWillChange.send()
            }
        }
    }

    deinit { refreshTimer?.invalidate() }

    /// Called once from `ComposeView.onAppear` when this session resumed a
    /// draft that already has a copy on disk (or on the server) — only
    /// upgrades a still-`.notSaved` state, so it can never stomp a `.saving`/
    /// `.failed` transition that already landed by the time `onAppear` runs.
    func markAlreadyOnDisk(at date: Date = Date()) {
        if case .notSaved = state { state = .saved(date) }
    }

    /// The footer/top-bar caption. `now` is injected for tests.
    func label(now: Date = Date()) -> String {
        switch state {
        case .notSaved: return "Not saved yet"
        case .saving: return "Saving…"
        case .saved(let date): return "Saved to Drafts · \(Self.relativeTime(from: date, to: now))"
        case .failed: return "Couldn't save this draft — retrying"
        }
    }

    /// True while the footer should read the quiet "failed" color rather
    /// than the default secondary caption tone.
    var isFailed: Bool { if case .failed = state { return true }; return false }

    /// "just now" / "2m ago" / "1h ago" — coarse on purpose (a draft-save
    /// caption doesn't need second-level precision, and coarse buckets don't
    /// need to be re-rendered every second). `nonisolated` (DESIGN.md "pure
    /// logic is `nonisolated static`"): pure Date math, no actor-isolated
    /// state, and it lets the test suite call it synchronously without
    /// hopping to the main actor.
    nonisolated static func relativeTime(from date: Date, to now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 5 { return "just now" }
        if seconds < 60 { return "\(Int(seconds))s ago" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = Int(seconds / 3600)
        return "\(hours)h ago"
    }
}
