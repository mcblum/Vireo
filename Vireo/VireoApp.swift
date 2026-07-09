import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Sparkle

/// App entry point. Wires the root window: sidebar | message list | reader,
/// with compose presented as a sheet over it.
@main
struct VireoApp: App {
    @StateObject private var state: AppState
    /// Sparkle auto-updater + gentle-reminder toast (auto-check, silent download; see Updater.swift).
    @StateObject private var appUpdater = AppUpdater()
    /// Notification clicks (snooze wake-ups, nest alerts) route back into AppState.
    @NSApplicationDelegateAdaptor(NotificationDelegate.self) private var notificationDelegate

    init() {
        // Crash/error reporting — OPT-IN, off by default (see Telemetry). Started
        // before AppState is constructed so a crash during app-state init is captured
        // too, but only for a user who has enabled diagnostics; otherwise a no-op.
        // (SwiftUI builds @StateObject wrappers before init's body, so `state` gets an
        // explicit initializer rather than an inline default to guarantee this ordering.)
        SingleInstanceLock.acquire()   // FIRST: two Vireos on one mail store corrupt it
        Telemetry.startIfEnabled()
        MainThreadWatchdog.start()   // stall tripwire — see ARCHITECTURE.md
        _state = StateObject(wrappedValue: AppState())
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
                .environmentObject(state.llmActivity)   // so the list can show verdicts inline
                .environmentObject(state.syncActivity)  // high-frequency sync progress, isolated from AppState
                .environmentObject(state.searchField)  // live typing, isolated the same way
                .environmentObject(appUpdater)          // drives the sidebar "Relaunch to update" pill
                // Floor only; the real min (WindowFloors) is enforced
                // authoritatively on the window in WindowStatePersistence.
                .frame(minWidth: WindowFloors.windowMinWidth,
                       minHeight: WindowFloors.windowMinHeight)
                .onAppear { NotificationDelegate.state = state }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Message") { state.newDraft() }
                    .keyboardShortcut("n", modifiers: .command)
            }
            // File ▸ Save As… — export the message the reader is showing (the
            // focused sub-message, else the newest of the thread) as a raw .eml.
            // Inserted after New (NOT `replacing: .saveItem`) — a non-document
            // SwiftUI app has no .saveItem group, so "replacing" renders nothing.
            CommandGroup(after: .newItem) {
                Button("Save As…") { state.exportSelectedMessage() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(state.selectedMessageID == nil)
            }
            // File ▸ Print… — prints the reader's currently-displayed message via
            // the registered web view (see MessagePrinter). Disabled with nothing
            // selected; a no-op in DEV_NO_WEBKIT builds (no web view ever registers).
            CommandGroup(replacing: .printItem) {
                Button("Print…") { MessagePrinter.printCurrentMessage() }
                    .keyboardShortcut("p", modifiers: .command)
                    .disabled(state.selectedMessageID == nil)
            }
            // ⌘Z is contextual: inside a text editor (the composer, the Query
            // Workbench) it drives that editor's own undo/redo via the focused
            // responder's undo manager; anywhere else it replays the last reversible
            // mailbox op (trash / archive / move / mark spam) via AppState.undo().
            // See UndoableOperation.
            CommandGroup(replacing: .undoRedo) {
                Button(state.composeDraft == nil && !state.queryWorkbenchActive
                       ? (state.canUndoSend ? "Undo Send"
                          : state.undoStack.last.map { "Undo \($0.menuName)" } ?? "Undo")
                       : "Undo") {
                    if let um = NSApplication.shared.keyWindow?.firstResponder?.undoManager, um.canUndo {
                        um.undo()          // e.g. typing in the rich editor / workbench
                    } else {
                        state.undo()       // reversible mailbox op
                    }
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(state.composeDraft == nil && !state.queryWorkbenchActive
                          && !state.canUndo)

                Button("Redo") {
                    NSApplication.shared.keyWindow?.firstResponder?.undoManager?.redo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                // Mailbox ops have no redo; text editors do.
                .disabled(state.composeDraft == nil && !state.queryWorkbenchActive)
            }
            // Message menu — reply verbs for the current selection, Mail-style.
            // (⌘R is safe from the web view's reload: content JS/navigation are
            // ours, and menu key equivalents win over responder-chain handling.)
            CommandMenu("Message") {
                Button("Reply") { state.replyToSelection(all: false) }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(state.selectedMessageID == nil || state.composeDraft != nil)
                Button("Reply All") { state.replyToSelection(all: true) }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(state.selectedMessageID == nil || state.composeDraft != nil)
                Divider()
                // Parity with the row / message context menus — every triage verb
                // reachable from the menu bar, acting on the selected conversation.
                Menu("Snooze") {
                    SnoozeMenuItems { date in state.snoozeSelection(until: date) } custom: {
                        state.customSnoozeRequest = CustomSnoozeRequest(kind: .snooze) { date in
                            state.snoozeSelection(until: date)
                        }
                    }
                }
                .disabled(state.selectedMessageID == nil)
                Menu("Remind Me") {
                    SnoozeMenuItems { date in state.remindSelection(at: date) } custom: {
                        state.customSnoozeRequest = CustomSnoozeRequest(kind: .reminder) { date in
                            state.remindSelection(at: date)
                        }
                    }
                }
                .disabled(state.selectedMessageID == nil)
                Divider()
                Button("Archive") {
                    if let id = state.selectedMessageID { state.archiveThread(messageID: id) }
                }
                .disabled(state.selectedMessageID == nil)
                Button("Trash") {
                    if let id = state.selectedMessageID { state.trashThread(messageID: id) }
                }
                .disabled(state.selectedMessageID == nil)
            }
            CommandGroup(replacing: .appSettings) { SettingsMenuCommand() }
            // Custom About panel (app icon, version, developer credit) in place of the default.
            CommandGroup(replacing: .appInfo) { AboutMenuCommand() }
            // "Check for Updates…" in the app menu, just under "About Vireo".
            CommandGroup(after: .appInfo) {
                CheckForUpdatesCommand(updater: appUpdater.updater)
            }
            // Replace the synthesized "Vireo Help" item (which opens a non-existent
            // help book → "No help is available") with real, working entries.
            CommandGroup(replacing: .help) { HelpMenuCommands(state: state) }
        }

        // Standalone reader windows — "Open in New Window" on any message. Keyed by
        // message id, so opening the same message twice focuses the existing window.
        WindowGroup(id: "message", for: String.self) { $messageID in
            if let messageID {
                ReaderView(overrideMessageID: messageID)
                    .environmentObject(state)
                    .environmentObject(state.llmActivity)
                    .frame(minWidth: 620, minHeight: 440)
            }
        }
        .defaultSize(width: 780, height: 700)

        // Popped-out compose windows — "Open in separate window" on the compose panel.
        WindowGroup(id: "compose", for: UUID.self) { $draftID in
            if let draftID {
                ComposeWindowView(draftID: draftID)
                    .environmentObject(state)
                    .frame(minWidth: 520, minHeight: 440)
            }
        }
        .defaultSize(width: 640, height: 580)

        // Settings as a normal, resizable, single-instance window (VSCode-style)
        // rather than a fixed preferences panel. Opened from the sidebar or ⌘,.
        // (The assistant activity log is a bottom drawer in the main window, not a
        // separate window — see RootView.assistantDrawer.)
        Window("Settings", id: "settings") {
            SettingsView()
                .environmentObject(state)
                .environmentObject(appUpdater)   // Diagnostics ▸ Software updates toggle
                // Lower floor than before — with the sidebar layout the detail pane
                // reflows/scrolls instead of a wide selector clipping off the edge.
                .frame(minWidth: 600, minHeight: 480)
        }
        .defaultSize(width: 840, height: 640)

        // Custom About window (replaces the system About panel).
        Window("About Vireo", id: "about") {
            AboutView()
        }
        .windowResizability(.contentSize)

        // "What's New in Vireo" — auto-shown once per version on launch (see
        // RootView's gate) and on demand from the Help menu.
        Window("What's New in Vireo", id: "whatsnew") {
            WhatsNewView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // Help ▸ Report an Issue… — in-app form that posts to the GlitchTip
        // instance (see ReportIssueView / IssueReporter).
        Window("Report an Issue", id: "report-issue") {
            ReportIssueView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // Post-crash "what were you doing?" note, offered by RootView's alert on
        // the launch after a crash (opted-in users only — see CrashFeedbackView).
        Window("Help Fix a Crash", id: "crash-feedback") {
            CrashFeedbackView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

/// Help menu — replaces the broken default "Vireo Help" item with working entries.
private struct HelpMenuCommands: View {
    let state: AppState
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("What's New in Vireo") { openWindow(id: "whatsnew") }
        Button("Setup Wizard…") { state.showOnboarding = true }
        Divider()
        Button("Report an Issue…") { openWindow(id: "report-issue") }
    }
}

/// "About Vireo" → opens the custom About window (see AboutView).
private struct AboutMenuCommand: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("About Vireo") { openWindow(id: "about") }
    }
}

/// ⌘, → opens the Settings window. (Lives in a view so it can read `openWindow`,
/// which isn't available directly in the `.commands` builder.)
private struct SettingsMenuCommand: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Settings…") { openWindow(id: "settings") }
            .keyboardShortcut(",", modifiers: .command)
    }
}

/// Deliberate small-display floors for the main window. The columns get hard
/// minimum thicknesses (below the sidebar/list floors the header UIs clip even
/// in their compact layouts — see `ListColumnLayout`), and the window's minimum
/// reserves those two floors plus breathing room for the reader, which keeps
/// contracting FIRST per the holding priorities below. Kept coherent by
/// `WindowFloorsTests`.
enum WindowFloors {
    static let sidebar: CGFloat = 180
    static let list: CGFloat = 320
    /// The window-min RESERVATION for the reader (comfortable), deliberately larger
    /// than the hard squeeze floor below — it's the share the CLOSED-inspector window
    /// minimum keeps for a usable reader, not a split-item minimum.
    static let readerRoom: CGFloat = 380
    static let windowMinHeight: CGFloat = 560

