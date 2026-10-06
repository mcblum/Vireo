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
        Self.enforceOverlayScrollers() // before any window/scroll view exists
        Telemetry.startIfEnabled()
        MainThreadWatchdog.start()   // stall tripwire — see ARCHITECTURE.md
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
                PlainTextCommands(compose: state.compose)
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
                    .environmentObject(state)
                    .environmentObject(state.llmActivity)
                    .environmentObject(state.assistant)      // scenes don't inherit RootView's env
                    .environmentObject(state.contactStore)   // contact cards from the header
                    .environmentObject(state.folderStore)    // Move to Folder menu items
                    .environmentObject(state.selection)      // ReaderView declares it (windows ignore it)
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
                    .environmentObject(state)
                    .frame(minWidth: 480, minHeight: 360)
            }
        }
        .defaultSize(width: 680, height: 640)

        // Popped-out compose windows — "Open in separate window" on the compose panel.
        WindowGroup(id: "compose", for: UUID.self) { $draftID in
            if let draftID {
                ComposeWindowView(draftID: draftID)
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

        // Edit ▸ Keyboard Shortcuts… — static reference sheet rendered from
        // ShortcutCatalog (info-only for now; editability would make the
        // catalog user data). Needs no environment objects on purpose.
        Window("Keyboard Shortcuts", id: "shortcuts") {
            ShortcutsView()
        }
        .defaultSize(width: 490, height: 700)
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

// MARK: - Observing menu-command views
//
// Selection and undo state live on their own ObservableObjects (SelectionModel /
// UndoModel) so per-click churn doesn't re-evaluate the whole App body. Menu
// items that READ that state must therefore observe the models themselves —
// a plain closure capture would go stale (menus only re-render when an observed
// object of THEIR view publishes). Each also observes AppState for the root
// state it still reads (composeDraft, queryWorkbenchActive, pendingSends).

/// File ▸ Save As… — enabled only with a selected conversation.
private struct SaveAsCommand: View {
    @ObservedObject var state: AppState
    @ObservedObject var selection: SelectionModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        // File ▸ Open in New Window — the row context menu's verb, from the
        // menu bar (menu-bar parity 2026-08-21: every command reachable
        // without a right-click). The selection id IS the row's top message.
        Button("Open in New Window") {
            if let id = selection.selectedMessageID {
                openWindow(id: "message", value: MessageWindowRequest(messageID: id))
            }
        }
        .disabled(selection.selectedMessageID == nil)
        Divider()
        Button("Save As…") { state.exportSelectedMessage() }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(selection.selectedMessageID == nil)
    }
}

/// File ▸ Sync Now — `refreshMail()`, disabled while a sync runs. Its own view
/// observing SyncEngine so the title/enable state stay live without the App
/// body re-evaluating per sync tick. Wording: `SyncControlCopy`.
private struct SyncNowCommand: View {
    let state: AppState
    @ObservedObject var syncEngine: SyncEngine
    var body: some View {
        Button(SyncControlCopy.menuTitle(syncEngine.status)) { state.refreshMail() }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(!SyncControlCopy.isEnabled(syncEngine.status))
    }
}

/// File ▸ Print… — enabled only with a selected conversation.
private struct PrintCommand: View {
    @ObservedObject var selection: SelectionModel
    var body: some View {
        Button("Print…") { MessagePrinter.printCurrentMessage() }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(selection.selectedMessageID == nil)
    }
}

/// Edit ▸ Undo/Redo — the Undo title names the top mailbox op ("Undo Delete")
/// and enable/disable follows the stack, so this view observes UndoModel.
private struct UndoRedoCommands: View {
    @ObservedObject var state: AppState
    @ObservedObject var undoModel: UndoModel
    // Observed directly — AppState's `composeDraft` forwarder is non-published
    // (see ComposeModel), so reading it via `state` here would never re-render.
    @ObservedObject var compose: ComposeModel
    var body: some View {
        Button(compose.composeDraft == nil && !state.queryWorkbenchActive
               ? (state.canUndoSend ? "Undo Send"
                  : undoModel.stack.last.map { "Undo \($0.menuName)" } ?? "Undo")
               : "Undo") {
            // Only a FOCUSED editor's undo — the window's shared manager keeps
            // typing from editors that have closed (UndoRouting).
            if let um = UndoRouting.editorUndoManager(for: NSApplication.shared.keyWindow?.firstResponder),
               um.canUndo {
                um.undo()          // e.g. typing in the rich editor / workbench
            } else {
                state.undo()       // reversible mailbox op
            }
        }
        .keyboardShortcut("z", modifiers: .command)
        .disabled(compose.composeDraft == nil && !state.queryWorkbenchActive
                  && !state.canUndo)

        Button("Redo") {
            UndoRouting.editorUndoManager(for: NSApplication.shared.keyWindow?.firstResponder)?.redo()
        }
        .keyboardShortcut("z", modifiers: [.command, .shift])
        // Mailbox ops have no redo; text editors do.
        .disabled(compose.composeDraft == nil && !state.queryWorkbenchActive)
    }
}

/// Edit ▸ Find ▸ Find… (⌘F) — opens the reader's find-in-message bar for the
/// MAIN window's open conversation (the Message-menu convention). Enabled only
/// with a message open and compose down (the compose panel snapshot-swaps the
/// reader's web view — see PMWebView.setCoveredByOverlay — so there's nothing
/// live to search underneath it). Next/Previous mirror the bar's Enter/⇧Enter.
/// Edit ▸ Paste without Formatting (⇧⌘V) / Remove Formatting (⌘\) — the
/// composer's plain-text verbs (PlainFormatting). Sent down the responder
/// chain, so they act on whichever composer's body has focus (panel or
/// pop-out window) and do nothing anywhere else. ⌥⇧⌘V stays the system's
/// Paste and Match Style.
private struct PlainTextCommands: View {
    // Observed directly — AppState's `composeDraft`/`windowedDrafts`
    // forwarders are non-published (see ComposeModel).
    @ObservedObject var compose: ComposeModel
    private var isComposing: Bool { compose.composeDraft != nil || !compose.windowedDrafts.isEmpty }
    var body: some View {
        Button("Paste without Formatting") {
            NSApp.sendAction(#selector(PMDropTextView.pasteWithoutFormatting(_:)), to: nil, from: nil)
        }
        .keyboardShortcut("v", modifiers: [.command, .shift])
        .disabled(!isComposing)
        Button("Remove Formatting") {
            NSApp.sendAction(#selector(PMDropTextView.removeFormatting(_:)), to: nil, from: nil)
        }
        .keyboardShortcut("\\", modifiers: .command)
        .disabled(!isComposing)
    }
}

private struct FindMenuCommands: View {
    @ObservedObject var state: AppState
    @ObservedObject var selection: SelectionModel
    @ObservedObject var find: ReaderFindModel
    // Observed directly — AppState's `composeDraft` forwarder is non-published.
    @ObservedObject var compose: ComposeModel
    var body: some View {
        Menu("Find") {
            Button("Find…") { find.activate() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(selection.selectedMessageID == nil || compose.composeDraft != nil)
            Button("Find Next") { find.findNext() }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(!find.isVisible || find.query.isEmpty)
            Button("Find Previous") { find.findPrevious() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!find.isVisible || find.query.isEmpty)
        }
    }
}

/// The Message menu's items — reply/snooze/triage verbs for the current
/// selection; every `.disabled` reads the live selection from the model.
/// Message ▸ Insert Template (0.0.55): routes to the ACTIVE composer via
/// AppState.requestedTemplateInsertID (key-window guard on the consumer side —
/// panel and pop-out windows both host ComposeView).
private struct InsertTemplateMenu: View {
    @ObservedObject var state: AppState
    // Observed directly — AppState's `composeDraft`/`windowedDrafts`
    // forwarders are non-published (see ComposeModel).
    @ObservedObject var compose: ComposeModel
    var body: some View {
        Menu("Insert Template") {
            ForEach(state.templates) { tpl in
                Button(tpl.name) { state.requestedTemplateInsertID = tpl.id }
            }
        }
        .disabled(state.templates.isEmpty ||
                  (compose.composeDraft == nil && compose.windowedDrafts.isEmpty))
    }
}

/// Message ▸ Edit as HTML (0.0.81): hands the open draft's body to the
/// source/preview editor, for a designed message the compose vocabulary can't
/// express. Routes like Insert Template — the composer in the KEY window
/// consumes the token. Absent while a draft is already in HTML mode: that
/// editor carries its own way back.
private struct EditAsHTMLButton: View {
    @ObservedObject var state: AppState
    // Observed directly — AppState's `composeDraft`/`windowedDrafts`
    // forwarders are non-published (see ComposeModel).
    @ObservedObject var compose: ComposeModel
    private var openDraftIsHTML: Bool {
        (compose.composeDraft?.isHTMLMode ?? false)
            || compose.windowedDrafts.values.contains { $0.isHTMLMode }
    }
    var body: some View {
        Button("Edit as HTML") { state.requestedEditAsHTMLToken = UUID() }
            .disabled((compose.composeDraft == nil && compose.windowedDrafts.isEmpty) || openDraftIsHTML)
    }
}

/// Message ▸ Add Mailing List (0.0.69) — the browsable path to lists (the
/// Insert Template routing exactly): grouped by folder like the Settings
/// pane, chip lands in the active composer's To field. Observes the STORE
/// (lists live on MailingListStore, not AppState) so the menu stays current.
private struct AddMailingListMenu: View {
    @ObservedObject var state: AppState
    @ObservedObject var lists: MailingListStore
    // Observed directly — AppState's `composeDraft`/`windowedDrafts`
    // forwarders are non-published (see ComposeModel).
    @ObservedObject var compose: ComposeModel
    var body: some View {
        Menu("Add Mailing List") {
            ForEach(lists.lists.filter { $0.folder == nil }) { list in
                Button(list.name) { state.requestedMailingListInsertID = list.id }
            }
            ForEach(lists.folders, id: \.self) { folder in
                Menu(folder) {
                    ForEach(lists.lists.filter { $0.folder == folder }) { list in
                        Button(list.name) { state.requestedMailingListInsertID = list.id }
                    }
                }
            }
        }
        .disabled(lists.lists.isEmpty ||
                  (compose.composeDraft == nil && compose.windowedDrafts.isEmpty))
    }
}

private struct MessageMenuCommands: View {
    @ObservedObject var state: AppState
    @ObservedObject var selection: SelectionModel
    // Observed directly — AppState's `composeDraft` forwarder is non-published
    // (see ComposeModel).
    @ObservedObject var compose: ComposeModel
    /// Fallen suppresses every verb below — vault-only mail has no live
    /// server copy for reply/snooze/archive/trash to act on (owner ruling
    /// 2026-07-23). This generic Message menu has never carried a
    /// Trash-aware Restore item either, so Restore/Delete Forever stay
    /// menu/toolbar-only for now — same scope, same precedent.
    private var isFallenContext: Bool { state.sidebarSelection == "fallen" }
    var body: some View {
        Button("Reply") { state.replyToSelection(all: false) }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(selection.selectedMessageID == nil || compose.composeDraft != nil || isFallenContext)
        Button("Reply All") { state.replyToSelection(all: true) }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(selection.selectedMessageID == nil || compose.composeDraft != nil || isFallenContext)
        // ⇧⌘F belongs to the search bar (focus search), so Forward takes ⌥⌘F;
        // the bare `f` key still works in the list.
        Button("Forward") { state.forwardSelection() }
            .keyboardShortcut("f", modifiers: [.command, .option])
            .disabled(selection.selectedMessageID == nil || compose.composeDraft != nil || isFallenContext)
        Divider()
        // Explicit pairs, not state-reading toggles (the multi-select menu
        // ruling 2026-08-03: a pair can't lie) — the menu bar can't cheaply
        // read the selected thread's live flag/read state.
        Button("Flag") {
            if let id = selection.selectedMessageID { state.setFlaggedThread(true, messageID: id) }
        }
        .keyboardShortcut("l", modifiers: [.command, .shift])
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Button("Unflag") {
            if let id = selection.selectedMessageID { state.setFlaggedThread(false, messageID: id) }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Button("Mark as Read") {
            if let id = selection.selectedMessageID { state.setUnreadThread(false, messageID: id) }
        }
        .keyboardShortcut("u", modifiers: [.command, .shift])
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Button("Mark as Unread") {
            if let id = selection.selectedMessageID { state.setUnreadThread(true, messageID: id) }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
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
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Menu("Remind Me") {
            SnoozeMenuItems { date in state.remindSelection(at: date) } custom: {
                state.customSnoozeRequest = CustomSnoozeRequest(kind: .reminder) { date in
                    state.remindSelection(at: date)
                }
            }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Divider()
        Button("Archive") {
            if let id = selection.selectedMessageID { state.archiveThread(messageID: id) }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        Menu("Move to Folder") {
            MoveToFolderItems(state: state) { folder in
                if let id = selection.selectedMessageID { state.moveThread(messageID: id, to: folder) }
            }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        // Menu-bar parity with the context menus (the 0.0.68 rule). Nothing
        // shows as checked — the menu bar holds only a message id, and
        // resolving its files would mean a notmuch query on every menu open —
        // but both verbs are safe to issue: TriageEngine resolves the
        // per-message reality when the op runs.
        Menu("Add to Folder") {
            AddToFolderItems(state: state,
                       accountMaildirs: [state.accountMaildirInContext].compactMap { $0 }) { folder in
                if let id = selection.selectedMessageID { state.addToFolderForThread(messageID: id, folder: folder) }
            } onRemove: { folder in
                if let id = selection.selectedMessageID { state.removeFromFolderForThread(messageID: id, folder: folder) }
            }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        // Context flip, not a pair: in a spam view the ONLY meaningful spam
        // verb is rescue (the `MessageActions.spamAction` rule) — and unlike
        // flag/read state, the view context IS cheaply observable here.
        if state.isSpamContext(state.sidebarSelection) {
            Button("Not Spam") {
                if let id = selection.selectedMessageID { state.markNotSpamThread(messageID: id) }
            }
            .keyboardShortcut("j", modifiers: [.command, .shift])
            .disabled(selection.selectedMessageID == nil || isFallenContext)
        } else {
            Button("Mark as Spam") {
                if let id = selection.selectedMessageID { state.markSpamThread(messageID: id) }
            }
            .keyboardShortcut("j", modifiers: [.command, .shift])
            .disabled(selection.selectedMessageID == nil || isFallenContext)
        }
        Button("Trash") {
            if let id = selection.selectedMessageID { state.trashThread(messageID: id) }
        }
        .disabled(selection.selectedMessageID == nil || isFallenContext)
        // Change Flock — the assistant's mail-kind correction, when Flocks
        // exist. Current kind isn't cheaply known here, so nothing is
        // disabled in the submenu (the multi-select precedent).
        if state.llm.isConfigured {
            Divider()
            Menu("Change Flock") {
                ChangeFlockItems(current: nil, senderLabel: "This Sender") { kind, remember in
                    guard let id = selection.selectedMessageID else { return }
                    if remember {
                        Task {
                            let addr = await state.senderAddress(ofMessageID: id)
                            state.setMessageKind(messageID: id, kind: kind, sender: addr, remember: true)
                        }
                    } else {
                        state.setMessageKind(messageID: id, kind: kind, sender: nil, remember: false)
                    }
                }
            }
            .disabled(selection.selectedMessageID == nil || isFallenContext)
        }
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

/// Edit ▸ Keyboard Shortcuts… → opens the reference window (see ShortcutsView /
/// ShortcutCatalog). ⌘/ is the de-facto shortcut-help key (Slack, Notion, and
/// friends) and was free here; the compose editor doesn't consume ⌘/, so the
/// menu equivalent fires everywhere.
private struct KeyboardShortcutsCommand: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Keyboard Shortcuts…") { openWindow(id: "shortcuts") }
            .keyboardShortcut("/", modifiers: .command)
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
/// The app-menu trio — Settings, the custom About panel, and "Check for
/// Updates…" just under About — bundled into one `Commands` conformance so
/// the App's `.commands` result builder (10-element cap) stays under budget.
private struct AppMenuCommands: Commands {
    let updater: SPUUpdater
    var body: some Commands {
        CommandGroup(replacing: .appSettings) { SettingsMenuCommand() }
        // Custom About panel (app icon, version, developer credit) in place of the default.
        CommandGroup(replacing: .appInfo) { AboutMenuCommand() }
        // "Check for Updates…" in the app menu, just under "About Vireo".
        CommandGroup(after: .appInfo) {
            CheckForUpdatesCommand(updater: updater)
        }
    }
}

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

    /// Bottom reading-pane layout (the list stacked over the reader). The list
    /// row's minimum height: search bar (toolbarHeight) + filter bar + footer
    /// + at least one summary-height row.
    static let listPaneMin: CGFloat = 180
    /// The window-min reservation for a usable reader ROW below the list
    /// (toolbar + a few lines of content) — the vertical sibling of
    /// `readerRoom`. The list-height drag clamps against it.
    static let readerRoomHeight: CGFloat = 220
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
    /// Namespaces the SPLIT autosave names (not the window frame's) by the
    /// reading-pane layout: the split hierarchy differs per layout, and the
    /// positional paths would otherwise restore one layout's divider positions
    /// onto the other's splits.
    let splitNamespace: String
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
                split.autosaveName = "\(name).\(splitNamespace).\(path)"   // stable per hierarchy position + layout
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

/// Reports the window's content size via the NSWindow resize notification, so the
/// inspector's max (and the bottom layout's list-height clamp) can scale with the
/// window WITHOUT a GeometryReader in the layout tree (which mutated @State
/// mid-layout and jolted the split view on every reader load). Fires only on real
/// window resizes; the callback is dispatched async so it never mutates SwiftUI
/// state inside a layout pass.
private struct WindowSizeReader: NSViewRepresentable {
    var onChange: (CGSize) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = Tracker(); v.onChange = onChange; return v
    }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? Tracker)?.onChange = onChange }

    final class Tracker: NSView {
        var onChange: ((CGSize) -> Void)?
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
            let s = window.contentLayoutRect.size
            guard s.width > 1 else { return }
            DispatchQueue.main.async { [weak self] in self?.onChange?(s) }   // out of the layout pass
        }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}

// The drag handle between sibling panes lives in UI/PaneResizeHandle.swift
// (axis-generic: the assistant inspector + template builder use `.width`, the
// bottom reading-pane layout uses `.height`).

/// Three-pane root: Sidebar | MessageList | Reader. Compose is a sheet.
struct RootView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var appUpdater: AppUpdater
    // Observed directly (not via AppState's non-published `composeDraft` /
    // `minimizedDrafts` / `windowedDrafts` forwarders) so the panel overlay,
    // the draft tray, and the covered-reader animation actually react when
    // compose state changes — see ComposeModel.
    @EnvironmentObject var compose: ComposeModel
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
    /// Where the reading pane sits (Settings ▸ Appearance): beside the list
    /// (three columns) or below it (sidebar + a stacked list-over-reader pane).
    @AppStorage(ReadingPaneLayout.storageKey) private var readingPaneRaw = ReadingPaneLayout.right.rawValue
    /// Persisted list-row height for the BOTTOM layout. The vertical sibling of
    /// `pmContentColWidth` — the two are separate on purpose: a width (320…560)
    /// makes no sense as a height, and sharing a key would hand each layout the
    /// other's geometry on every switch.
    @AppStorage("pmListPaneHeight") private var listPaneHeight = 300.0
    /// Total window content width, tracked live so the inspector's max scales RELATIVE to
    /// the window. Measured on the outermost view (past the inspector) so it reflects the
    /// whole window, not the shrinking content.
    @State private var windowWidth: CGFloat = 1200
    /// …and the height, so the bottom layout's list-height clamp scales with the
    /// window (a height saved on a tall display must not crush the reader row on
    /// a short one).
    @State private var windowHeight: CGFloat = 800

    private var paneLayout: ReadingPaneLayout { ReadingPaneLayout.from(readingPaneRaw) }

    private var clampedSidebarWidth: CGFloat { min(max(sidebarWidth, WindowFloors.sidebar), 380) }
    private var clampedListWidth: CGFloat { min(max(contentColWidth, WindowFloors.list), 560) }

    /// Tallest the list row may go in the bottom layout: whatever leaves the
    /// reader row its room. Window-relative, like the inspector's max.
    private var listPaneMaxHeight: CGFloat {
        max(WindowFloors.listPaneMin, windowHeight - WindowFloors.readerRoomHeight)
    }
    private var clampedListPaneHeight: CGFloat {
        min(max(listPaneHeight, WindowFloors.listPaneMin), listPaneMaxHeight)
    }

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
        // Bottom layout: two columns (sidebar ≤ 380 + the stacked pane's 380
        // room) always fit the 1024 window floor — never auto-collapse.
        guard paneLayout == .right else { return }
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
    private var reservedLeadingWidth: CGFloat {
        // Bottom layout: the list stacks over the reader, so only the sidebar
        // consumes horizontal space to the inspector's left.
        paneLayout == .bottom ? clampedSidebarWidth : clampedSidebarWidth + clampedListWidth
    }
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
            .background(WindowStatePersistence(name: "VireoMain", splitNamespace: paneLayout.rawValue))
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
            .overlay(alignment: .bottomTrailing) { draftTray }
            // The assistant panel is NOT SwiftUI's `.inspector` — that GROWS the window on
            // open (adds its width to the right, shoving the leading columns off-canvas). It
            // lives inside the detail column instead, as the reader's sibling (see `detailPane`),
            // so opening/widening it compresses ONLY the reader; sidebar, list, and window width
            // never move.
            // Compose is a modal slab over the WHOLE window — placed AFTER the inspector
            // so its scrim + slab cover the assistant too. (Before the inspector, the
            // assistant column sat uncovered to the right of the compose panel.)
            // While it's up, everything beneath goes hit-test-dead (SwiftUI `.onHover`
            // fires for OVERLAPPED views too, so covered chrome kept pushing its
            // hand/I-beam cursors under the panel). The off-switch used to be ONE
            // `.allowsHitTesting(composeDraft == nil)` right here on the whole split
            // view — DON'T do that: on macOS 26 the window toolbar is built from
            // items contributed by this subtree (the split view's sidebar toggle, the
            // list column's narrow-mode strip), and toolbar items from a hit-test-dead
            // tree get dropped, which collapses the unified titlebar — the whole UI
            // slid up 52pt under the traffic lights whenever compose opened. The
            // gate now lives INSIDE each column's content instead (SidebarView,
            // MessageListView, detailPane), below the toolbar machinery.
            .overlay { composePanel }
            // Held sends ("Sending — Undo"), above the compose slab so the toast
            // survives the user opening another draft mid-hold.
            .overlay(alignment: .bottom) { sendToasts }
            // Custom snooze/remind + DNS-blocked-unsubscribe sheets, extracted
            // into one modifier: the root chain is at the type-checker's limit
            // (adding ONE more link here failed to type-check), and each sheet
            // needs its own node anyway (the stacked-alert-modifier lesson).
            .modifier(RootSheets(state: state))
            .modifier(NewFolderPrompt(state: state))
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
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: compose.composeDraft?.id)
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: compose.minimizedDrafts.count)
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
            // Window-toolbar chrome (the sidebar toggle, Refresh, Compose, the
            // narrow-mode button strip) draws ABOVE content overlays — hide it
            // while the splash is up so nothing floats over the bird. Returns
            // as the splash fades.
            //
            // The compose panel needs the same thing but CANNOT use this
            // modifier: hiding the toolbar here re-measures the titlebar, and
            // the splash doesn't care (it covers the window) while compose
            // does — the UI shifted up and the traffic lights vanished. It
            // hides the toolbar's item VIEWS instead, which leaves the
            // titlebar's height alone; see WindowToolbarItemHider, mounted on
            // SidebarView. The sidebar toggle needs nothing extra here: it is
            // itself an NSToolbarItem with a view
            // (com.apple.SwiftUI.navigationSplitView.toggleSidebar), so the
            // hider already covers it — `.toolbar(removing: .sidebarToggle)`
            // while composing is what made the band resize (see that file).
            .toolbar(state.showLaunchOverlay ? .hidden : .automatic, for: .windowToolbar)
            .sheet(isPresented: $state.presentAddAccount) {
                AccountForm(original: Account(
                    displayName: "", address: "", username: "",
                    server: state.servers.first?.name ?? "",
                    maildir: "", keychainService: "Vireo", authMethod: .password
                ), isNew: true)
                .environmentObject(state)
            }
            // Track the window's content size to cap `inspectorMaxWidth` and the bottom
            // layout's list height relative to the window. Read from the NSWindow's resize
            // notification (NOT a GeometryReader) — a GeometryReader here mutated @State
            // mid-layout on every message-click/reader relayout, which shoved the whole
            // split view up off the top.
            .background(WindowSizeReader { windowWidth = $0.width; windowHeight = $0.height })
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
                    // The launch splash hides the whole window toolbar, but the
                    // split view's own sidebar toggle rides the titlebar outside
                    // it — remove it while the splash OR the onboarding wizard
                    // covers the window (field reports: a lone toggle floating
                    // over both).
                    .toolbar(removing: state.showLaunchOverlay || state.showOnboarding ? .sidebarToggle : nil)
            } detail: {
                ContentUnavailableView {
                    Label("No mail accounts", systemImage: "tray")
                } description: {
                    Text("Add an account to get started.")
                } actions: {
                    Button("Add Account") { state.presentAddAccount = true }
                }
                // Compose covers this pane — no hover/clicks from under the slab
                // (see ComposeCoveredGate).
                .modifier(ComposeCoveredGate())
            }
        } else if paneLayout == .bottom {
            // Bottom reading pane: sidebar column + ONE detail column holding the
            // list stacked over the reader. The stack is a plain VStack with our
            // own drag handle — NOT VSplitView, which shares HSplitView's
            // re-measure loop around the self-sizing web view (see below).
            NavigationSplitView(columnVisibility: columnVisibility) {
                SidebarView()
                    .navigationSplitViewColumnWidth(min: WindowFloors.sidebar, ideal: clampedSidebarWidth, max: 380)
                    .toolbar(removing: state.showLaunchOverlay || state.showOnboarding ? .sidebarToggle : nil)
            } detail: {
                stackedDetail
                    .navigationSplitViewColumnWidth(min: WindowFloors.readerRoom,
                                                    ideal: WindowFloors.readerRoom)
            }
        } else {
            NavigationSplitView(columnVisibility: columnVisibility) {
                SidebarView()
                    .navigationSplitViewColumnWidth(min: WindowFloors.sidebar, ideal: clampedSidebarWidth, max: 380)
                    // The launch splash hides the whole window toolbar, but the
                    // split view's own sidebar toggle rides the titlebar outside
                    // it — remove it while the splash OR the onboarding wizard
                    // covers the window (field reports: a lone toggle floating
                    // over both).
                    .toolbar(removing: state.showLaunchOverlay || state.showOnboarding ? .sidebarToggle : nil)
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

    /// The bottom layout's detail column: the message list (at its persisted,
    /// drag-resizable height) stacked over the reader row. A plain VStack with
    /// an explicit height + our own handle — the same shape `detailPaneContent`
    /// uses for the assistant sibling, and for the same reason: SwiftUI's
    /// split views re-measure around the self-sizing WKWebView and loop.
    /// MessageListView carries its own ComposeCoveredGate; `detailPane` gates
    /// the reader row.
    /// The list's footer inputs, published up by MessageListView so the
    /// SyncFooter can render at the WINDOW bottom in this layout (the
    /// status-bar position every bottom-preview client uses).
    @State private var listFooter: ListFooterPreference?

    @ViewBuilder private var stackedDetail: some View {
        VStack(spacing: 0) {
            MessageListView()
                .frame(height: clampedListPaneHeight)
            // The pane divider, hand-drawn like every other hairline (the system
            // split dividers are alpha-zeroed; the list's own trailing hairline
            // is right-layout-only).
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 1)
            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Resize handle straddling the divider as an OVERLAY (zero layout
                // height), so the reader row sits FLUSH against the hairline —
                // same mounting as the assistant panel's handle.
                .overlay(alignment: .top) {
                    PaneResizeHandle(.height, value: $listPaneHeight,
                                     bounds: WindowFloors.listPaneMin...listPaneMaxHeight)
                        .frame(height: 12)
                        .frame(maxWidth: .infinity)
                        .offset(y: -6.5)
                }
            // The relocated list footer (sync status / count / Load all) as a
            // window-bottom status bar. The binding proxies the "Load all"
            // click back to the list's own state via the preference's closure.
            if let f = listFooter {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(height: 1)
                SyncFooter(messageCount: f.messageCount, isCapped: f.isCapped,
                           isLoadingAll: f.isLoadingAll,
                           loadAll: Binding(get: { f.isLoadingAll },
                                            set: { if $0 { f.onLoadAll() } }))
            }
        }
        .onPreferenceChange(ListFooterPreference.Key.self) { listFooter = $0 }
    }

    /// The detail column: the reader (or Query Workbench) as the flexible pane, with the
    /// assistant panel as a fixed-width, drag-resizable SIBLING to its right when open.
    /// A plain HStack — not a nested split or SwiftUI `.inspector` — so the reader simply
    /// takes the leftover width and the WKWebView reflows to it, with no re-measure loop
    /// (the landmine the old `.inspector`-on-detail placement hit). Opening the panel
    /// compresses only the reader; nothing to its left moves.
    @ViewBuilder private var detailPane: some View {
        detailPaneContent
            // Compose covers this pane — no hover/clicks from under the slab (gated
            // per-column, not on the split view — see ComposeCoveredGate).
            .modifier(ComposeCoveredGate())
            // …and the reader's web views swap to snapshots while covered: Tahoe
            // WebKit pushes web-process cursor IPC through the compose panel with
            // no hit-test respect (see PMWebView.setCoveredByOverlay). Main-window
            // detail pane ONLY — message windows keep live readers.
            .environment(\.readerCoveredByCompose, compose.composeDraft != nil)
    }

    @ViewBuilder private var detailPaneContent: some View {
        HStack(spacing: 0) {
            // The horizontal squeeze scroller lives INSIDE ReaderView (below its
            // toolbar), so the toolbar always lays out at the true pane width and
            // only the message content pans. The reader takes the leftover width.
            Group {
                if state.queryWorkbenchActive {
                    QueryWorkbenchView()
                } else if state.sidebarSelection == "scheduled" {
                    // The Scheduled nest's rows open in the COMPOSER, so the
                    // reader has nothing to show here — a stale previously-
                    // selected message under the compose slab read as a bug
                    // (field find 2026-07-30). Quiet empty state instead.
                    ContentUnavailableView {
                        Label("Scheduled", systemImage: "paperplane")
                    } description: {
                        Text("Messages here are waiting to send. Click one to review or edit it — it opens in the composer.")
                    }
                } else {
                    ReaderView()
                }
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
                        PaneResizeHandle(.width, value: $inspectorWidth,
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
        if let draft = compose.composeDraft {
            ZStack(alignment: .trailing) {
                Color.black.opacity(0.18)
                    .onTapGesture { state.minimizeCompose() }
                    .transition(.opacity)

                GeometryReader { geo in
                    ComposePanelFrame(draft: draft, size: geo.size)
                        .environmentObject(state)
                        // New draft = new session: the sticky grown-width state
                        // (ComposePanelFrame.everWide) resets with the identity.
                        .id(draft.id)
                }
                .transition(.move(edge: .trailing))
                // The compose subtree can't receive drops inside an overlay (an
                // embedded NSViewRepresentable breaks SwiftUI drop hit-testing),
                // so the panel's drop target lives here, outside it. "composeDrop"
                // is the shared space the editor area reports its frame in, so the
                // drop location resolves to body (inline) vs attach band.
                .coordinateSpace(name: "composeDrop")
                .coordinateSpace(name: RecipientDragState.coordinateSpace)
                .onDrop(of: [.fileURL, .vireoRecipientChip], delegate: ComposePanelDropDelegate(draft: draft))
            }
            // Bottom and sides only — deliberately NOT the top. The panel used
            // to ignore the top safe area too, which put its own bar (pane
            // toggle, pop-out, Close) INSIDE the window's titlebar band. The
            // toolbar lives above the content view in the window's hierarchy,
            // so it drew Refresh/Compose over the panel's header and swallowed
            // every click aimed at the pane toggle — the toggle's preference
            // never changed no matter how often it was pressed (owner report,
            // 2026-09-18). Starting below the band costs nothing and leaves the
            // toolbar's geometry completely alone.
            .ignoresSafeArea(edges: [.bottom, .horizontal])
        }
    }

    /// One "Sending — Undo" toast per held send, stacked oldest-on-top —
    /// plus the Send Later booking ceremony, which shares the slot (both are
    /// "your send is handled" capsules).
    @ViewBuilder private var sendToasts: some View {
        if !state.pendingSends.isEmpty || state.scheduledToast != nil {
            VStack(spacing: 8) {
                ForEach(state.pendingSends) { pending in
                    SendToast(pending: pending, onUndo: { state.undoSend(pending) })
                }
                if let booked = state.scheduledToast {
                    ScheduledSendToast(info: booked)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            // Animated HERE, not on the root chain — that chain is at the
            // type-checker's limit (one more link failed to type-check).
            .animation(.spring(response: 0.32, dampingFraction: 0.86),
                       value: state.scheduledToast?.id)
        }
    }

    /// Minimized drafts as pills at the bottom-right (hidden while the panel is open).
    /// The tray is a window-level overlay, so with the assistant drawer open its
    /// bottom-right corner is the DRAWER's corner — the pills sat on top of the
    /// assistant's own controls (0.0.76 feedback). Shift the tray left by the
    /// drawer's width (+ its 1pt separator) so the pills always float over the
    /// reading pane, whatever the drawer is doing.
    @ViewBuilder private var draftTray: some View {
        if compose.composeDraft == nil && !compose.minimizedDrafts.isEmpty {
            HStack(spacing: 10) {
                ForEach(compose.minimizedDrafts) { DraftPill(draft: $0).environmentObject(state) }
            }
            .padding(20)
            .padding(.trailing, state.showAssistantDrawer ? clampedInspectorWidth + 1 : 0)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// The "New Folder…" prompt (0.0.74). Its OWN node, not folded into
/// `RootSheets`: alert-family modifiers stacked on one node silently drop all
/// but the last (DESIGN.md ▸ destructive actions), and that chain already
/// carries sheets. Menus can't host a text field, so `AddToFolderItems` parks a
/// `NewFolderRequest` on AppState and this resolves it — the
/// `customSnoozeRequest` pattern.
private struct NewFolderPrompt: ViewModifier {
    @ObservedObject var state: AppState
    @State private var name = ""

    func body(content: Content) -> some View {
        content.alert("New Folder", isPresented: Binding(
            get: { state.newFolderRequest != nil },
            set: { if !$0 { state.newFolderRequest = nil; name = "" } }
        )) {
            TextField("Folder name", text: $name)
            Button("Create & Apply") {
                state.newFolderRequest?.apply(name)
                state.newFolderRequest = nil; name = ""
            }
            Button("Cancel", role: .cancel) { state.newFolderRequest = nil; name = "" }
        } message: {
            Text("Create a folder in “\(state.newFolderRequest?.accountDisplayName ?? "")” and file this message in it. Use a slash for a subfolder, like “Work/Clients”.")
        }
    }
}

/// The window root's request-driven sheets, extracted off the main modifier
/// chain — the chain is at the type-checker's limit (one more inline link
/// failed to type-check in reasonable time), and each sheet gets its own node
/// (the stacked-alert-family-modifier lesson: only the last on a node presents).
private struct RootSheets: ViewModifier {
    @ObservedObject var state: AppState

    func body(content: Content) -> some View {
        content
            // Custom snooze/remind date+time pick — menus can't host pickers, so
            // the Custom… items park a request here and this sheet resolves it.
            .sheet(item: $state.customSnoozeRequest) { request in
                CustomSnoozeSheet(request: request) { state.customSnoozeRequest = nil }
            }
            // DNS-blocked unsubscribe hand-off (Pi-hole & friends). The host
            // observes the UnsubscribeEngine from the environment.
            .background { UnsubscribeBlockedSheetHost() }
            // The abuse-report review sheet (0.0.57), on its own node for the
            // same reason — one sheet-family modifier per node.
            .background { AbuseReportSheetHost() }
    }
}
