import SwiftUI
import AppKit

/// The flag micro-bounce (STYLEGUIDE ▸ Motion): a tiny scale-pop + brightness
/// bloom on a small icon at the moment the USER's own action lit it — the
/// reader's star, a list row's star appearing after `s`, the bell after
/// Remind Me. Interaction-gated by construction: the trigger is an integer
/// the gesture increments (or a `PopLedger` consume) — a re-render alone can
/// never replay it. Skipped under reduced motion.
struct IconPop: ViewModifier {
    var trigger: Int

    private struct PopValue {
        var scale: CGFloat = 1
        var bloom: Double = 0
    }

    @ViewBuilder func body(content: Content) -> some View {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            content
        } else {
            animated(content)
        }
    }

    private func animated(_ content: Content) -> some View {
        content.keyframeAnimator(initialValue: PopValue(), trigger: trigger) { view, value in
            view.scaleEffect(value.scale)
                .brightness(value.bloom)
        } keyframes: { _ in
            KeyframeTrack(\.scale) {
                CubicKeyframe(1.28, duration: 0.09)
                CubicKeyframe(0.94, duration: 0.08)
                CubicKeyframe(1.0, duration: 0.06)
            }
            KeyframeTrack(\.bloom) {
                CubicKeyframe(0.22, duration: 0.10)
                CubicKeyframe(0.0, duration: 0.13)
            }
        }
    }
}

extension View {
    /// Pop when `trigger` changes (gesture-incremented; 0 = never popped).
    func iconPop(trigger: Int) -> some View { modifier(IconPop(trigger: trigger)) }

    /// Pop ONCE when this view is inserted and `consume()` says the insertion
    /// was the user's own gesture (a `PopLedger` check-and-remove). Mount on
    /// the icon that appears with the state change (`if isFlagged { star }`) —
    /// insertion fires `onAppear`; reuse-pool scrolling consumes nothing.
    func iconPop(consume: @escaping () -> Bool) -> some View {
        modifier(ConsumedIconPop(consume: consume))
    }
}

private struct ConsumedIconPop: ViewModifier {
    let consume: () -> Bool
    @State private var trigger = 0

    func body(content: Content) -> some View {
        content
            .iconPop(trigger: trigger)
            .onAppear {
                guard consume(),
                      !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
                trigger += 1
            }
    }
}

/// The list's gesture ledger: `perform(...)` stages the ids its user action
/// lit (thread ids for stars, topMessageIDs for bells); the row's icon
/// consumes its id exactly once when it appears. Staged ids expire (~1.5s) so
/// an off-screen flag can't pop minutes later on an unrelated scroll.
@MainActor final class PopLedger {
    private var flagged: Set<String> = []
    private var reminded: Set<String> = []

    func stageFlags(_ ids: [String], ttl: TimeInterval = PopLedger.defaultTTL) {
        stage(ids, into: \.flagged, ttl: ttl)
    }
    func stageReminders(_ ids: [String], ttl: TimeInterval = PopLedger.defaultTTL) {
        stage(ids, into: \.reminded, ttl: ttl)
    }

    func consumeFlag(_ id: String) -> Bool { flagged.remove(id) != nil }
    func consumeReminder(_ id: String) -> Bool { reminded.remove(id) != nil }

    /// 5s, not shorter: the bell's row reload waits on the reminder store's
    /// publish + the flipped-row diff, which can trail the gesture by a few
    /// seconds (field find 2026-08-03 — the pop expired before the bell
    /// appeared). Still gesture-scoped: only these exact ids can consume.
    static let defaultTTL: TimeInterval = 5

    private func stage(_ ids: [String], into path: ReferenceWritableKeyPath<PopLedger, Set<String>>,
                       ttl: TimeInterval) {
        guard !ids.isEmpty else { return }
        self[keyPath: path].formUnion(ids)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(ttl))
            self?[keyPath: path].subtract(ids)
        }
    }
}