    /// The hard reader squeeze floor. The reader may be dragged/compressed to this
    /// width (internal WKWebView reflow/scroll below it is acceptable). Set explicitly
    /// as the detail split item's minimumThickness so it OVERRIDES the large
    /// content-derived minimum that appears once a message is selected — that override
    /// is what makes "select a message + open inspector" behave like the empty reader.
    static let readerFloor: CGFloat = 120

    static let inspectorMin: CGFloat = 300      // == the SwiftUI .inspectorColumnWidth(min:)

    /// Derived split minimums (kept as sums so the coherence math stays visible).
    static let leadingRegionMin: CGFloat = sidebar + list                 // 500 — sidebar+list HOLD together
    static let navContainerMin:  CGFloat = leadingRegionMin + readerFloor // 620 — leading + the reader floor

    /// Window content-width floors. The CLOSED value keeps the historical 880 so
    /// existing callers/tests stay valid; the OPEN value adds the inspector min so
    /// every hard split minimum is simultaneously satisfiable at the window minimum.
    /// That equality is the whole safety argument: no minimum can ever be
    /// unsatisfiable, so none can force the window to grow off-screen.
    static let windowMinWidth:     CGFloat = sidebar + list + readerRoom            // 880 — inspector closed
    static let windowMinWidthOpen: CGFloat = navContainerMin + inspectorMin         // 920 — inspector open
}

/// Restores/saves the window frame and the split-view divider positions across
/// launches (SwiftUI's NavigationSplitView/inspector don't autosave dragged column
/// widths on their own). Window frame uses NSWindow's autosave; each AppKit
/// NSSplitView under the window gets a stable autosaveName keyed by its position.
/// Also the authoritative enforcement point for `WindowFloors` (the SwiftUI
/// `.frame(minWidth:)` is only a hint on the content).
private struct WindowStatePersistence: NSViewRepresentable {
    let name: String
    /// Whether the assistant inspector is open — the window's minimum width flips
    /// with it (see enforceSizeBounds), so the representable re-runs when it changes.
    let inspectorOpen: Bool
    func makeNSView(context: Context) -> NSView { let v = NSView(); apply(from: v); return v }
    func updateNSView(_ nsView: NSView, context: Context) { apply(from: nsView) }

