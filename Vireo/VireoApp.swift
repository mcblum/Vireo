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
                .environmentObject(state.unreadCounter) // sidebar badge counts, isolated from AppState
                .environmentObject(state.contactStore)  // harvested contacts, isolated from AppState
                .environmentObject(state.folderStore)   // folder cache/hidden/order, isolated from AppState
                .environmentObject(state.assistant)     // assistant busy/retry/models, isolated from AppState
                .environmentObject(state.syncEngine)    // sync status/last-sync, isolated from AppState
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

        // Standalone reader windows — "Open in New Window" on any message: the
        // whole thread, or one message solo when a conversation block was
        // selected (MessageWindowRequest.solo). Keyed by the request, so
        // re-opening the same one focuses the existing window.
        WindowGroup(id: "message", for: MessageWindowRequest.self) { $request in
            if let request {
                ReaderView(overrideMessageID: request.messageID, soloMessage: request.solo)
                    .environmentObject(state)
                    .environmentObject(state.llmActivity)
                    .environmentObject(state.assistant)      // scenes don't inherit RootView's env
                    .environmentObject(state.contactStore)   // contact cards from the header
                    .environmentObject(state.folderStore)    // Move to Folder menu items
                    .frame(minWidth: 620, minHeight: 440)
            }
        }
        .defaultSize(width: 780, height: 700)

        // "View Raw Source" windows — the maildir file verbatim (see RawSourceView).
        // Keyed by message id like the "message" window above, so re-opening the
        // same message's raw source focuses the existing window instead of stacking.
        WindowGroup(id: "raw-source", for: RawSourceRequest.self) { $request in
            if let request {
                RawSourceView(messageID: request.messageID, subject: request.subject)
                    .environmentObject(state)
                    .frame(minWidth: 480, minHeight: 360)
            }
        }
        .defaultSize(width: 720, height: 640)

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
                // The engines/stores the panes observe. Scenes do NOT inherit
                // RootView's environment — a pane touching an uninjected object
                // is an instant EnvironmentObject assertion crash (found live:
                // Settings ▸ Assistant, 2026-07-14). Keep in step with RootView.
                .environmentObject(state.llmActivity)
                .environmentObject(state.unreadCounter)
                .environmentObject(state.contactStore)
                .environmentObject(state.folderStore)
                .environmentObject(state.assistant)
                .environmentObject(state.syncEngine)
                .environmentObject(state.syncActivity)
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
    /// The window-min reservation for a usable reader (not a split-item minimum).
    static let readerRoom: CGFloat = 380
    static let windowMinHeight: CGFloat = 560

    /// The reader's squeeze floor. The assistant panel lives INSIDE the detail column
    /// as the reader's sibling (an HStack, not SwiftUI's `.inspector`, which grows the
    /// window), so opening/widening it compresses the reader down to this width —
    /// internal WKWebView reflow/scroll below it is fine — and no further. It never
    /// touches the sidebar, the list, or the window width.
    static let readerFloor: CGFloat = 120
    /// The assistant panel's minimum width.
    static let inspectorMin: CGFloat = 300

    /// Two 1pt NSSplitView dividers ride between the columns.
    static let splitDividers: CGFloat = 2
    /// The window floor. NOT the sum of the three column minimums: macOS 26's
    /// split view cannot compress a live column (runtime ideal changes are
    /// ignored; external metric/frame writes get clobbered), so three-column
    /// fit is handled by AUTO-COLLAPSING the sidebar instead (RootView's
    /// reconcileSidebarForWidth). 1024 always fits the collapsed worst case:
    /// list at its 560 max + readerRoom + dividers = 942.
    static let windowMinWidth: CGFloat = 1024
}

/// Restores/saves the window frame and the split-view divider positions across
/// launches (SwiftUI's NavigationSplitView/inspector don't autosave dragged column
/// widths on their own). Window frame uses NSWindow's autosave; each AppKit
/// NSSplitView under the window gets a stable autosaveName keyed by its position.
/// Also the authoritative enforcement point for `WindowFloors` (the SwiftUI
/// `.frame(minWidth:)` is only a hint on the content).
private struct WindowStatePersistence: NSViewRepresentable {
    let name: String
    func makeNSView(context: Context) -> NSView { let v = NSView(); apply(from: v); return v }
    func updateNSView(_ nsView: NSView, context: Context) { apply(from: nsView) }

