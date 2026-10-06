import SwiftUI
import AppKit
import Sparkle

/// The SwiftUI app. Wires the root window: sidebar | message list | reader,
/// with compose presented as a sheet over it. NOT the entry point: that is
/// `VireoLauncher`, which runs this only when the process may own the mail
/// store (a refused second copy never builds any of it — LaunchPlan).
struct VireoApp: App {
    @StateObject private var state: AppState
    /// Sparkle auto-updater + gentle-reminder toast (auto-check, silent download; see Updater.swift).
    @StateObject private var appUpdater = AppUpdater()
    /// Notification clicks (snooze wake-ups, nest alerts) route back into AppState.
    @NSApplicationDelegateAdaptor(NotificationDelegate.self) private var notificationDelegate

    init() {
        // The single-instance lock, overlay scrollers, crash reporting and the
        // stall watchdog all ran in VireoLauncher, in that order, BEFORE this —
        // so a crash during app-state init is still captured for opted-in users.
        // (`state` keeps an explicit initializer rather than an inline default so
        // AppState is only ever built here, after the launcher's gate.)
        _state = StateObject(wrappedValue: AppState())
    }

    /// Force overlay scroll bars inside Vireo regardless of the system setting.
    ///
    /// Legacy (always-visible) scrollers — "Show scroll bars: Always", or
    /// "Automatically" with a scroll-wheel mouse attached — drive SwiftUI's
    /// hosting scroll view and AppKit tiling into infinite layout recursion at
    /// launch: `_layoutSubtreeWithOldSize:` ↔ `-[NSScrollView tile]` via
    /// `_updateBetweenScrollersView` until the stack dies (EXC_BAD_ACCESS).
    /// GlitchTip issue 40 — six launch crashes across 0.0.37–0.0.45, only on
    /// the one beta machine that pairs a mouse with a big store. Writing the
    /// app's own defaults domain outranks NSGlobalDomain, so this pins Vireo
    /// to overlay style without touching the system-wide preference. Ruled
    /// 2026-07-16: a launch crash outweighs scroller aesthetics; revisit if
    /// always-visible fans object.
    static func enforceOverlayScrollers() {
        AppDefaults.store.set("WhenScrolling", forKey: "AppleShowScrollBars")
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                // @AppStorage defaults to UserDefaults.standard, which no test seam
                // can relocate; route every scene through AppDefaults.store (== .standard
                // in the shipping app) so the XCTest host's views read and write its
                // scratch suite — not the developer's real what's-new marker, column
                // widths, etc. (TestHostIsolation). Scenes don't inherit it: one per scene.
                .defaultAppStorage(AppDefaults.store)
                .environmentObject(state)
                .environmentObject(state.llmActivity)   // so the list can show verdicts inline
                .environmentObject(state.unreadCounter) // sidebar badge counts, isolated from AppState
                .environmentObject(state.contactStore)  // harvested contacts, isolated from AppState
                .environmentObject(state.folderStore)   // folder cache/hidden/order, isolated from AppState
                .environmentObject(state.assistant)     // assistant busy/retry/models, isolated from AppState
                .environmentObject(state.syncEngine)    // sync status/last-sync, isolated from AppState
                .environmentObject(state.syncActivity)  // high-frequency sync progress, isolated from AppState
                .environmentObject(state.searchField)  // live typing, isolated the same way
                .environmentObject(state.selection)    // per-click selection churn, isolated the same way
                .environmentObject(state.mailTicker)   // per-sync inboxVersion/mailArrived, isolated the same way
                .environmentObject(state.undoModel)    // undo stack/toast churn, isolated the same way
                .environmentObject(state.compose)      // compose draft/pill/window churn, isolated the same way
                .environmentObject(state.readerFind)   // ⌘F find-bar churn, isolated the same way
                .environmentObject(state.unsubscribeEngine) // blocked-sheet request, isolated from AppState
                .environmentObject(state.abuseReportEngine) // report sheet, same isolation
                .environmentObject(appUpdater)          // drives the sidebar "Relaunch to update" pill
                // Floor only; the real min (WindowFloors) is enforced
                // authoritatively on the window in WindowStatePersistence.
                .frame(minWidth: WindowFloors.windowMinWidth,
                       minHeight: WindowFloors.windowMinHeight)
                .onAppear {
                    NotificationDelegate.state = state
                    MailtoRouter.shared.handler = { state.openMailto($0) }
                }
                // mailto:, when Vireo is the default mail client. TWO receivers
                // on purpose, both funnelling into the de-duplicating router:
                // which one macOS actually calls depends on whether SwiftUI's
                // scene machinery or the app delegate wins the URL, and that
                // has moved between OS releases. The router drops the second
                // copy, so one link is always one draft (MailtoRouter).
                .onOpenURL { MailtoRouter.shared.open($0) }
                // THIS is what stops the duplicate WINDOW — separate problem
                // from who receives the URL. A WindowGroup answers an external
                // event (a URL open) by instantiating ITSELF again; the window
                // already on screen then showed the same shared-state draft,
                // so one mail link gave two windows and one message (reported
                // 2026-09-16). Declaring that an EXISTING window prefers/allows
                // every external event makes SwiftUI route to that window
                // instead of building a new one. Taking the URL in the app
                // delegate alone did NOT fix this — the scene opens the window
                // whether or not anything consumes the URL.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .handlesExternalEvents(matching: ["*"])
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
            //
            // The selection/undo-dependent menu items below live in their own
            // observing views: selection and the undo stack moved off AppState
            // (SelectionModel / UndoModel), so the App body no longer
            // re-evaluates per click — each item view observes the model it
            // reads, keeping enable/disable and the Undo title live.
            CommandGroup(after: .newItem) {
                // File ▸ Sync Now ⇧⌘N (2026-10-02 — ⌘R is Reply; ⇧⌘N is
                // Apple Mail's Get All New Mail). Same verb as the list
                // header's sync button.
                SyncNowCommand(state: state, syncEngine: state.syncEngine)
                Divider()
                SaveAsCommand(state: state, selection: state.selection)
            }
            // File ▸ Print… — prints the reader's currently-displayed message via
            // the registered web view (see MessagePrinter). Disabled with nothing
            // selected; a no-op in DEV_NO_WEBKIT builds (no web view ever registers).
            CommandGroup(replacing: .printItem) {
                PrintCommand(selection: state.selection)
            }
            // ⌘Z is contextual: inside a text editor (the composer, the Query
            // Workbench) it drives that editor's own undo/redo via the focused
            // responder's undo manager; anywhere else it replays the last reversible
            // mailbox op (trash / archive / move / mark spam) via AppState.undo().
            // See UndoableOperation.
            CommandGroup(replacing: .undoRedo) {
                UndoRedoCommands(state: state, undoModel: state.undoModel, compose: state.compose)
            }
            // Edit ▸ Find — find-in-message for the reader's open conversation
            // (the main window's reader, like the Message menu's verbs). The
            // leaf view observes the models so enable/disable stays live.
            // View ▸ the view settings (Reading Pane, Text Size, Theme, the
            // Show/Hide toggles) — mirrors of Settings ▸ Appearance via the
            // same @AppStorage keys, so the two stay in lockstep (ViewMenu.swift).
            CommandGroup(after: .sidebar) {
                ViewMenuItems(state: state, selection: state.selection, assistant: state.assistant)
            }
            CommandGroup(after: .pasteboard) {
                PlainTextCommands()
                Divider()
                FindMenuCommands(state: state, selection: state.selection,
                                 find: state.readerFind, compose: state.compose)
                Divider()
                // Edit ▸ Keyboard Shortcuts… — the reference sheet (ShortcutsView).
                KeyboardShortcutsCommand()
            }
            // Message menu — reply verbs for the current selection, Mail-style.
            // (⌘R is safe from the web view's reload: content JS/navigation are
            // ours, and menu key equivalents win over responder-chain handling.)
            CommandMenu("Message") {
                MessageMenuCommands(state: state, selection: state.selection, compose: state.compose)
                Divider()
                InsertTemplateMenu(state: state, compose: state.compose)
                AddMailingListMenu(state: state, lists: state.mailingLists, compose: state.compose)
                EditAsHTMLButton(state: state, compose: state.compose)
            }
            // Settings / About / Check for Updates, bundled into ONE Commands
            // node: the .commands result builder tops out at 10 elements, and
            // View ▸ Reading Pane made 11.
            AppMenuCommands(updater: appUpdater.updater)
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
                    .defaultAppStorage(AppDefaults.store)
                    .environmentObject(state)
                    .environmentObject(state.llmActivity)
                    .environmentObject(state.assistant)      // scenes don't inherit RootView's env
                    .environmentObject(state.contactStore)   // contact cards from the header
                    .environmentObject(state.folderStore)    // Move to Folder menu items
                    .environmentObject(state.selection)      // ReaderView declares it (windows ignore it)
                    .environmentObject(state.mailTicker)     // ReaderView declares it (#13)
                    .environmentObject(state.compose)        // ReaderView declares it too (see ComposeModel)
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
                    .defaultAppStorage(AppDefaults.store)
                    .environmentObject(state)
                    .frame(minWidth: 480, minHeight: 360)
            }
        }
        .defaultSize(width: 720, height: 640)

        // Embedded-forward windows — a forward card's "Open in New Window"
        // link: the rfc822 part alone, read-only, at full width. Keyed by the
        // request so re-opening the same card fronts the existing window.
        WindowGroup(id: "embedded-message", for: EmbeddedMessageWindowRequest.self) { $request in
            if let request {
                EmbeddedMessageWindowView(request: request)
                    .defaultAppStorage(AppDefaults.store)
                    .environmentObject(state)
                    .frame(minWidth: 480, minHeight: 360)
            }
        }
        .defaultSize(width: 680, height: 640)

        // Popped-out compose windows — "Open in separate window" on the compose panel.
        WindowGroup(id: "compose", for: UUID.self) { $draftID in
            if let draftID {
                ComposeWindowView(draftID: draftID)
                    .defaultAppStorage(AppDefaults.store)
                    .environmentObject(state)
                    // Scenes do NOT inherit RootView's environment (see the
                    // Settings window below). RecipientTokenField reads the
                    // contact store for autocomplete — without this, the first
                    // keystroke in To/Cc/Bcc here is an assertion crash
                    // (found live: pop-out compose, 2026-08-31).
                    .environmentObject(state.contactStore)
                    // ComposeWindowView's whole existence is keyed off
                    // windowedDrafts — must observe ComposeModel, not AppState.
                    .environmentObject(state.compose)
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
                .defaultAppStorage(AppDefaults.store)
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
                .defaultAppStorage(AppDefaults.store)
        }
        .windowResizability(.contentSize)

        // "What's New in Vireo" — auto-shown once per version on launch (see
        // RootView's gate) and on demand from the Help menu.
        Window("What's New in Vireo", id: "whatsnew") {
            WhatsNewView()
                .defaultAppStorage(AppDefaults.store)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // Edit ▸ Keyboard Shortcuts… — static reference sheet rendered from
        // ShortcutCatalog (info-only for now; editability would make the
        // catalog user data). Needs no environment objects on purpose.
        Window("Keyboard Shortcuts", id: "shortcuts") {
            ShortcutsView()
                .defaultAppStorage(AppDefaults.store)
        }
        .defaultSize(width: 490, height: 700)
        .defaultPosition(.center)

        // Help ▸ Report an Issue… — in-app form that posts to the GlitchTip
        // instance (see ReportIssueView / IssueReporter).
        Window("Report an Issue", id: "report-issue") {
            ReportIssueView()
                .defaultAppStorage(AppDefaults.store)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // Post-crash "what were you doing?" note, offered by RootView's alert on
        // the launch after a crash (opted-in users only — see CrashFeedbackView).
        Window("Help Fix a Crash", id: "crash-feedback") {
            CrashFeedbackView()
                .defaultAppStorage(AppDefaults.store)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

// MARK: - Observing menu-command views
//
// Selection and undo state live on their own ObservableObjects (SelectionModel /
// UndoModel) so per-click churn doesn't re-evaluate the whole App body. Menu
// items that READ that state must therefore observe the models themselves —
// a plain closure capture would go stale (menus only re-render when an observed
// object of THEIR view publishes). Each also observes AppState for the root
// state it still reads (composeDraft, queryWorkbenchActive, pendingSends).
//
// Those views live beside the features they drive (#26), e.g.
// Features/Reader/MessageCommands.swift; the window root is App/RootView.swift.