    /// The sidebar + list at their PERSISTED widths — what the inspector reserves so
    /// widening it contracts ONLY the reader and never squeezes the columns (both the
    /// spec's "columns keep their widths" and what keeps the NavigationSplitView clear of
    /// its auto-collapse threshold). Reads the same UserDefaults keys the @AppStorage
    /// column ideals write, so the two never drift; unset keys fall back to RootView's seeds.
    private var reservedLeadingWidth: CGFloat {
        func stored(_ key: String, _ def: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
            let v = CGFloat(UserDefaults.standard.double(forKey: key))
            return min(max(v > 0 ? v : def, lo), hi)
        }
        return stored("pmSidebarWidth", 235, WindowFloors.sidebar, 380)
             + stored("pmContentColWidth", 440, WindowFloors.list, 560)
    }

    /// The navContainer's minimum thickness: reserve the columns + the reader floor, so
    /// the inspector-widen drag stops with the reader at its floor and the columns at full
    /// width. Clamped so the resulting inspector-open window minimum (this + inspectorMin)
    /// still fits the screen — a minimum wider than the screen is exactly the constraint
    /// that forced the window to grow off-canvas. Never below the static floor.
    private func navContainerMin(screenWidth: CGFloat) -> CGFloat {
        let reserved = reservedLeadingWidth + WindowFloors.readerFloor
        let screenCap = max(WindowFloors.navContainerMin, screenWidth - WindowFloors.inspectorMin)
        return max(WindowFloors.navContainerMin, min(reserved, screenCap))
    }