    private func apply(from view: NSView) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            if window.frameAutosaveName != name { window.setFrameAutosaveName(name) }
            // Recover a window that frame restoration left positioned off every screen.
            if !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) { window.center() }
            enforceMinimumSize(window)
            configureSplitViews(window.contentView, path: "root")
        }
    }
    /// The window floor: below it the sidebar/list minimums no longer fit alongside a
    /// usable reader. Idempotent; also grows a frame that autosave restored from a build
    /// with a smaller floor. (No inspector-driven cap or flip: the assistant panel lives
    /// inside the detail column now — it never grows the window.)
    private func enforceMinimumSize(_ window: NSWindow) {
        let floor = NSSize(width: WindowFloors.windowMinWidth, height: WindowFloors.windowMinHeight)
        if window.contentMinSize != floor { window.contentMinSize = floor }
        let content = window.contentRect(forFrameRect: window.frame).size
        if content.width < floor.width || content.height < floor.height {
            window.setContentSize(NSSize(width: max(content.width, floor.width),
                                         height: max(content.height, floor.height)))
        }
    }
    private func configureSplitViews(_ view: NSView?, path: String) {
        guard let view else { return }
        if let split = view as? NSSplitView {
            if (split.autosaveName ?? "").isEmpty {
                split.autosaveName = "\(name).\(path)"   // stable per hierarchy position
            }
            if let controller = split.delegate as? NSSplitViewController {
                configureColumns(controller)
            }
        }
        // Hide the hairline NavigationSplitView paints between the message list and the
        // reader — a discrete NSSplitDividerView leaf. Zeroing its alpha is a safe leaf
        // tweak (re-classing the split view corrupts its KVO); we draw our own matching
        // line in SwiftUI (see MessageListView's trailing separator).
        if NSStringFromClass(type(of: view)) == "NSSplitDividerView" { view.alphaValue = 0 }
        for (i, sub) in view.subviews.enumerated() { configureSplitViews(sub, path: "\(path).\(i)") }
    }

    /// Pin the sidebar/list column minimums and raise their holding priority so the
    /// DETAIL column is the one that gives on a window resize — the assistant panel lives
    /// inside the detail as the reader's sibling, so this keeps the sidebar and list from
    /// collapsing while the reader (and, when open, the panel) absorb the change. Only the
    /// INNER split carries reliable `.sidebar`/`.contentList` behaviors; the container
    /// splits are left alone (their detail item is the natural flex column).
    private func configureColumns(_ controller: NSSplitViewController) {
        for item in controller.splitViewItems {
            switch item.behavior {
            case .sidebar:
                if item.holdingPriority.rawValue < 261 { item.holdingPriority = .init(261) }
                if item.minimumThickness < WindowFloors.sidebar { item.minimumThickness = WindowFloors.sidebar }
            case .contentList:
                if item.holdingPriority.rawValue < 260 { item.holdingPriority = .init(260) }
                if item.minimumThickness < WindowFloors.list { item.minimumThickness = WindowFloors.list }
            default:
                // The DETAIL item (the reader). It needs a floor of its own: the raised
                // sidebar/list holding priorities make it the column that yields on a
                // window resize, and with no minimum it yielded PAST usable — the list
                // kept its dragged width while the reader was shoved off the window's
                // right edge. With the floor, hitting it forces the list back toward
                // ITS minimum instead. The window floor (880 = 180+320+380) guarantees
                // all three minimums always fit side by side. Guarded to the inner
                // split (the one carrying .contentList) — container splits' detail
                // item wraps the whole inner split and must stay the natural flex.
                guard controller.splitViewItems.contains(where: { $0.behavior == .contentList }) else { break }
                if item.minimumThickness < WindowFloors.readerRoom { item.minimumThickness = WindowFloors.readerRoom }
            }
        }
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

/// A REAL AppKit horizontal scroller for the reader pane. SwiftUI's ScrollView
/// on this macOS is rendered natively — there is NO NSScrollView underneath to
/// configure (verified live), its indicators only appear DURING a scroll, and
/// the WKWebView swallows horizontal trackpad pans. Net effect: a squeezed
/// reader (small window, or the assistant panel open) looked clipped with no
/// scroll affordance at all. This hosts the reader in an NSScrollView with a
/// LEGACY (always-rendered, draggable) horizontal scroller that auto-hides
/// while the content fits. The document tracks the viewport width until it
/// would drop below `minContentWidth`, then holds the floor and the bar appears.
/// NSHostingView does not inherit the SwiftUI environment — the call site
/// re-injects every environment object the reader tree reads.
private struct HorizontalReaderScroller<Content: View>: NSViewRepresentable {
    let minContentWidth: CGFloat
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> MinWidthScrollView {
        let scroll = MinWidthScrollView()
        scroll.minContentWidth = minContentWidth
        // NO system scroller: macOS 26 renders the overlay scroller along the
        // TOP edge of this pane (field report) and refuses .legacy anyway —
        // ReaderScrollerBar is the one visible affordance. Wheel/trackpad pans
        // still scroll the clip view; the bar mirrors and scrubs.
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        let host = NSHostingView(rootView: content())
        host.sizingOptions = []   // we own the frame — no self-sizing constraints
        scroll.documentView = host
        return scroll
    }

    func updateNSView(_ scroll: MinWidthScrollView, context: Context) {
        scroll.minContentWidth = minContentWidth
        (scroll.documentView as? NSHostingView<Content>)?.rootView = content()
        scroll.needsLayout = true
    }

    final class MinWidthScrollView: NSScrollView {
        var minContentWidth: CGFloat = 380
        private let bar = ReaderScrollerBar()
        private var clipObserver: NSObjectProtocol?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            configure()
        }
        required init?(coder: NSCoder) {
            super.init(coder: coder)
            configure()
        }
        deinit { if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) } }

        /// The bar is OURS, not AppKit's: macOS 26 refuses `.legacy` scroller
        /// style outright (a direct `setScrollerStyle:` reads back overlay), and
        /// overlay scrollers are invisible until a scroll the WKWebView swallows.
        private func configure() {
            addSubview(bar)
            bar.onScrub = { [weak self] fraction in
                guard let self, let doc = self.documentView else { return }
                let maxOffset = max(doc.frame.width - self.contentView.bounds.width, 0)
                self.contentView.scroll(to: NSPoint(x: maxOffset * fraction, y: self.contentView.bounds.origin.y))
                self.reflectScrolledClipView(self.contentView)
            }
            contentView.postsBoundsChangedNotifications = true
            clipObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: contentView, queue: .main
            ) { [weak self] _ in self?.syncBar() }
        }

        override func layout() {
            super.layout()
            guard let doc = documentView else { return }
            let squeezed = bounds.width < minContentWidth - 0.5
            let barSpace: CGFloat = squeezed ? ReaderScrollerBar.height : 0
            // The reader content sits ABOVE the bar's strip, never underneath it.
            let w = max(contentSize.width, minContentWidth)
            let h = contentSize.height - barSpace
            if abs(doc.frame.width - w) > 0.5 || abs(doc.frame.height - h) > 0.5 {
                doc.frame = NSRect(x: 0, y: 0, width: w, height: h)
            }
            // Never leave the pane mid-scroll when the squeeze ends (or shrinks):
            // clamp the offset into the new valid range, so growing the pane back
            // always lands the content flush at its left edge.
            let maxOffset = max(doc.frame.width - contentView.bounds.width, 0)
            if contentView.bounds.origin.x > maxOffset {
                contentView.scroll(to: NSPoint(x: maxOffset, y: contentView.bounds.origin.y))
                reflectScrolledClipView(contentView)
            }
            bar.isHidden = !squeezed
            if squeezed {
                // NSScrollView is FLIPPED (y=0 is the TOP) — placing the bar at
                // y:0 drew it across the toolbar at the top of the pane (field
                // screenshot). The bar's strip is the BOTTOM edge.
                bar.frame = NSRect(x: 0, y: bounds.height - ReaderScrollerBar.height,
                                   width: bounds.width, height: ReaderScrollerBar.height)
            }
            syncBar()
        }

        private func syncBar() {
            guard !bar.isHidden, let doc = documentView else { return }
            bar.update(viewport: contentView.bounds.width,
                       content: doc.frame.width,
                       offset: contentView.bounds.origin.x)
        }
    }
}

