import AppKit
import Combine

/// The unread count on Vireo's Dock icon (0.0.86) — the system's own red
/// badge, `NSDockTile.badgeLabel`. It shows the same number as the sidebar's
/// All Accounts badge (`UnreadCounter.groupUnread[allAccountsName]`: unread
/// inbox conversations), so the two can never disagree. Settings ▸
/// Notifications ▸ "Show unread count on the Dock icon" turns it off.
///
/// An engine, not AppState state (DESIGN.md → "AppState stays spare"): it
/// subscribes to the counter and the setting and writes the tile; nothing
/// observes it.
@MainActor
final class DockBadge {

    /// UserDefaults key, read by the Settings toggle (`@AppStorage`) and
    /// observed here via KVO — the key IS the `UserDefaults.showDockBadge`
    /// property name below, which KVO on UserDefaults requires.
    static let enabledKey = "showDockBadge"

    struct Hooks {
        /// Write the Dock tile's badge; nil clears it.
        var setLabel: @MainActor (String?) -> Void

        static let live = Hooks(setLabel: { NSApp.dockTile.badgeLabel = $0 })
    }

    private let unread: AnyPublisher<Int, Never>
    private let defaults: UserDefaults
    private let hooks: Hooks
    private var subscription: AnyCancellable?
    private var shown: String?

    /// `unread` is the count to show; AppState passes the counter's All
    /// Accounts figure (`allAccountsUnread(from:)`), tests a subject.
    init(unread: AnyPublisher<Int, Never>, defaults: UserDefaults = AppDefaults.store, hooks: Hooks = .live) {
        self.unread = unread
        self.defaults = defaults
        self.hooks = hooks
    }

    /// Begin mirroring the count onto the tile. Idempotent.
    func start() {
        guard subscription == nil else { return }
        subscription = unread
            .combineLatest(defaults.publisher(for: \.showDockBadge))
            .map(Self.label(unread:enabled:))
            .removeDuplicates()
            .sink { [weak self] label in self?.apply(label) }
    }

    private func apply(_ label: String?) {
        guard label != shown else { return }
        shown = label
        hooks.setLabel(label)
    }

    /// The sidebar's All Accounts figure, as the badge's source.
    static func allAccountsUnread(from counter: UnreadCounter) -> AnyPublisher<Int, Never> {
        counter.$groupUnread.map { $0[AppState.allAccountsName] ?? 0 }.eraseToAnyPublisher()
    }

    /// What the badge says: the count, or nothing when it's off or there's
    /// nothing unread (an empty string would still draw an empty red dot).
    nonisolated static func label(unread: Int, enabled: Bool) -> String? {
        guard enabled, unread > 0 else { return nil }
        return unread.formatted()
    }
}

extension UserDefaults {
    /// KVO-observable mirror of `DockBadge.enabledKey`. On unless turned off.
    @objc dynamic var showDockBadge: Bool {
        object(forKey: DockBadge.enabledKey) as? Bool ?? true
    }
}
