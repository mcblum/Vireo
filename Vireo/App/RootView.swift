import SwiftUI
import AppKit
import UniformTypeIdentifiers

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
                } else if state.sidebarSelection == SidebarRoute.scheduled {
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
                    // Inert while fading out too — see `composeScrimFade`.
                    .transition(.composeScrimFade)

                GeometryReader { geo in
                    ComposePanelFrame(draft: draft, size: geo.size)
                        .environmentObject(state)
                        // New draft = new session: the sticky grown-width state
                        // (ComposePanelFrame.everWide) resets with the identity.
                        .id(draft.id)
                }
                // Inert while leaving — see `composePanelSlide`.
                .transition(.composePanelSlide)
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

/// The compose panel's exit: slide out to the trailing edge, and stop taking
/// clicks the moment it starts leaving. A view animating out stays
/// hit-testable for the whole transition, and its body is frozen at its last
/// render, so a condition inside the panel can't switch itself off. Send sits
/// in the panel's bottom-right corner, so a click there during the slide-out
/// pressed Send again and delivered the message twice (owner report,
/// 2026-12-12). In a removal transition the view goes from `identity` to
/// `active`, and a non-animatable value like hit-testing takes the `active`
/// value as soon as the removal starts. Insertion stays a plain move: the
/// panel is clickable from the moment it starts arriving.
private struct HitTestingGate: ViewModifier {
    let isEnabled: Bool
    func body(content: Content) -> some View { content.allowsHitTesting(isEnabled) }
}

extension AnyTransition {
    /// The scrim behind the panel: same rule. A click on the fading scrim
    /// would otherwise be swallowed and minimize whatever draft is open by
    /// then, instead of reaching the control underneath.
    static var composeScrimFade: AnyTransition {
        .asymmetric(
            insertion: .opacity,
            removal: .opacity.combined(
                with: .modifier(active: HitTestingGate(isEnabled: false),
                                identity: HitTestingGate(isEnabled: true))))
    }

    static var composePanelSlide: AnyTransition {
        .asymmetric(
            insertion: .move(edge: .trailing),
            removal: .move(edge: .trailing).combined(
                with: .modifier(active: HitTestingGate(isEnabled: false),
                                identity: HitTestingGate(isEnabled: true))))
    }
}