/// The reader pane's always-visible horizontal scrub bar — shown only while the
/// pane is squeezed below the reader's minimum width. A slim track along the
/// bottom with a draggable thumb; click anywhere on the track to jump. Drawn
/// with dynamic system colors, so it adapts to light/dark like every divider.
private final class ReaderScrollerBar: NSView {
    static let height: CGFloat = 14
    var onScrub: ((CGFloat) -> Void)?
    private var fraction: CGFloat = 0
    private var thumbRatio: CGFloat = 1

    func update(viewport: CGFloat, content: CGFloat, offset: CGFloat) {
        thumbRatio = min(max(viewport / max(content, 1), 0.08), 1)
        let maxOffset = max(content - viewport, 1)
        fraction = min(max(offset / maxOffset, 0), 1)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = bounds.insetBy(dx: 6, dy: 4)
        guard track.width > 10 else { return }
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: track, xRadius: track.height / 2, yRadius: track.height / 2).fill()
        NSColor.tertiaryLabelColor.setFill()
        NSBezierPath(roundedRect: thumbRect(in: track),
                     xRadius: track.height / 2, yRadius: track.height / 2).fill()
    }

    private func thumbRect(in track: NSRect) -> NSRect {
        let width = max(track.width * thumbRatio, 28)
        let x = track.minX + (track.width - width) * fraction
        return NSRect(x: x, y: track.minY, width: width, height: track.height)
    }

    override func mouseDown(with event: NSEvent) { scrub(to: event) }
    override func mouseDragged(with event: NSEvent) { scrub(to: event) }
    private func scrub(to event: NSEvent) {
        let track = bounds.insetBy(dx: 6, dy: 4)
        let width = max(track.width * thumbRatio, 28)
        let usable = max(track.width - width, 1)
        let x = convert(event.locationInWindow, from: nil).x - track.minX - width / 2
        onScrub?(min(max(x / usable, 0), 1))
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }
}