    private func apply(from view: NSView) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            if window.frameAutosaveName != name { window.setFrameAutosaveName(name) }
            // Recover a window that frame restoration left positioned off every screen.
            if !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) { window.center() }
            enforceSizeBounds(window)
            configureSplitViews(window.contentView, path: "root")
        }
    }
    /// Window size bounds. The MIN reserves every hard split minimum for the current
    /// inspector state, so no minimum is ever unsatisfiable (nothing can force the
    /// window to grow — the off-canvas landmine). The MAX caps content width to the
    /// current screen, so opening/widening the inspector COMPRESSES the reader instead
    /// of growing the window off-screen. A max never creates an unsatisfiable minimum,
    /// so it is always safe. Height is unrestricted. Idempotent.
    private func enforceSizeBounds(_ window: NSWindow) {
        let screenW = (window.screen ?? NSScreen.main)?.visibleFrame.width ?? .greatestFiniteMagnitude
        // Open min = reserved columns + reader floor + inspector min (all satisfiable at once);
        // closed min keeps the historical 880. navContainerMin is clamped to the screen, so the
        // open min can never exceed it — the invariant that makes off-canvas impossible.
        let minW = inspectorOpen ? navContainerMin(screenWidth: screenW) + WindowFloors.inspectorMin
                                 : WindowFloors.windowMinWidth
        let floorMin = NSSize(width: minW, height: WindowFloors.windowMinHeight)
        if window.contentMinSize != floorMin { window.contentMinSize = floorMin }

        let cappedMaxW = max(minW, screenW)   // never let the max drop below the min
        let maxSize = NSSize(width: cappedMaxW, height: .greatestFiniteMagnitude)
        if window.contentMaxSize != maxSize { window.contentMaxSize = maxSize }

        // Idempotently pull an over-min/over-max frame back into bounds.
        let content = window.contentRect(forFrameRect: window.frame).size
        let clampedW = min(max(content.width, floorMin.width), cappedMaxW)
        let clampedH = max(content.height, floorMin.height)
        if clampedW != content.width || clampedH != content.height {
            window.setContentSize(NSSize(width: clampedW, height: clampedH))
        }
    }
    private func configureSplitViews(_ view: NSView?, path: String) {
        guard let view else { return }
        if let split = view as? NSSplitView {
            if (split.autosaveName ?? "").isEmpty {
                split.autosaveName = "\(name).\(path)"   // stable per hierarchy position
            }
            if let controller = split.delegate as? NSSplitViewController {
                classifyAndConfigure(controller)
            }
        }
        // Hide the hairline NavigationSplitView paints between the message list and the
        // reader — a discrete NSSplitDividerView leaf. Zeroing its alpha is a safe leaf
        // tweak (re-classing the split view corrupts its KVO); we draw our own matching
        // line in SwiftUI (see MessageListView's trailing separator).
        if NSStringFromClass(type(of: view)) == "NSSplitDividerView" { view.alphaValue = 0 }
        for (i, sub) in view.subviews.enumerated() { configureSplitViews(sub, path: "\(path).\(i)") }
    }

    /// The layout is three NESTED NSSplitViews (OUTER [navContainer|inspector] wraps
    /// MIDDLE [leadingRegion|reader] wraps INNER [sidebar|list]). Holding priorities +
    /// minimums decide who gives up width: the READER must be the sole flex so ONLY it
    /// contracts as the inspector widens or the window shrinks. We classify each split by
    /// its SUBTREE content (never by the behavior SwiftUI stamped on the container
    /// splits — only the INNER split's .sidebar/.contentList behaviors are reliable), so
    /// the pass survives SwiftUI internals shifting under us. Priorities only compare
    /// WITHIN one split, so the absolute numbers per split are what matter, not globally.
    private func classifyAndConfigure(_ controller: NSSplitViewController) {
        let items = controller.splitViewItems
        // INNER [sidebar|list]: keep today's rule — both columns HOLD; the sidebar gives
        // before the list. (Never actually squeezed: the leadingRegion min == its content
        // min, so the INNER split has no surplus to give.)
        if isInnerSidebarSplit(controller) {
            for item in items {
                switch item.behavior {
                case .sidebar:     setHold(item, 261); setMin(item, WindowFloors.sidebar)
                case .contentList: setHold(item, 260); setMin(item, WindowFloors.list)
                default:           break
                }
            }
            return
        }
        // OUTER [navContainer|inspector] — checked BEFORE middle: the inspector item is the
        // one whose subtree carries our marker. Inspector holds its width HIGHEST (so a
        // window resize flexes the navContainer, i.e. the reader, not the inspector); the
        // navContainer's min (leading + reader floor) is what stops the inspector-widen
        // drag exactly when the reader reaches its floor — an intentional, window-relative
        // bound, not an arbitrary cap.
        if let inspector = items.first(where: { subtreeHasInspectorMarker($0.viewController.view) }) {
            let screenW = (controller.splitView.window?.screen ?? NSScreen.main)?.visibleFrame.width ?? .greatestFiniteMagnitude
            let navMin = navContainerMin(screenWidth: screenW)   // reserves the columns; must match enforceSizeBounds
            setHold(inspector, 280); setMin(inspector, WindowFloors.inspectorMin)
            for item in items where item !== inspector {
                setHold(item, 260); setMin(item, navMin)
            }
            return
        }
        // MIDDLE [leadingRegion|reader]: the two items differ in whether their subtree
        // hosts the sidebar split. The leadingRegion HOLDS (min = sidebar+list); the reader
        // is the LOWEST-priority pane with the small reader floor as its EXPLICIT minimum —
        // that explicit min overrides the large content-derived minimum the reader gets
        // once a message is selected (the reader-shrink fix). This is the sole flex.
        let leading = items.first { subtreeHasSidebarSplit($0.viewController.view, excludingRoot: false) }
        guard let leadingRegion = leading, items.count == 2 else { return }
        for item in items {
            if item === leadingRegion {
                setHold(item, 270); setMin(item, WindowFloors.leadingRegionMin)
            } else {
                setHold(item, 250); setMin(item, WindowFloors.readerFloor)
            }
        }
    }

    /// The split's controller directly owns a `.sidebar` item AND that item's subtree
    /// contains no deeper sidebar-bearing split → this is the INNER [sidebar|list] split.
    private func isInnerSidebarSplit(_ c: NSSplitViewController) -> Bool {
        guard let side = c.splitViewItems.first(where: { $0.behavior == .sidebar }) else { return false }
        return !subtreeHasSidebarSplit(side.viewController.view, excludingRoot: true)
    }

    /// DFS: does this view's subtree contain an NSSplitView whose delegate is an
    /// NSSplitViewController that owns a `.sidebar` item? (excludingRoot skips `view` itself.)
    private func subtreeHasSidebarSplit(_ view: NSView, excludingRoot: Bool) -> Bool {
        if !excludingRoot, let s = view as? NSSplitView,
           let c = s.delegate as? NSSplitViewController,
           c.splitViewItems.contains(where: { $0.behavior == .sidebar }) { return true }
        return view.subviews.contains { subtreeHasSidebarSplit($0, excludingRoot: false) }
    }

    /// DFS: does this view's subtree contain the inspector marker view we vend from
    /// InspectorMaterialPin (see AssistantActivityView.InspectorMarkerView)?
    private func subtreeHasInspectorMarker(_ view: NSView) -> Bool {
        if view is InspectorMarkerView { return true }
        return view.subviews.contains { subtreeHasInspectorMarker($0) }
    }

    /// Write only when the value differs, to avoid churning layout each pass.
    private func setHold(_ item: NSSplitViewItem, _ p: Int) {
        if item.holdingPriority.rawValue != Float(p) { item.holdingPriority = .init(Float(p)) }
    }
    private func setMin(_ item: NSSplitViewItem, _ w: CGFloat) {
        if item.minimumThickness != w { item.minimumThickness = w }
    }
}