/// The drag handle between the reader and the assistant panel. Dragging LEFT widens the
/// panel (compressing the reader); RIGHT narrows it. Writes the persisted `pmInspectorWidth`
/// directly, clamped to `bounds` (min .. the width that leaves the reader its floor). An
/// AppKit view so the resize cursor is a real cursor RECT — SwiftUI's `.onHover` + NSCursor
/// push/pop is unreliable next to the WKWebView reader (the cursor didn't change).
private struct InspectorResizeHandle: NSViewRepresentable {
    @Binding var width: Double
    let bounds: ClosedRange<CGFloat>

    func makeNSView(context: Context) -> NSView { HandleView() }
    func updateNSView(_ nsView: NSView, context: Context) {
        guard let v = nsView as? HandleView else { return }
        v.readWidth = { CGFloat(width) }
        v.writeWidth = { width = Double(min(max($0, bounds.lowerBound), bounds.upperBound)) }
    }

    final class HandleView: NSView {
        var readWidth: (() -> CGFloat)?
        var writeWidth: ((CGFloat) -> Void)?
        private var anchorX: CGFloat = 0
        private var anchorW: CGFloat = 0

        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
        override func mouseDown(with e: NSEvent) {
            anchorX = e.locationInWindow.x
            anchorW = readWidth?() ?? 0
        }
        override func mouseDragged(with e: NSEvent) {
            writeWidth?(anchorW - (e.locationInWindow.x - anchorX))   // drag left → wider
        }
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