/// Reports the window's content width via the NSWindow resize notification, so the
/// inspector's max can scale with the window WITHOUT a GeometryReader in the layout
/// tree (which mutated @State mid-layout and jolted the split view on every reader load).
/// Fires only on real window resizes; the callback is dispatched async so it never
/// mutates SwiftUI state inside a layout pass.
private struct WindowWidthReader: NSViewRepresentable {
    var onChange: (CGFloat) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = Tracker(); v.onChange = onChange; return v
    }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? Tracker)?.onChange = onChange }

    final class Tracker: NSView {
        var onChange: ((CGFloat) -> Void)?
        private var observer: NSObjectProtocol?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
            guard let window else { return }
            report(window)
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification, object: window, queue: .main
            ) { [weak self] _ in self?.report(window) }
        }
        private func report(_ window: NSWindow) {
            let w = window.contentLayoutRect.width
            guard w > 1 else { return }
            DispatchQueue.main.async { [weak self] in self?.onChange?(w) }   // out of the layout pass
        }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}

/// Three-pane root: Sidebar | MessageList | Reader. Compose is a sheet.
struct RootView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var appUpdater: AppUpdater
    @Environment(\.openWindow) private var openWindow
    /// Last app version we showed the What's New window for. Empty on a fresh
    /// install, so the first launch surfaces it once, then never again for that
    /// version (until the next release bumps the marketing version).
    @AppStorage("lastSeenWhatsNewVersion") private var lastSeenWhatsNewVersion = ""
    /// One-time consent for crash reporting, for EXISTING users who upgrade into the
    /// version that added it. Fresh installs are offered it in the setup wizard (which
    /// marks this asked), so they never see this prompt. Fires once, after What's New.
    @AppStorage("diagnosticsConsentAsked") private var diagnosticsConsentAsked = false
    @State private var showDiagnosticsConsent = false
    /// Launch-after-a-crash prompt (opted-in users only): offer to attach the
    /// user's own account to the crash report that was just sent. The SDK's
    /// callback fires async after start, so this arrives by notification rather
    /// than a launch-time check; no persistence needed — `crashedLastRun` is
    /// per-launch, so it can't re-fire on the next clean start.
    @State private var showCrashFeedbackPrompt = false
    /// Persisted sidebar/column visibility (collapsed state survives relaunch).
    // Never ".automatic": under width pressure (a wide inspector) SwiftUI's automatic
    // NavigationSplitView visibility SNAPS to detail-only, dumping BOTH leading columns
    // off-canvas ("re-calculates and breaks completely"). Pinning an explicit state keeps
    // all columns present and lets our AppKit minimums govern the squeeze instead. The
    // sidebar toggle still works — it drives this between .all and .doubleColumn.
    @AppStorage("columnVisibility") private var columnVisibilityRaw = "all"
    /// Persisted width of the message-list column. SwiftUI re-applies the column's
    /// `ideal` on every layout (overriding the AppKit divider autosave), so we drive
    /// `ideal` from this stored value and write it back as the user drags (see
    /// ThreadTableView's width observer). That makes the width actually stick.
    @AppStorage("pmContentColWidth") private var contentColWidth = 440.0
    /// Persisted sidebar width. SwiftUI re-applies each column's `ideal` on every layout,
    /// so — like the list — we drive `ideal` from this and write it back as the user drags
    /// (see SplitColumnWidthPersister). That's what makes the width actually stick.
    @AppStorage("pmSidebarWidth") private var sidebarWidth = 235.0
    /// Persisted inspector width. Same mechanism: without it the inspector always reopened
    /// at the fixed default. Open/close is persisted separately (AppState.showAssistantDrawer).
    @AppStorage("pmInspectorWidth") private var inspectorWidth = 360.0
    /// Total window content width, tracked live so the inspector's max scales RELATIVE to
    /// the window. Measured on the outermost view (past the inspector) so it reflects the
    /// whole window, not the shrinking content.
    @State private var windowWidth: CGFloat = 1200

    private var clampedSidebarWidth: CGFloat { min(max(sidebarWidth, WindowFloors.sidebar), 380) }
    private var clampedListWidth: CGFloat { min(max(contentColWidth, WindowFloors.list), 560) }
    /// The width the inspector reserves for everything to its left: the columns (at their
    /// persisted widths, so they HOLD) plus the reader's floor. Reads the same values
    /// WindowStatePersistence reserves in AppKit, so SwiftUI's cap and the AppKit navContainer
    /// stop agree — the two mechanisms never fight.
    private var reservedLeadingWidth: CGFloat { clampedSidebarWidth + clampedListWidth }
    /// Widest the inspector may go: whatever's left after the reserved leading width + reader
    /// floor. Window-relative, not an arbitrary cap — it grows with the window and shrinks the
    /// reader to its floor, never the columns.
    private var inspectorMaxWidth: CGFloat {
        max(WindowFloors.inspectorMin, windowWidth - (reservedLeadingWidth + WindowFloors.readerFloor))
    }
    /// Clamp the persisted inspector width into [min, window-relative max] so a value saved
    /// on a wide display can't overflow a narrow one.
    private var clampedInspectorWidth: CGFloat {
        min(max(inspectorWidth, WindowFloors.inspectorMin), inspectorMaxWidth)
    }

    private var columnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: {
                switch columnVisibilityRaw {
                case "detailOnly":   return .detailOnly
                case "doubleColumn": return .doubleColumn
                default:             return .all   // incl. a legacy "automatic" — never auto-collapse
                }
            },
            set: { v in
                switch v {
                case .all:          columnVisibilityRaw = "all"
                case .detailOnly:   columnVisibilityRaw = "detailOnly"
                case .doubleColumn: columnVisibilityRaw = "doubleColumn"
                default:            columnVisibilityRaw = "automatic"
                }
            })
    }

    /// Surface the What's New window when the running build is a *newer* release than
    /// the last one we showed — never on mere difference. A plain `!=` ping-ponged:
    /// dev/test builds share `lastSeenWhatsNewVersion` (it's UserDefaults, keyed by
    /// bundle id — `VIREO_DATA_DIR` doesn't touch it), so an older dev build alternating
    /// with the installed release kept replaying old notes. So: compare numerically, only
    /// move the marker forward, and on a fresh install (empty marker) adopt the current
    /// version silently — nothing is "new" to a brand-new user.
    private func showWhatsNewIfNeeded() {
        let version = ReleaseNotes.appVersion
        guard !version.isEmpty, ReleaseNotes.current != nil else { return }

        // Fresh install: set the high-water mark and skip the window.
        if lastSeenWhatsNewVersion.isEmpty {
            lastSeenWhatsNewVersion = version
            return
        }
        // Only show for a strictly newer version, and never move the marker backward
        // (an older dev build must not re-arm the window for the real install).
        guard VersionOrder.isNewer(version, than: lastSeenWhatsNewVersion) else { return }
        lastSeenWhatsNewVersion = version
        openWindow(id: "whatsnew")
    }

    /// After What's New, ask an existing user once whether to turn on crash reporting
    /// — the feature that landed after they installed. Skipped for anyone who'd already
    /// be asked elsewhere: fresh installs (offered it in onboarding, which sets the
    /// flag), users who already enabled it, and anyone still in the setup wizard.
    private func maybeAskDiagnosticsConsent() {
        guard !diagnosticsConsentAsked,
              !state.diagnostics.enabled,
              !state.accounts.isEmpty,
              !state.showOnboarding else { return }
        showDiagnosticsConsent = true
    }

    var body: some View {
        splitView
            // Brand accent for standard controls (segmented pickers, bordered buttons,
            // toggles) and any `.tint`-driven styling. Explicit `Theme.accent` reads
            // cover the rest; this catches what reads the environment tint.
            .tint(Theme.accent)
            .background(WindowStatePersistence(name: "VireoMain", inspectorOpen: state.showAssistantDrawer))
            .task { state.startAutoSync() }   // sync on open, then on an interval
            .task { showWhatsNewIfNeeded(); maybeAskDiagnosticsConsent() }  // once per version, on first launch of it
            // Crash-feedback offer: the SDK reports "last run crashed" async after
            // start (when it sends the stored crash), hence notification + a check
            // for the race where it fired before this view existed.
            .task { if Telemetry.crashedLastRunEventID != nil { showCrashFeedbackPrompt = true } }
            .onReceive(NotificationCenter.default.publisher(for: Telemetry.crashedLastRunNotification)) { _ in
                showCrashFeedbackPrompt = true
            }
            .onOpenURL { state.openMailto($0) }  // mailto: opens when Vireo is the default client
            .overlay(alignment: .bottomTrailing) { draftTray }
            // Assistant inspector: a resizable trailing panel that pushes the reader over.
            // It lives on the whole split view (not the detail): attaching it to the detail
            // made the reader an inner split that re-collapsed around the WKWebView on every
            // message load. The old sidebar-push bug was a corrupt persisted message-list
            // width (now clamped in `splitView`) + the inspector's max being too wide — not
            // the placement; the bounded max here keeps the sidebar safe.
            .inspector(isPresented: $state.showAssistantDrawer) {
                AssistantPanel()
                    .environmentObject(state)
                    // `ideal` restores the persisted width; `max` is the reader-floor-relative
                    // window bound (NOT the old arbitrary cap) so SwiftUI never caps before the
                    // AppKit navContainer min stops the drag with the reader at its floor.
                    .inspectorColumnWidth(min: WindowFloors.inspectorMin,
                                          ideal: clampedInspectorWidth,
                                          max: inspectorMaxWidth)
            }
            // Compose is a modal slab over the WHOLE window — placed AFTER the inspector
            // so its scrim + slab cover the assistant too. (Before the inspector, the
            // assistant column sat uncovered to the right of the compose panel.)
            .overlay { composePanel }
            // Held sends ("Sending — Undo"), above the compose slab so the toast
            // survives the user opening another draft mid-hold.
            .overlay(alignment: .bottom) { sendToasts }
            // Custom snooze/remind date+time pick — menus can't host pickers, so
            // the Custom… items park a request here and this sheet resolves it.
            .sheet(item: $state.customSnoozeRequest) { request in
                CustomSnoozeSheet(request: request) { state.customSnoozeRequest = nil }
            }
            // One-time crash-reporting consent for existing users (see
            // maybeAskDiagnosticsConsent). Either answer records that we've asked.
            .alert("Vireo can now report crashes", isPresented: $showDiagnosticsConsent) {
                Button("Enable Crash Reports") {
                    state.diagnostics.enabled = true    // didSet starts the reporter
                    diagnosticsConsentAsked = true
                }
                Button("Not Now", role: .cancel) { diagnosticsConsentAsked = true }
            } message: {
                Text("If Vireo ever crashes, it can send us the stack trace and your Vireo and macOS versions so we can find the bug and fix it — to Vireo's own server, never a third party.\n\nYour mail is never included: no addresses, subjects, message bodies, or passwords. You can change this anytime in Settings › Diagnostics.")
            }
            // Launch-after-a-crash: offer to attach the user's own account to the
            // crash report that just went out (see CrashFeedbackView).
            // One-time, after the user's first reminder: banners auto-dismiss in
            // seconds and only the user can change that (System Settings >
            // Notifications > Vireo > Alerts) — take them there if they want it.
            .alert("Want reminders to stay on screen?", isPresented: $state.showAlertStyleTip) {
                Button("Open System Settings") { AppState.openNotificationSettings() }
                Button("Not Now", role: .cancel) {}
            } message: {
                Text("macOS dismisses Vireo's notifications after a few seconds. In System Settings \u{25B8} Notifications \u{25B8} Vireo, set the alert style to \u{201C}Persistent\u{201D} (called \u{201C}Alerts\u{201D} before macOS 26) and reminders will stay until you dismiss them.")
            }
            .alert("Vireo crashed last time — sorry", isPresented: $showCrashFeedbackPrompt) {
                Button("Add a Note…") { openWindow(id: "crash-feedback") }
                Button("No Thanks", role: .cancel) {}
            } message: {
                Text("The crash report was sent automatically. If you have a moment, a note about what you were doing right before is often the missing clue.")
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: state.composeDraft?.id)
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: state.minimizedDrafts.count)
            .animation(.spring(response: 0.32, dampingFraction: 0.86), value: state.pendingSends.map(\.id))
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: appUpdater.updateReady != nil)
            // First-run setup wizard — covers the empty state until the user has a
            // syncing account (or bails). Below the launch splash, so the splash
            // fades into it; finishing fades it out over the live inbox underneath.
            .overlay {
                if state.showOnboarding {
                    OnboardingView().transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.5), value: state.showOnboarding)
            // Launch splash — the icon come to life while the first list load runs.
            // Topmost overlay (after compose) so nothing peeks through; AppState flips
            // showLaunchOverlay when ready and it fades out.
            .overlay {
                if state.showLaunchOverlay {
                    LaunchOverlay().transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.5), value: state.showLaunchOverlay)
            // Window-toolbar chrome (the sidebar toggle, the narrow-mode button
            // strip) draws ABOVE content overlays — hide it while the splash is
            // up so nothing floats over the bird. Returns as the splash fades.
            .toolbar(state.showLaunchOverlay ? .hidden : .automatic, for: .windowToolbar)
            .sheet(isPresented: $state.presentAddAccount) {
                AccountForm(original: Account(
                    displayName: "", address: "", username: "",
                    server: state.servers.first?.name ?? "",
                    maildir: "", keychainService: "Vireo", authMethod: .password
                ), isNew: true)
                .environmentObject(state)
            }
            // Track the window's content width to cap `inspectorMaxWidth` relative to the
            // window. Read from the NSWindow's resize notification (NOT a GeometryReader) —
            // a GeometryReader here mutated @State mid-layout on every message-click/reader
            // relayout, which shoved the whole split view up off the top.
            .background(WindowWidthReader { windowWidth = $0 })
    }

    /// Three-pane layout. NavigationSplitView (not HSplitView) because it's the
    /// only stable option with the WKWebView reader — HSplitView re-measures around
    /// the self-sizing web view and loops. Generous column widths keep the sidebar
    /// and list resizable; the sidebar's built-in toggle collapses it.
    @ViewBuilder private var splitView: some View {
        if state.accounts.isEmpty {
            NavigationSplitView(columnVisibility: columnVisibility) {
                SidebarView()
                    .navigationSplitViewColumnWidth(min: WindowFloors.sidebar, ideal: clampedSidebarWidth, max: 380)
            } detail: {
                ContentUnavailableView {
                    Label("No mail accounts", systemImage: "tray")
                } description: {
                    Text("Add an account to get started.")
                } actions: {
                    Button("Add Account") { state.presentAddAccount = true }
                }
            }
        } else {
            NavigationSplitView(columnVisibility: columnVisibility) {
                SidebarView()
                    .navigationSplitViewColumnWidth(min: WindowFloors.sidebar, ideal: clampedSidebarWidth, max: 380)
            } content: {
                MessageListView()
                    // Clamp the stored width into the column's real bounds: a corrupt/
                    // oversized value (e.g. one saved during a transient overflow) must not
                    // make `ideal` exceed `max` — that's what shoved the sidebar off-canvas.
                    .navigationSplitViewColumnWidth(min: WindowFloors.list, ideal: min(max(contentColWidth, WindowFloors.list), 560), max: 560)
            } detail: {
                // Deliberate raw-query mode swaps the detail pane for the Query
                // Workbench (one conditional — the split view itself is untouched;
                // see HANDOFF: nested-split/WKWebView re-measure landmines).
                if state.queryWorkbenchActive {
                    QueryWorkbenchView()
                } else {
                    ReaderView()
                }
            }
        }
    }

    /// Notion-style compose: a full-height panel that slides in from the right
    /// over a dimming scrim. Extends over the toolbar/search area. Tapping the
    /// scrim (or Esc / the minimize chevron) collapses it to a draft pill.
    @ViewBuilder private var composePanel: some View {
        if let draft = state.composeDraft {
            ZStack(alignment: .trailing) {
                Color.black.opacity(0.18)
                    .onTapGesture { state.minimizeCompose() }
                    .transition(.opacity)

                GeometryReader { geo in
                    ComposeView(draft: draft)
                        .environmentObject(state)
                        .frame(width: min(max(geo.size.width * 0.62, 560), 880),
                               height: geo.size.height)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .shadow(color: .black.opacity(0.28), radius: 20, x: -6, y: 0)
                }
                .transition(.move(edge: .trailing))
                // The compose subtree can't receive drops inside an overlay (an
                // embedded NSViewRepresentable breaks SwiftUI drop hit-testing),
                // so the panel's drop target lives here, outside it. "composeDrop"
                // is the shared space the editor area reports its frame in, so the
                // drop location resolves to body (inline) vs attach band.
                .coordinateSpace(name: "composeDrop")
                .onDrop(of: [.fileURL], delegate: ComposePanelDropDelegate(draft: draft))
            }
            .ignoresSafeArea()
        }
    }

    /// One "Sending — Undo" toast per held send, stacked oldest-on-top.
    @ViewBuilder private var sendToasts: some View {
        if !state.pendingSends.isEmpty {
            VStack(spacing: 8) {
                ForEach(state.pendingSends) { pending in
                    SendToast(pending: pending, onUndo: { state.undoSend(pending) })
                }
            }
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// Minimized drafts as pills at the bottom-right (hidden while the panel is open).
    @ViewBuilder private var draftTray: some View {
        if state.composeDraft == nil && !state.minimizedDrafts.isEmpty {
            HStack(spacing: 10) {
                ForEach(state.minimizedDrafts) { DraftPill(draft: $0).environmentObject(state) }
            }
            .padding(20)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