    /// The window width below which all three columns no longer fit (the user's
    /// sidebar + list widths plus the reader's room). macOS 26's split view will
    /// NOT compress a live column — runtime `ideal` changes are ignored at the
    /// AppKit metric layer, external `minimumThickness`/frame writes get
    /// clobbered by SwiftUI's next pass, and the platform host just OVERFLOWS
    /// the window and clips (three field rounds + lldb verification, 2026-07-15).
    /// So instead of compressing, the sidebar AUTO-COLLAPSES below this width —
    /// two columns (list ≤ 560 + reader 380) always fit the 1024 window floor —
    /// and returns when the window grows past it again.
    private var sidebarFitThreshold: CGFloat {
        clampedSidebarWidth + clampedListWidth + WindowFloors.readerRoom + WindowFloors.splitDividers
    }

    /// The width the window must GROW back past for an auto-collapsed sidebar to
    /// restore — captured at collapse time. 0 = not auto-collapsed. The goalpost
    /// is FROZEN on purpose: the collapse animation itself perturbs the persisted
    /// column widths (and so the live threshold), and restoring against the live
    /// value made the sidebar flap open/closed on every pixel of a shrink.
    @State private var sidebarRestoreWidth: CGFloat = 0

    /// Collapse/restore the sidebar as the tracked window width crosses the fit
    /// threshold. Driven by `windowWidth` (the resize-notification mirror), so it
    /// runs a beat after the live drag — fine for a visibility toggle. Both
    /// transitions mute the width persisters (SplitWidthPersistenceGate) so the
    /// animation's transient pane widths never overwrite the user's dragged
    /// values. A sidebar the user manually reopens below the threshold stays
    /// open until the next window resize.
    private func reconcileSidebarForWidth() {
        guard windowWidth > 1 else { return }
        if columnVisibilityRaw == "all", windowWidth < sidebarFitThreshold {
            sidebarRestoreWidth = sidebarFitThreshold + 24   // +24: hysteresis
            SplitWidthPersistenceGate.suppress(for: 1.5)
            columnVisibilityRaw = "doubleColumn"
        } else if sidebarRestoreWidth > 0, windowWidth > sidebarRestoreWidth {
            sidebarRestoreWidth = 0
            SplitWidthPersistenceGate.suppress(for: 1.5)
            if columnVisibilityRaw == "doubleColumn" { columnVisibilityRaw = "all" }
        }
    }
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
            .background(WindowStatePersistence(name: "VireoMain"))
            .task { state.startAutoSync() }   // sync on open, then on an interval
            // Scene window openers for the reader tree — it renders inside an
            // AppKit NSScrollView (HorizontalReaderScroller), where
            // @Environment(\.openWindow) is disconnected and silently no-ops.
            .task {
                state.openMessageWindow = { openWindow(id: "message", value: $0) }
                state.openRawSourceWindow = { openWindow(id: "raw-source", value: $0) }
                state.openComposeWindow = { openWindow(id: "compose", value: $0) }
            }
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
            // The assistant panel is NOT SwiftUI's `.inspector` — that GROWS the window on
            // open (adds its width to the right, shoving the leading columns off-canvas). It
            // lives inside the detail column instead, as the reader's sibling (see `detailPane`),
            // so opening/widening it compresses ONLY the reader; sidebar, list, and window width
            // never move.
            // Compose is a modal slab over the WHOLE window — placed AFTER the inspector
            // so its scrim + slab cover the assistant too. (Before the inspector, the
            // assistant column sat uncovered to the right of the compose panel.)
            // While it's up, everything beneath goes hit-test-dead: SwiftUI `.onHover`
            // fires for OVERLAPPED views too (overlays don't occlude hover the way they
            // occlude clicks), so the covered reader/list/sidebar chrome kept pushing
            // its hand/I-beam cursors under the panel. `.onHover` is documented to track
            // the view's hit-testable area, so this is the supported off-switch — and
            // clicks were already blocked by the scrim, so nothing interactive is lost.
            .allowsHitTesting(state.composeDraft == nil)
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
            // Sidebar auto-collapse: below the fit threshold the three columns
            // cannot coexist (see sidebarFitThreshold) — collapse instead of clip.
            .onChange(of: windowWidth) { reconcileSidebarForWidth() }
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
                    .navigationSplitViewColumnWidth(min: WindowFloors.list, ideal: clampedListWidth, max: 560)
            } detail: {
                detailPane
                    // The floor must be declared HERE: SwiftUI's split controller
                    // re-writes every column's AppKit metrics from these modifiers
                    // on each update, so a minimumThickness set from AppKit alone
                    // (WindowStatePersistence) is clobbered back to automatic (-1)
                    // — verified live via lldb. With no floor, the raised
                    // sidebar/list holding priorities shoved the reader off the
                    // window's right edge on shrink instead of compressing the
                    // list back toward its own minimum. The window floor
                    // (880 = 180+320+380) keeps the three minimums always fitting.
                    .navigationSplitViewColumnWidth(min: WindowFloors.readerRoom,
                                                    ideal: WindowFloors.readerRoom)
            }
        }
    }

    /// The detail column: the reader (or Query Workbench) as the flexible pane, with the
    /// assistant panel as a fixed-width, drag-resizable SIBLING to its right when open.
    /// A plain HStack — not a nested split or SwiftUI `.inspector` — so the reader simply
    /// takes the leftover width and the WKWebView reflows to it, with no re-measure loop
    /// (the landmine the old `.inspector`-on-detail placement hit). Opening the panel
    /// compresses only the reader; nothing to its left moves.
    @ViewBuilder private var detailPane: some View {
        HStack(spacing: 0) {
            // The reader keeps a usable minimum width (readerRoom). When the
            // available span drops below it — a small window, or the assistant
            // drawer eating the leftover — the PANE scrolls horizontally
            // instead of compressing: squeezing used to wrap the header into a
            // sliver and shove/clip the content off the window's right edge.
            // At or above the minimum the content width equals the available
            // width, so nothing scrolls and layout is identical to before.
            // (GeometryReader is layout-only here — no @State writes, which is
            // what made the earlier window-width GeometryReader unsafe.)
            // Environment objects are re-injected EXPLICITLY: the scroller hosts
            // this tree in an NSHostingView, which does not inherit the SwiftUI
            // environment from out here. (Scene actions can't be re-injected —
            // the reader's window-opens route through AppState's scene openers.)
            HorizontalReaderScroller(minContentWidth: WindowFloors.readerRoom) {
                Group {
                    if state.queryWorkbenchActive {
                        QueryWorkbenchView()
                    } else {
                        ReaderView()
                    }
                }
                .environmentObject(state)
                .environmentObject(state.llmActivity)
                .environmentObject(state.unreadCounter)
                .environmentObject(state.contactStore)
                .environmentObject(state.folderStore)
                .environmentObject(state.assistant)
                .environmentObject(state.syncEngine)
                .environmentObject(state.syncActivity)
                .environmentObject(state.searchField)
                .environmentObject(appUpdater)
                .tint(Theme.accent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if state.showAssistantDrawer {
                // Leading separator drawn HERE at the detail-column level (not inside the
                // panel) so `.ignoresSafeArea()` reaches the top like the list column's own
                // separator does — a copy nested inside the panel could only span the content.
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 1)
                    .ignoresSafeArea()
                AssistantPanel()
                    .environmentObject(state)
                    .frame(width: clampedInspectorWidth)
                    .frame(maxHeight: .infinity)
                    // Resize handle straddling the separator as an OVERLAY (zero layout width),
                    // so the reader sits FLUSH against the separator — its toolbar rule and the
                    // empty-state divider reach it instead of stopping a handle-width short.
                    .overlay(alignment: .leading) {
                        InspectorResizeHandle(width: $inspectorWidth,
                                              bounds: WindowFloors.inspectorMin...inspectorMaxWidth)
                            .frame(width: 12)
                            .frame(maxHeight: .infinity)
                            .offset(x: -6.5)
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
