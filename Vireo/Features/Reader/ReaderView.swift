import SwiftUI

/// Payload for a standalone reader window ("Open in New Window"): the thread
/// containing `messageID`, or — when `solo` — just that message. The toolbar
/// button follows acting-message semantics: with a conversation block selected
/// (the accent-outline highlight) it opens THAT message alone; otherwise the
/// whole thread. Hashable so the WindowGroup keys windows by it — re-opening
/// the same request fronts the existing window.
struct MessageWindowRequest: Codable, Hashable {
    let messageID: String
    var solo = false
}

/// Anchor module 1. Shows the selected message. **Reader** mode restyles the
/// body into our typography (reader.css) with remote content blocked; **Original**
/// mode shows the sender's own markup. Images stay blocked until "Load images".
struct ReaderView: View {
    @EnvironmentObject var assistant: AssistantEngine
    @EnvironmentObject var state: AppState
    @EnvironmentObject var selection: SelectionModel  // the reader FOLLOWS selection — observed
                                                      // here, not via AppState (per-click isolation)
    @EnvironmentObject var activity: LLMActivityLog   // assistant verdict banner
    // Observed directly (not via AppState's non-published `composeDraft`
    // forwarder) so the reader actually reacts when compose opens/closes —
    // see ComposeModel.
    @EnvironmentObject var compose: ComposeModel
    /// The system appearance. Reader mode follows it (so a plain-text or restyled
    /// message goes dark with the rest of the app); Original mode stays on white.
    @Environment(\.colorScheme) private var colorScheme
    /// Embedded forward cards open in their own window (`pmembed:` clicks).
    @Environment(\.openWindow) private var openWindow
    /// Text Size setting — changes re-render this view, which rebuilds the web
    /// document with the new `--body-size`, so the OPEN message re-typesets live.
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    private var textSize: TextSize { TextSize.from(textSizeRaw) }
    /// Settings ▸ Appearance ▸ "Summary in message view" — hides the reader's
    /// summary strip only (the message LIST's summary preview is its own
    /// setting, pmListPreview). UserDefaults-backed like TextSize on purpose:
    /// views re-render off `@AppStorage` — never an AppState `@Published`.
    @AppStorage(ReaderView.showSummaryInReaderKey) private var showSummaryInReader = true
    static let showSummaryInReaderKey = "pmShowReaderSummary"
    /// Settings ▸ Appearance ▸ "Message view" — which mode a newly opened message
    /// starts in (`ReaderOpenMode`; Automatic = by HTMLMailKind), and whether
    /// flipping the toggle sticks as you move down the list.
    /// Sticky was the old (only) behavior: switching ONE message to Original left
    /// every message after it in Original, which reads as the app forgetting your
    /// default rather than honoring a per-message choice.
    @AppStorage(ReaderView.defaultModeKey) private var defaultModeRaw = ReaderOpenMode.fallback.rawValue
    @AppStorage(ReaderView.keepModeAcrossMessagesKey) private var keepModeAcrossMessages = false
    static let defaultModeKey = "pmReaderDefaultMode"
    static let keepModeAcrossMessagesKey = "pmReaderKeepMode"
    private var openSetting: ReaderOpenMode { ReaderOpenMode(storedValue: defaultModeRaw) }
    /// The mode the setting opens `m` in (Automatic classifies its HTML).
    private func defaultMode(for m: ParsedMessage?) -> Mode {
        openSetting.mode(for: m.map { HTMLMailKind.classify($0) } ?? .textLike)
    }

    /// When set, this reader is a standalone window showing THIS thread, instead of
    /// following the main window's selection. Such windows show the conversation
    /// (they don't follow the global single-message focus).
    var overrideMessageID: String? = nil
    /// Standalone window opened on ONE message (a selected conversation block's
    /// "Open Message in New Window") — the thread is scoped to just that message.
    var soloMessage: Bool = false
    private var sourceID: Message.ID? { overrideMessageID ?? selection.selectedMessageID }
    private var isWindow: Bool { overrideMessageID != nil }

    @State private var messages: [ParsedMessage] = []   // the whole thread, oldest → newest
    @State private var loadFailed = false               // showThread threw even after reconcile — show an error, not a blank
    @State private var reconciling = false              // reconciling a stale index path (notmuch new) — show a spinner
    @State private var hoveredLink: LinkHoverInfo?      // link under the pointer → the destination capsule (LinkHover.swift)
    /// Seeded from `defaultMode` on first appearance and re-seeded per message
    /// unless the user asked the choice to stick (see keepModeAcrossMessages).
    @State private var mode: Mode = .reader
    @State private var didSeedMode = false
    @State private var loadRemote = false
    // Local mirrors of the open message's tags, for responsive toolbar icons
    // (the index update is async; we don't reload the message to see it).
    @State private var flagged = false
    /// Flag micro-bounce trigger — bumped ONLY in the flag gesture closures
    /// (never by the `flagged` reseeds on selection change / thread load).
    @State private var flagPop = 0
    @State private var unread = false
    // "Discard Draft" pending confirmation (destructive → always confirm) —
    // one item-based dialog for every reader discard path: the toolbar button,
    // the Delete key, and the web-view body menu.
    @State private var draftToDiscard: ParsedMessage?
    // "Delete Forever" pending confirmation (Fallen's escape hatch) — the
    // overflow menu and the toolbar cluster both report into this one item.
    @State private var deleteForeverTarget: [String]?
    // This reader's window + Delete-key monitor (see installDeleteMonitor).
    @State private var hostWindow: NSWindow?
    @State private var deleteMonitor: Any?
    // Reader-side translation (band above the conversation; MessageTranslation.swift).
    @StateObject private var translator = MessageTranslationEngine()

    enum Mode: String, CaseIterable { case reader = "Reader", original = "Original" }

    /// The ACTIVE message within the open conversation — highlighted in place (the
    /// whole thread stays visible) and made the target of the toolbar actions.
    /// Reset when the open thread changes.
    ///
    /// The conversation is always shown whole (owner review 2026-10-02: "when a
    /// conversation opens in the reading pane, put its full message history
    /// there"). A list child-row click (`focusedMessageID`) used to collapse the
    /// reader to that ONE message ("Conversation · Message 9 of 9"); it now JUMPS:
    /// the message becomes this in-thread selection and scrolls into view. In the
    /// main reader the two stay mirrored — a block click here sets
    /// `focusedMessageID` too (`conversationSelection`), so the list's active
    /// row follows (ListSelectionLevel).
    @State private var selectedInThread: String? = nil
    /// The jump request ConversationView scrolls to (a list child-row click, or
    /// a focus that arrived with the thread load). Token-keyed so re-jumping to
    /// the same message scrolls again.
    @State private var revealInThread: ConversationReveal?

    /// The in-conversation selection, if it's still part of the open thread.
    private var selectedMessage: ParsedMessage? {
        guard let sid = selectedInThread else { return nil }
        return messages.first { $0.id == sid }
    }
    /// Whether the toolbar should act on ONE message (a collapsed focus or an in-thread
    /// selection) rather than the whole conversation.
    private var actsOnSingleMessage: Bool { selectedMessage != nil }

    /// The message the toolbar/metadata act on: the collapsed-focused one, else the
    /// in-conversation selection, else the latest.
    private var activeMessage: ParsedMessage? { selectedMessage ?? messages.last }

    /// What Reply/Forward quote: the focused/selected message if there is one, else the
    /// most recent message NOT sent by us — so a thread reply quotes the latest inbound
    /// reply, not our own last send and not the thread's root.
    private var replyTarget: ParsedMessage? { selectedMessage ?? state.replyTarget(in: messages) }

    /// Attachments to surface: the focused message's, else every attachment in the
    /// thread (paired with its owning message id, needed to fetch the bytes).
    /// The event card's own .ics is suppressed — the card IS its presentation.
    private var displayedAttachments: [(att: Attachment, messageID: String)] {
        let all: [(att: Attachment, messageID: String)]
        all = messages.flatMap { m in m.attachments.map { (att: $0, messageID: m.id) } }
        return Self.suppressingCardAttachment(all,
                                              cardMessageID: resolvedInvite?.messageID,
                                              cardPartID: resolvedInvite?.partID)
    }

    /// Attachment chips minus the calendar part the event card presents — its
    /// chip would be a duplicate (owner ruling 2026-07-19; Open in Calendar
    /// covers opening it). Keyed to the exact message+part: other attachments
    /// on the message keep their chips, and an .ics that DIDN'T parse (no
    /// card) falls back to a normal chip. Pure pin for tests.
    nonisolated static func suppressingCardAttachment(
        _ items: [(att: Attachment, messageID: String)],
        cardMessageID: String?, cardPartID: Int?
    ) -> [(att: Attachment, messageID: String)] {
        guard let cardMessageID, let cardPartID else { return items }
        return items.filter { !($0.messageID == cardMessageID && $0.att.partID == cardPartID) }
    }

    var body: some View {
        // The toolbar stays mounted in every state — so the Assistant toggle on its
        // right is always reachable, and its bottom divider lines up with the message
        // list's search header and the assistant panel's header (all toolbarHeight).
        VStack(spacing: 0) {
            toolbar(activeMessage)
            Divider()
            // ⌘F find bar — the reader-top full-width strip (the summary
            // strip's geometry idiom). Main reader only: Edit ▸ Find drives
            // the MAIN window's reader (the Message-menu convention), so
            // standalone windows never mount it. Placed at the pane's true
            // width, above the squeeze scroller, so it never pans.
            // LOAD-BEARING guard, not just a style choice: the "message"
            // scene does not inject ReaderFindModel (VireoApp.swift), so
            // mounting the host in a standalone window is an instant
            // EnvironmentObject assertion crash — the pop-out-compose
            // ContactStore bug's shape (2026-08-31). Find-in-window needs a
            // per-window model injected into that scene, not this guard gone.
            if !isWindow { ReaderFindBarHost() }
            if sourceID == nil {
                BirdOnWireEmptyState(
                    message: selection.selectedMessageIDs.count > 1 ? "\(selection.selectedMessageIDs.count) messages selected" : "No message selected")
            } else {
                // Everything below the toolbar rides the horizontal squeeze
                // scroller: content holds the reader's minimum width and pans
                // (with the bottom scrub bar) when the pane is narrower, while
                // the toolbar above ALWAYS lays out at the true pane width —
                // its "…" overflow keeps it fitting, and the inspector toggle
                // stays reachable without scrolling (field spec, 2026-07-15).
                // Environment objects are re-injected: the scroller hosts this
                // subtree in an NSHostingView, which doesn't inherit them.
                HorizontalReaderScroller(minContentWidth: WindowFloors.readerRoom) {
                    scrolledContent
                        .environmentObject(state)
                        .environmentObject(selection)
                        .environmentObject(compose)
                        .environmentObject(assistant)
                        .environmentObject(activity)
                        .environmentObject(state.unreadCounter)
                        .environmentObject(state.contactStore)
                        .environmentObject(state.folderStore)
                        .environmentObject(state.syncEngine)
                        .environmentObject(state.syncActivity)
                        .environmentObject(state.searchField)
                        .tint(Theme.accent)
                }
            }
        }
        // Advertise the reader's hard squeeze floor and clip overflow rather than fighting
        // the pane: the detail split item's minimumThickness is pinned to readerFloor (see
        // WindowStatePersistence), so as the inspector widens the reader compresses to ~120pt.
        // The message-selected chrome (the `.fixedSize()` mode Picker + date/account column in
        // metadataBox) then clips cleanly instead of imposing a large content-derived minimum —
        // which is what made the reader behave identically with or without a selection.
        .frame(minWidth: WindowFloors.readerFloor, maxWidth: .infinity,
               maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .task(id: sourceID) {
            // A new message starts in the user's default view unless they asked
            // the Reader/Original choice to carry across messages. The first
            // message of a session seeds from the default either way — "keep the
            // choice" carries a choice the user actually made, not `mode`'s
            // arbitrary initial value.
            // Mode/images seeding happens INSIDE load(), in one shot with the
            // thread publish — seeding here first rendered the default and
            // then flipped to the saved sender view a beat later ("it
            // shouldn't flash" — owner, 2026-07-29).
            await load()
            // Summarize-on-view: a conversation you actually settle on gets a
            // summary if it has none. The 2s dwell + task cancellation (keyed on
            // sourceID) make arrowing through the list free — only the thread
            // you stay on costs a model call.
            // Undecided suspects are never summarized (0.0.63 posture) — the
            // Spam?/Not Spam answer comes first; Not Spam re-triggers via the
            // tag change reloading the thread.
            guard state.llm.isConfigured, state.llm.summaries, let id = sourceID,
                  activity.byMessage[id]?.summary == nil,
                  !threadHoldsUndecidedSuspect else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            resummarize(id)
        }
        // Resolve the open thread's invite (if any) — keyed to the invite-bearing
        // message so thread switches and in-thread focus changes retarget it.
        // nil when the part is absent or unparseable, which both hides the card
        // and returns the .ics attachment chip (the fallback presentation).
        .task(id: calendarInviteMessage?.id) {
            guard let m = calendarInviteMessage, let part = m.calendarPart,
                  let invite = await state.calendarInvite(for: m),
                  calendarInviteMessage?.id == m.id else { resolvedInvite = nil; return }
            resolvedInvite = ResolvedCalendarInvite(messageID: m.id, partID: part.partID, invite: invite)
        }
        // When new mail is indexed, silently refresh the open thread so a reply
        // that just arrived shows up without re-opening it (no veil, no re-mark).
        .onChange(of: state.inboxVersion) { Task { await refreshOpenThread() } }
        // Reminder set/changed/cancelled → re-render so the reminder strip
        // appears/updates/hides live (ReminderStore is its own ObservableObject;
        // the strip reads `remindersTick` to register the dependency).
        .onReceive(state.reminders.objectWillChange) { Task { @MainActor in remindersTick &+= 1 } }
        // Selecting a message in the conversation retargets the toolbar — keep the flag /
        // unread button state in sync with the now-active message. (⌘F is deliberately
        // NOT dismissed here: find spans every rendered block of the thread — owner
        // ruling 2026-07-19 — so an in-thread selection doesn't change what's searched.)
        .onChange(of: selectedInThread) {
            flagged = activeMessage.map(state.effectiveIsFlagged) ?? false
            unread = activeMessage?.isUnread ?? false
        }
        // The find bar's count + highlight belong to ONE rendered document —
        // any change to what the reader displays (a different thread, a mode
        // flip, a sub-message focus, compose covering the pane) invalidates
        // them, so the bar closes rather than showing stale results.
        // dismiss() equality-guards, so these are free when the bar is closed.
        .onChange(of: loadedID) { dismissFindOnDisplayChange() }
        // Link-hover destination capsule: the sink rides the environment down
        // to every rendered web view (the readerCoveredByCompose idiom); the
        // capsule floats bottom-leading and never takes hits. A display
        // change drops it — a stale destination is worse than none.
        .environment(\.onLinkHover) { hoveredLink = $0 }
        .overlay(alignment: .bottomLeading) {
            if let hoveredLink {
                LinkHoverCapsule(display: LinkHoverDisplay.display(for: hoveredLink))
                    .padding(10)
            }
        }
        // Translations anchor inline (pull-based via displayTranslation), so a
        // display change only resets the band's TRANSIENT chrome — an
        // in-flight call or an error for a message no longer on screen. Rides
        // the link capsule's closures to spare the reader body another
        // modifier (its type-check budget is already tight).
        .onChange(of: loadedID) { hoveredLink = nil; translator.clear() }
        .onChange(of: selectedInThread) { hoveredLink = nil; translator.clear() }
        .onChange(of: mode) { dismissFindOnDisplayChange(); rememberViewChoice() }
        // Changing the default in Settings retargets the OPEN message too — when
        // the choice isn't sticky, nothing else would show the new default until
        // the next message, which reads as the setting doing nothing.
        .onChange(of: defaultModeRaw) { if !keepModeAcrossMessages { mode = defaultMode(for: messages.last) } }
        // A list child-row click jumps within the (always whole) conversation —
        // the display doesn't change, so ⌘F stays open (it spans every block).
        .onChange(of: selection.focusedMessageID) { _, id in jumpToFocusedMessage(id) }
        .onChange(of: compose.composeDraft != nil) { _, composeOpen in
            if composeOpen { dismissFindOnDisplayChange() }
        }
        // One dialog for every reader discard path (toolbar / Delete key /
        // web-view body menu) — its own node, per the one-alert-per-node rule.
        .modifier(DraftDiscardConfirm(item: $draftToDiscard, discard: { discardDraft($0) }))
        .modifier(FallenDeleteForeverConfirm(item: $deleteForeverTarget, count: { $0.count },
                                                deleteForever: { state.deleteForeverFromFallen(messageIDs: $0) }))
        // The hosting window, to scope the Delete-key monitor to THIS reader.
        .background(WindowReader { hostWindow = $0 })
        .onAppear { installDeleteMonitor() }
        .onDisappear {
            if let m = deleteMonitor { NSEvent.removeMonitor(m); deleteMonitor = nil }
        }
    }

    /// The below-toolbar content — everything that rides the horizontal squeeze
    /// scroller (see body). Vertical stacking preserved exactly as it was when
    /// these lived directly in the body's VStack.
    @ViewBuilder private var scrolledContent: some View {
        VStack(spacing: 0) {
            // Fixed chrome — the subject/metadata bar stays mounted across switches;
            // only its text/state updates, so it never re-flows. The body is mounted
            // ONLY once there's a message: on a switch `messages` stays non-empty (the
            // old thread holds until the new one loads), so the web view persists; on
            // FIRST open `messages` is briefly empty, and mounting the body then showed
            // an empty ConversationView — the collapsed-pane / stray-scrollbar flash.
            if let active = activeMessage {
                metadataBox(active, count: messages.count)
                    // Summarize-on-answer (0.0.76): the summarize-on-view task
                    // is keyed to the thread, so it runs ONCE per selection —
                    // and bails while the Spam?/Not spam question is open.
                    // Answering Not spam clears the gate on a thread that is
                    // still selected, which left the strip at "No summary yet"
                    // until the user left and came back. Watch the gate: the
                    // moment it clears on the open thread, request the summary
                    // — no 2s dwell, the user just acted on this message.
                    // Hung HERE, not on the root chain — that chain is at the
                    // type-checker's limit (one more modifier failed to build).
                    .onChange(of: threadHoldsUndecidedSuspect) { summarizeOnAnswer(wasHeld: $0, isHeld: $1) }
                summaryStrip()
                reminderStrip()
                calendarInviteStrip()
                TranslationBand(engine: translator)
                assistantBanner(active)
                suspectedSpamBanner(active)
                if !displayedAttachments.isEmpty { attachmentBar }
                Divider()
                messageBody()
            } else if loadFailed {
                // A genuine load failure (couldn't read the message even after reconciling).
                // Never a silent blank — say so and offer a retry (which re-runs load()).
                ContentUnavailableView {
                    Label("Couldn’t load this conversation", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("One of its messages couldn’t be read from the local index.")
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if reconciling {
                // Reconciling a stale index path (notmuch new) on a cold open — this can
                // take a beat on a large maildir, so show a spinner rather than a blank.
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Selected, but the thread hasn't loaded yet — hold a stable, full-size
                // blank rather than rendering an empty conversation.
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Delete key (conversation selection)

    /// What Delete should do in the reader, given the acting selection. Pure
    /// decision seam for tests; the AppKit routing around it is manual-tested.
    enum DeleteKeyAction: Equatable { case none, confirmDiscardDraft, trashMessage }
    nonisolated static func deleteKeyAction(selected: ParsedMessage?,
                                            typingActive: Bool,
                                            composeOpen: Bool) -> DeleteKeyAction {
        guard !typingActive, !composeOpen, let m = selected else { return .none }
        return m.isDraft ? .confirmDiscardDraft : .trashMessage
    }

    /// Delete/forward-delete acts on the message singled out in the reader (the
    /// accent-highlighted conversation block, or a collapsed sub-message focus) —
    /// the same target the toolbar verbs act on: a draft asks to be discarded,
    /// anything else trashes message-scoped. A LOCAL key monitor because nothing
    /// in the reader pane is reliably first responder: clicking a block moves
    /// focus off the message list's NSTableView (which owns the list's keyboard
    /// triage) into the hosting view / WKWebView, where key events previously
    /// died. Scoped hard — only this reader's window, only bare delete keys,
    /// never while a text field or the composer is up, and only when a message
    /// is singled out; otherwise the event passes through untouched, so the
    /// list's Delete/triage behavior is unchanged.
    private func installDeleteMonitor() {
        guard deleteMonitor == nil else { return }
        deleteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Esc first — ⌘F dismissal is window-level chrome, checked before
            // the reader's selection-scoped Delete handling.
            if handleEscapeKey(event) { return nil }
            return handleDeleteKey(event)
        }
    }

    /// ⌘F Esc routing — AppKit-level, because SwiftUI's `.onExitCommand` on
    /// the find field only fires while the FIELD itself has key focus, and
    /// proved unreliable even then (owner live test 2026-07-20: Esc left the
    /// bar's paints up). With focus on a conversation block, the toolbar, or
    /// the hosting view, the keypress previously died in the responder chain
    /// and NOTHING closed the bar. This monitor catches every Esc in the main
    /// window while the bar is visible and lands it in the ONE close routine
    /// (`ReaderFindModel.dismiss` — the same routine the ✕ Done button and
    /// the display-change hooks invoke), then consumes the event.
    ///
    /// Scope, deliberately hard: main reader only (standalone windows never
    /// mount the bar), this window's events only (sheets/alerts are their own
    /// windows and pass through), bare Esc only (⌘./modifiers pass through),
    /// never while compose is up (compose opening already dismissed the bar;
    /// its editors own their Esc). Menu tracking runs its own event loop, so
    /// menus still close on Esc before this monitor ever sees the key. While
    /// the bar is visible, Esc means "done finding" EVERYWHERE in the window
    /// — including the find field and the list's search field — the
    /// predictable Mail-style reading of the key. `.onExitCommand` stays on
    /// the field as a belt; `dismiss()` is equality-guarded, so both firing
    /// is a no-op.
    private func handleEscapeKey(_ event: NSEvent) -> Bool {
        guard !isWindow else { return false }
        guard Int(event.keyCode) == 53 else { return false }   // Esc
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
        guard let window = hostWindow, event.window === window else { return false }
        guard state.readerFind.isVisible, state.composeDraft == nil else { return false }
        state.readerFind.dismiss()
        return true
    }

    private func handleDeleteKey(_ event: NSEvent) -> NSEvent? {
        let code = Int(event.keyCode)
        guard code == 51 || code == 117 else { return event }   // delete / forward-delete
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return event }
        guard let window = hostWindow, event.window === window else { return event }
        let target = selectedMessage                            // toolbar's single-message target
        switch Self.deleteKeyAction(selected: target,
                                    typingActive: window.firstResponder is NSText,
                                    composeOpen: state.composeDraft != nil) {
        case .none:
            return event
        case .confirmDiscardDraft:
            draftToDiscard = target
        case .trashMessage:
            if let m = target {
                // Mirror the toolbar's message-scoped trash exactly.
                state.trash(messageID: m.id)
                advancePastCurrent()
            }
        }
        return nil   // handled — don't let it fall through to the list
    }

    /// Close the ⌘F find bar because the displayed document changed (see the
    /// onChange cluster in `body`). Main reader only — a standalone window's
    /// own display changes must not close the main window's bar; windows
    /// never mount it. Reaches the model through `state` (not observed) so
    /// find churn never re-renders this view.
    private func dismissFindOnDisplayChange() {
        guard !isWindow else { return }
        state.readerFind.dismiss()
    }

    /// Re-fetch the currently-open thread in place — used when a sync indexes new
    /// mail, so an in-progress conversation picks up replies live.
    private func refreshOpenThread() async {
        guard let id = sourceID, !messages.isEmpty else { return }
        let others = messages.reversed().map(\.id).filter { $0 != id }
        switch await Self.openThreadRefresh(anchor: id, otherMembers: others,
                                            show: { try await state.notmuch.showThread(messageID: $0) }) {
        case .show(let thread):
            messages = await resolveEmbeddedMessages(resolveInlineImages(scopedToSolo(thread)))
        case .keep:
            // Tripwire: the purge/sync that broke the lookup reindexes and bumps
            // inboxVersion, which lands back here with a readable thread.
            DebugLog.warn("reader: open thread unreadable mid-refresh — kept on screen")
        case .vanished:
            guard sourceID == id else { return }   // selection moved during the lookups; don't dismiss the new one
            advancePastCurrent()
        }
    }

    /// What a refresh of the open thread found. Pure decision seam for tests.
    enum OpenThreadRefresh: Equatable { case show([ParsedMessage]), keep, vanished }

    /// Re-resolve the open thread: through its anchor first, then — the anchor
    /// id itself can vanish from the index (a discarded draft whose file was
    /// just purged anchors the thread when the list keyed the row on it;
    /// bailing there froze the ghost on screen, "Discard Draft does nothing",
    /// 2026-08-07) — through any other member of the displayed thread. Only a
    /// fully-vanished thread flows to the next conversation (the triage
    /// convention).
    ///
    /// "Vanished" must be PROVEN: every member answered, and answered empty.
    /// A lookup that throws proves nothing — sending a reply purges the
    /// draft's maildir file and then reindexes, and between those two steps
    /// `notmuch show` fails ("Error opening …: No such file") for EVERY member
    /// of the thread. Reading that as absence dismissed the whole conversation
    /// from the list the moment the reply went out (2026-10-04), so one
    /// unreadable member keeps the thread on screen instead.
    static func openThreadRefresh(anchor: String, otherMembers: [String],
                                  show: (String) async throws -> [ParsedMessage]) async -> OpenThreadRefresh {
        var unreadable = false
        for id in [anchor] + otherMembers {
            do {
                let thread = try await show(id)
                if !thread.isEmpty { return .show(thread) }
            } catch {
                unreadable = true
            }
        }
        return unreadable ? .keep : .vanished
    }

    /// Fetch the bytes of every image the reader will show: inline parts the
    /// HTML references via `cid:`, PLUS the unrendered set — orphan images
    /// (no Content-ID; the iPhone-photo shape) and cid images the body never
    /// cites — which ReaderHTML appends below the body, Apple Mail-style.
    /// Runs on the reader's own load (a user gesture). One summary log line
    /// per message with images: the line that answers "the image doesn't
    /// render" field reports (2026-08-03).
    private func resolveInlineImages(_ thread: [ParsedMessage]) async -> [ParsedMessage] {
        await ReaderHTML.resolvingInlineImages(thread, notmuch: state.notmuch)
    }

    /// Fetch + parse every `message/rfc822` (.eml) attachment so the reader
    /// can render it inline as a forward card (0.0.70 E5). Bytes ride the
    /// same notmuch part-fetch path as inline images (the reader's own load —
    /// a user gesture); the RFC822 parse itself is pure and runs right here,
    /// off the main actor, never touching notmuch. A part that fails to
    /// fetch or parse simply resolves to nothing — its attachment chip is
    /// the visible fallback.
    private func resolveEmbeddedMessages(_ thread: [ParsedMessage]) async -> [ParsedMessage] {
        var out = thread
        for i in out.indices {
            let m = out[i]
            guard !m.embeddedMessageParts.isEmpty, m.embeddedMessages.isEmpty else { continue }
            var resolved: [ParsedMessage.EmbeddedMessage] = []
            for part in m.embeddedMessageParts {
                guard let bytes = try? await state.notmuch.attachmentData(messageID: m.id,
                                                                          partID: part.partID),
                      !bytes.isEmpty,
                      let parsed = EmbeddedMessageParser.parse(bytes, partID: part.partID) else {
                    DebugLog.log("reader: rfc822 part \(part.partID) of \(m.id) unparseable — chip only")
                    continue
                }
                resolved.append(parsed)
            }
            out[i].embeddedMessages = resolved
            DebugLog.log("reader: rfc822 for \(m.id) — parts=\(m.embeddedMessageParts.count) resolved=\(resolved.count)")
        }
        return out
    }

    /// A standalone window opened on ONE message ("Open Message in New Window"
    /// with a conversation block selected) shows just that message; everything
    /// else gets the whole thread. Falls back to the full thread if the message
    /// vanished (e.g. a discarded draft) rather than going blank.
    private func scopedToSolo(_ thread: [ParsedMessage]) -> [ParsedMessage] {
        guard isWindow, soloMessage, let id = overrideMessageID else { return thread }
        let solo = thread.filter { $0.id == id }
        return solo.isEmpty ? thread : solo
    }

    @ViewBuilder
    private func messageBody() -> some View {
        #if DEV_NO_WEBKIT
        if let m = activeMessage { NativeMessageBody(message: m) }   // dev harness: no WebKit
        #else
        if let single = singleMessage {
            // One message (a 1-message thread, or a sub-message singled out from the
            // index): the full-page render. Reader mode follows the app appearance
            // (dark-capable, since reader.css restyles everything); Original stays white.
            let doc = displayHTML(for: single, stripQuotes: mode == .reader)
            if let strip = translator.stripModel(for: single.id) {
                TranslationStrip(model: strip)
                    .padding(.horizontal, 24).padding(.top, 8)
            }
            switch mode {
            case .reader:
                if !ReaderHTML.hasVisibleContent(single, stripQuotes: true, loadRemote: loadRemote) {
                    ReaderNoContentView { userSetMode(.original) }
                } else {
                MailWebView(html: doc, readerCSS: Self.readerCSS,
                            themeVars: Theme.cssVariables(for: colorScheme, textSize: textSize),
                            prefersDark: colorScheme == .dark, allowRemote: loadRemote,
                            inlineImages: single.inlineImageResources,
                            onExternalLink: { state.handleUnsubscribeClick($0, in: single) },
                            onOpenEmbedded: { openEmbedded(partID: $0, of: single) },
                            onOpenForwardCard: { openForwardCard(index: $0, of: single) },
                            contextActions: contextActions(for: single),
                            printTarget: true,
                            findIndex: isWindow ? nil : 0)
                }
            case .original:
                MailWebView(html: doc, allowRemote: loadRemote,
                            inlineImages: single.inlineImageResources,
                            onExternalLink: { state.handleUnsubscribeClick($0, in: single) },
                            contextActions: contextActions(for: single),
                            printTarget: true,
                            findIndex: isWindow ? nil : 0)
            }
        } else {
            // A multi-message thread → per-message blocks on a shared timeline, each
            // selectable in place (highlight + toolbar target, no web-view reload).
            ConversationView(messages: messages, selected: conversationSelection,
                             reveal: revealInThread,
                             mode: mode, loadRemote: loadRemote, readerCSS: Self.readerCSS,
                             findHost: !isWindow,
                             // Honest Original (0.0.70): Original mode renders raw in the
                             // thread view too — quote handling is reader-mode-only.
                             // Thread blocks NEVER pre-expand a dominant quote (0.0.73):
                             // the quoted history is the messages rendered right above.
                             htmlFor: { displayHTML(for: $0, stripQuotes: mode == .reader,
                                                    preExpandQuotes: false) },
                             actionsFor: { contextActions(for: $0) },
                             translationFor: { translator.stripModel(for: $0.id) })
                .environmentObject(state)
        }
        #endif
    }

    /// An embedded forward card's "Open in New Window" click — the request
    /// carries the parent id + part id; the window re-fetches and re-parses
    /// the part itself (an embedded message has no store identity of its own).
    private func openEmbedded(partID: Int, of m: ParsedMessage) {
        let subject = m.embeddedMessages.first(where: { $0.partID == partID })?.subject ?? ""
        openWindow(id: "embedded-message",
                   value: EmbeddedMessageWindowRequest(parentMessageID: m.id,
                                                       source: .rfc822Part(partID),
                                                       subject: subject))
    }

    /// An inline forward card's "Open in New Window" click — the window
    /// re-builds this message's reader HTML and extracts the card at `index`.
    private func openForwardCard(index: Int, of m: ParsedMessage) {
        openWindow(id: "embedded-message",
                   value: EmbeddedMessageWindowRequest(parentMessageID: m.id,
                                                       source: .inlineCard(index),
                                                       subject: m.subject))
    }

    /// One message's displayed body: the TRANSLATION when one is active for
    /// this message (the anchored text swap — same pipeline, different text),
    /// else the normal built body.
    private func displayHTML(for m: ParsedMessage, stripQuotes: Bool,
                             preExpandQuotes: Bool = true) -> String {
        if let t = translator.displayTranslation(for: m.id) {
            return MessageTranslationEngine.swappedHTML(t.text)
        }
        return body(of: m, stripQuotes: stripQuotes, preExpandQuotes: preExpandQuotes)
    }

    /// The single message to render full-page (a one-message thread); nil →
    /// render the multi-message conversation as blocks — ALWAYS the whole
    /// history, a focused message is a jump within it (see selectedInThread).
    private var singleMessage: ParsedMessage? {
        messages.count == 1 ? messages.first : nil
    }

    /// The conversation's selection binding. In the main reader a block click
    /// also moves the global focus, so the message list's ACTIVE row follows
    /// the reader (two selection levels — ListSelectionLevel). Windows keep it
    /// local; they never own the global focus.
    private var conversationSelection: Binding<String?> {
        Binding(
            get: { selectedInThread },
            set: { id in
                selectedInThread = id
                if !isWindow, selection.focusedMessageID != id { selection.focusedMessageID = id }
            })
    }

    /// A focus set from OUTSIDE the reader (a list child-row click): select that
    /// message in the conversation and scroll it into view. The mirror write
    /// from `conversationSelection` arrives here already equal — no jump.
    private func jumpToFocusedMessage(_ id: String?) {
        guard !isWindow, id != selectedInThread else { return }
        selectedInThread = id
        if let id, messages.contains(where: { $0.id == id }) {
            revealInThread = ConversationReveal(messageID: id)
        }
    }

    /// One message's body for the current mode — a memoized lookup (see
    /// ReaderHTML). The build itself (two SwiftSoup parses on big HTML mail)
    /// costs 100s of ms and MUST NOT run on the main thread per render; load()
    /// pre-warms the cache off-main, so this is a dictionary hit in the common
    /// path (a mode/images toggle rebuilds once, synchronously, acceptably).
    private func body(of m: ParsedMessage?, stripQuotes: Bool, preExpandQuotes: Bool = true) -> String {
        guard let m else { return "" }
        return ReaderHTML.built(m, reader: mode == .reader, stripQuotes: stripQuotes,
                                loadRemote: loadRemote, preExpandQuotes: preExpandQuotes)
    }

    /// Reply/triage actions for one message — shared by the reader body's right-click menu
    /// (single view and each conversation block). Mirrors the toolbar, scoped to `m`.
    private func contextActions(for m: ParsedMessage) -> MailContextActions {
        let leaveView = advancePastCurrent   // triage removes it from view → flow to the next
        // Every state-dependent decision resolves at ACTION/OPEN time through
        // the oracle — `m` is a load-time snapshot and must never decide a
        // label or a toggle direction (it's how the body menu said "Mark as
        // Read" on the message being read).
        return MailContextActions(
            reply:        { state.reply(to: m, all: false) },
            replyAll:     { state.reply(to: m, all: true) },
            forward:      { state.forward(m) },
            toggleFlag:   { state.setFlag(state.messageActions(for: m).flagToggle.flag, messageID: m.id) },
            toggleUnread: { state.setUnread(state.messageActions(for: m).readToggle.markUnread, messageID: m.id) },
            archive:      { state.archive(messageID: m.id); leaveView() },
            trash:        { state.trash(messageID: m.id); leaveView() },
            restore:      { state.restore(messageID: m.id); leaveView() },
            // Fallen (vault-only mail): hardlink-back, not an IMAP move —
            // see `AppState.restoreFromFallen`. Delete Forever only
            // reports the intent; FallenDeleteForeverConfirm confirms.
            restoreFromFallen: { state.restoreFromFallen(messageID: m.id); leaveView() },
            restoreFromFallenToOriginal: { state.restoreFromFallenToOriginal(messageID: m.id); leaveView() },
            deleteForever: { deleteForeverTarget = [m.id] },
            spam:         { if state.messageActions(for: m).spamAction.isRescue {
                                state.markNotSpam(messageID: m.id)
                            } else {
                                state.markSpam(messageID: m.id)
                            }
                            leaveView() },
            viewRawSource: { state.openRawSourceWindow?(RawSourceRequest(messageID: m.id, subject: m.subject)) },
            // A draft body's right-click collapses to the draft verbs (see
            // PMWebView.willOpenMenu); discard confirms via the reader's
            // shared dialog.
            editDraft:    m.isDraft ? { openDraftEditor(m) } : nil,
            discardDraft: m.isDraft ? { draftToDiscard = m } : nil,
            liveState:    { state.messageActions(for: m) })
    }

    /// Resume a draft in the composer. When the draft's compose session is
    /// already open in its own window, `editDraft` hands back the window id and
    /// we front THAT window — never a second editor on the same draft.
    private func openDraftEditor(_ m: ParsedMessage) {
        if let windowID = state.editDraft(m) {
            state.openComposeWindow?(windowID)
        }
    }

    /// Discard a confirmed draft. A draft-only thread leaves the view, so flow
    /// to the next one (the triage convention); in a mixed thread the received
    /// mail stays open — the reindex `discardDraftMessage` triggers refreshes
    /// the thread without the draft (via inboxVersion → refreshOpenThread).
    private func discardDraft(_ m: ParsedMessage) {
        state.discardDraftMessage(m)
        if messages.count == 1 { advancePastCurrent(); return }
        // Mixed thread: drop the draft block NOW rather than waiting on the
        // async purge → reindex → refresh round-trip (refreshOpenThread
        // confirms once the index catches up).
        messages.removeAll { $0.id == m.id }
        if selectedInThread == m.id { selectedInThread = nil }
    }

    /// After triaging the open message, advance to the next one (updates both the list
    /// and this reader) instead of clearing the selection — so triage keeps flowing.
    /// A standalone message window has no list to advance, so it just clears.
    private func advancePastCurrent() {
        guard !isWindow else { return }
        if let id = selection.selectedMessageID { selection.advanceSelection(pastThreadID: id) }
        else { selection.selectedMessageID = nil }
    }

    static func dateString(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .shortened) }

    /// Fixed action toolbar: Reply / Reply All / Forward (the "respond" group)
    /// and Flag / Read-Unread / Archive / Trash / Spam (the "file" group,
    /// STYLEGUIDE's top-frequency verbs — `ShortcutCatalog` ▸ Triage) sit
    /// close together on the left; the labeled **More** menu (occasional
    /// actions) and the Inspector toggle sit at the trailing edge (0.0.76
    /// decluttering pass). Stays mounted across message switches (it sits
    /// above the veil), so its layout never re-flows — only the button state
    /// updates. Takes an optional message so it can render (disabled) before
    /// the first load lands.
    /// Toolbar folding rides the READER COLUMN's measured width (the toolbar
    /// lays out at the true pane width, above the squeeze scroller — never
    /// the window), through the pure thresholds in `ReaderColumnLayout`
    /// (ListColumnLayout's pattern; tests pin the stages + no-dead-zone
    /// arithmetic). Stage 1 (compact): the labeled Reply / Reply All /
    /// Forward buttons and the Load Images pill go icon-only with .help.
    /// Stage 2 (overflow): the file cluster folds into the SAME More menu
    /// (`moreMenuContent`'s `includeFrequent`) rather than a second "…".
    /// Everything label-bearing is `.fixedSize()` — the toolbar folds
    /// earlier rather than EVER wrapping a button onto two lines or
    /// truncating a label (field screenshot, 2026-07-19).
    @State private var toolbarWidth: CGFloat = .infinity
    private var compactActions: Bool { ReaderColumnLayout.isCompact(width: toolbarWidth) }
    private var overflowActions: Bool { ReaderColumnLayout.isOverflow(width: toolbarWidth) }

    /// One reader action: full label when there's room, icon-only when the
    /// column is narrow. The tooltip always names the action. `.fixedSize()`
    /// so a mis-fitting label clips at the pane edge instead of wrapping —
    /// the thresholds are sized so that never actually renders.
    private func actionButton(_ title: String, systemImage: String,
                              action: @escaping () -> Void) -> some View {
        HoverChipButton(title: title, systemImage: systemImage,
                        iconOnly: compactActions, action: action)
    }

    private func toolbar(_ m: ParsedMessage?) -> some View {
        HStack(spacing: 14) {
            if let m, m.isDraft {
                // The displayed message is an UNSENT draft — its action surface
                // collapses to Edit / Open in New Window / Discard. Edit is the
                // primary action (the Load Images pattern).
                Button { openDraftEditor(m) } label: {
                    Label("Edit Draft", systemImage: "square.and.pencil")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(Theme.accent)
                .font(.callout)
                .fixedSize()   // labels never wrap/truncate (toolbar rule)
                // Discard = the composer's discard semantics (server copy +
                // local files + any live compose session), always behind the
                // reader's shared confirmation (see the DraftDiscardConfirm
                // modifier on the body).
                Button { draftToDiscard = m } label: {
                    Label("Discard Draft", systemImage: "trash")
                }
                .buttonStyle(.borderless)
                .font(.callout)
                .tint(.red)
                .fixedSize()   // labels never wrap/truncate (toolbar rule)
            } else if m.map({ state.messageActions(for: $0).showsReplyCluster }) ?? true {
                // Fallen suppresses Reply/Reply All/Forward too (owner ruling
                // 2026-07-23, strict reading) — `showsReplyCluster` is the one
                // seam that flips both this and every other surface back on.
                // `m == nil` (nothing loaded yet) still shows the cluster, disabled.
                Group {
                    actionButton("Reply", systemImage: "arrowshape.turn.up.left") {
                        if let m = replyTarget { state.reply(to: m, all: false) }
                    }
                    actionButton("Reply All", systemImage: "arrowshape.turn.up.left.2") {
                        if let m = replyTarget { state.reply(to: m, all: true) }
                    }
                    actionButton("Forward", systemImage: "arrowshape.turn.up.right") {
                        if let m = replyTarget { state.forward(m) }
                    }
                }
                .font(.callout)
                .disabled(m == nil)   // action buttons need a message; the Assistant toggle below doesn't
            }
            // Respond (Reply/Reply All/Forward, above) and File (flag/unread/
            // archive/trash/spam, right below) sit close together as ONE
            // primary-action cluster (0.0.76 decluttering pass: a design
            // review of 0.0.75 found "the long sequence of small icons on the
            // right… much harder to scan" than Reply/Reply All/Forward) — the
            // small gap between them is just this HStack's own 14pt spacing,
            // not a Spacer. Occasional actions (open in window, translate,
            // snooze, move, labels, save as, view source, print, unsubscribe,
            // report) live in the labeled More menu instead of a cluster icon
            // each. Drafts keep their two named buttons above (they fit; no
            // file/More cluster for a draft).
            if let m, !m.isDraft {
                let actions = state.messageActions(for: m)
                // The pure partitioning rule (ReaderToolbarPartitionTests
                // pins it) decides what shows where — the view just follows.
                switch ReaderToolbarPartition.decide(isDraft: false, isFallen: actions.isFallen,
                                                     columnWidth: toolbarWidth) {
                case .draftOnly:
                    EmptyView()   // unreachable here (guarded by !m.isDraft above)
                case .fallen(let overflowed):
                    if overflowed {
                        fallenOverflowMenu(m)
                    } else {
                        if !isWindow {
                            // Acting-message semantics, like every other toolbar
                            // verb: a selected conversation block (or collapsed
                            // sub-message focus) opens THAT message solo;
                            // otherwise the whole thread.
                            TriageButton(side: Theme.headerControlHeight, systemName: "macwindow.on.rectangle",
                                         help: MessageActions.readerLabel(.openInWindow)) {
                                state.openMessageWindow?(MessageWindowRequest(messageID: m.id, solo: actsOnSingleMessage))
                            }
                        }
                        triageBar(m)
                    }
                case .standard(let fileClusterVisible):
                    // NARROW pane: the file cluster folds into the SAME labeled
                    // More menu (which then also carries open-in-window, flag,
                    // and read/unread) rather than a second "…" — one
                    // occasional-actions destination, not two.
                    if fileClusterVisible { triageBar(m) }
                    moreActionsMenu(m, focused: actsOnSingleMessage, includeFrequent: !fileClusterVisible)
                }
            }
            Spacer()
            // Load Images moved OUT of this bar and next to the Reader/Original
            // picker (owner ruling 2026-07-29): the three controls all govern
            // how the message is rendered, and the triage bar was crowded.
            // Assistant/inspector toggle — pops the right-side drawer. Shown regardless of
            // whether the AI assistant is enabled, because the drawer also hosts Logs and
            // the assistant setup (the AI tabs prompt you to enable it). Hidden only in the
            // standalone message window (which has no inspector).
            if !isWindow {
                TriageButton(side: Theme.headerControlHeight, systemName: "sidebar.right", help: "Inspector",
                             active: state.showAssistantDrawer) {
                    state.showAssistantDrawer.toggle()
                }
                .padding(.leading, 4)
            }
        }
        .padding(.horizontal, Theme.gutter)
        .frame(height: Theme.toolbarHeight)
        // Width feed for the compact-action switch (see compactActions).
        .background(GeometryReader { g in
            Color.clear.onChange(of: g.size.width, initial: true) { _, w in
                if abs(w - toolbarWidth) > 0.5 { toolbarWidth = w }
            }
        })
    }

    /// Message metadata box — subject + mode toggle on top; then a bar with
    /// From/To/Cc as chips on the left and the date + "account | folder" on the
    /// right. Lives *under* the veil, so it re-renders freely while masked.
    private func metadataBox(_ m: ParsedMessage, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(m.subject.isEmpty ? "(no subject)" : m.subject)
                        .font(Theme.title).lineLimit(2)
                    // The caption line under the subject — the message count
                    // and the message's labels share it (0.0.74). FlowLayout so
                    // a long label set wraps within the subject column instead
                    // of pushing the header controls off the right edge.
                    //
                    // Gated so the line isn't rendered at all when it would be
                    // empty: the VStack has spacing, so an empty row would add
                    // a few points under every plain single-message subject.
                    // (The single-message "‹ Conversation · Message N of M" caption is
                    // gone with the collapse it navigated back from — 2026-10-02.)
                    let hasCaption = count > 1
                        || !state.messageActions(for: m).currentFolders.isEmpty
                    if hasCaption {
                    FlowLayout(spacing: 6) {
                        if count > 1 {
                            Text("\(count) messages").font(.caption).foregroundStyle(.secondary)
                        }
                        folderChips(m)
                    }
                    }
                }
                Spacer()
                // The view-rendering cluster: Load Images beside the mode
                // toggle it belongs with (both decide what this message looks
                // like), plus the saved-view-per-sender menu. One controlSize
                // across the cluster so the three read as a unit — the pill
                // was .small next to a .regular segmented control, and the pin
                // floated at its own 24pt (field screenshot 2026-07-29).
                HStack(spacing: 10) {
                    // Gated on the message ACTUALLY carrying remote images —
                    // the pill used to show for every message while remote
                    // loading was off, conveying nothing (2026-08-03 audit).
                    if !loadRemote, Self.hasRemoteImages(m) {
                        loadImagesButton()
                    }
                    CapsulePicker(selection: Binding(get: { mode }, set: { userSetMode($0) }),
                                  options: Mode.allCases) {
                        Text($0.rawValue)
                    }
                    senderViewMenu(m)
                }
                .controlSize(.regular)
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    // The quiet in-context Unsubscribe flows right after the
                    // sender chip (owner's placement) — the LINK styling, not
                    // position, is what keeps it from reading as a second
                    // sender chip. Same oracle + engine flow as the menus.
                    RecipientRow(label: "From", people: [m.from], showsAddress: true) {
                        ReaderUnsubscribeAffordance(state: state,
                                                    subscriptions: state.subscriptions,
                                                    engine: state.unsubscribeEngine, message: m)
                    }
                    if !m.to.isEmpty { RecipientRow(label: "To", people: m.to) }
                    if !m.cc.isEmpty { RecipientRow(label: "Cc", people: m.cc) }
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(Self.fullDateString(m.date))
                        .font(.caption).foregroundStyle(.secondary)
                    Text("\(receivingAccount(m))  |  \(m.folderLabel)")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                .fixedSize()
            }
        }
        .padding(Theme.gutter)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.07))
    }

    /// The account of ours this message was addressed to (for the metadata bar).
    private func receivingAccount(_ m: ParsedMessage) -> String {
        let recip = Set((m.to + m.cc).map { $0.address.lowercased() })
        if let acct = state.accounts.first(where: { recip.contains($0.address.lowercased()) }) {
            return acct.address
        }
        // Sent by us → show our sending address; otherwise the first recipient.
        if state.accounts.contains(where: { $0.address.lowercased() == m.from.address.lowercased() }) {
            return m.from.address
        }
        return m.to.first?.address ?? m.from.address
    }

    private static let fullDateFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MM/dd/yy, h:mm a"; return f
    }()
    static func fullDateString(_ d: Date) -> String { fullDateFormatter.string(from: d) }

    /// The labels the open message carries (0.0.74) — inline under the subject,
    /// beside the message count.
    ///
    /// NOT its own full-width band, and NOT folded into the summary strip
    /// (which was the first instinct). The summary strip is assistant-gated —
    /// `showsSummaryStrip` needs summaries configured AND enabled AND a
    /// non-suspected-spam thread — so labels would vanish for anyone with the
    /// assistant off, which has nothing to do with labels. Its constant height
    /// is load-bearing too: it exists so the body doesn't jump as you arrow
    /// through messages, and wrapping pills would reintroduce exactly that.
    ///
    /// The subject block is the real "about this message" surface, and it
    /// already carries a secondary caption line ("3 messages"), so the chips
    /// join that line for free — no new band, no new height.
    @ViewBuilder private func folderChips(_ m: ParsedMessage) -> some View {
        let actions = state.messageActions(for: m)
        if !actions.currentFolders.isEmpty {
            let all = state.userFolders(forMessageFiles: m.filenames)
            ForEach(all.filter { actions.currentFolders.contains($0.relativePath) }) { folder in
                // Same palette colour as the label's list pill, so a label is
                // recognisable at a glance in both places (NestStyle.stableColor
                // is derived from the path, so it never drifts between them).
                TextPillButton(title: folder.leaf,
                               tint: NestStyle.stableColor(for: folder.leaf),
                               filled: true) {
                    state.sidebarSelection = folder.id     // click → show that label
                }
                // The full path, so a subfolder's parent is legible without
                // spelling "Work/Clients" into every chip.
                .help(folder.display)
                .contextMenu {
                    // Always available: when this label holds the message's
                    // only copy, TriageEngine moves the message to the
                    // account's archive rather than expunging it, and the
                    // toast says where it went. Not destructive, so no
                    // destructive role.
                    Button("Remove from Folder") {
                        state.removeFromFolder(messageID: m.id, folder: folder)
                    }
                }
            }
        }
    }

    /// Attachment chips under the header — wraps to multiple rows when needed.
    private var attachmentBar: some View {
        FlowLayout(spacing: 8) {
            ForEach(Array(displayedAttachments.enumerated()), id: \.offset) { _, item in
                AttachmentChip(attachment: item.att,
                               dragItem: state.attachmentDragItem(item.att, of: item.messageID),
                               onOpen: { state.openAttachment(item.att, of: item.messageID) },
                               onOpenWith: { state.openAttachmentWith(item.att, of: item.messageID) },
                               onSave: { state.saveAttachment(item.att, of: item.messageID) })
            }
        }
        .padding(.horizontal, Theme.gutter).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.04))
    }

    /// Triage actions for the open message, mirroring the list-row cluster.
    /// Archive/trash clear the selection (the message leaves the current view).
    /// The prominent (brand-pink) remote-images action. Icon-only in the
    /// compact reader (stage 1 and below), full label otherwise; `.fixedSize()`
    /// so the label can never truncate mid-word — it folds instead.
    /// Record the current view (mode + images) for this thread, session-scoped.
    /// Guarded on a settled load so the reset inside `load()` can't record a
    /// stale choice against the wrong thread.
    private func rememberViewChoice() {
        guard let id = loadedID, id == sourceID else { return }
        state.readerViewMemory.rememberSession(
            threadID: id,
            choice: .init(original: mode == .original, loadImages: loadRemote))
    }

    /// The user flipped Reader/Original (the toggle, or "Show Original" on
    /// the no-content view). Unlike a programmatic seed, this is remembered
    /// for the sender — keyed like the seeding (the thread's newest
    /// message), view mode only; images stay the pin menu's opt-in.
    private func userSetMode(_ newMode: Mode) {
        guard newMode != mode else { return }
        mode = newMode
        if let sender = messages.last?.from.address {
            state.readerViewMemory.rememberViewMode(original: newMode == .original, for: sender)
            pinTick += 1
        }
    }

    /// Re-render trigger for the pin — the memory store isn't observed by
    /// this view, so rule changes made from the menu bump this instead.
    @State private var pinTick = 0

    /// The standing per-sender view rule (Gmail's "always display images
    /// from…" shape, extended to the view mode). Saving is explicit — nothing
    /// is inferred from reading habits.
    ///
    /// Pin states (owner feedback 2026-07-29 — the state was illegible):
    /// outline = no rule for this sender; filled + ACCENT = rule saved and the
    /// current view IS it; filled + AMBER (Theme.flag, the app's "needs your
    /// attention" color) = rule saved but you've flipped away from it — the
    /// unsaved-changes signal, with the menu offering the save. All saved
    /// rules are listed in Settings ▸ Appearance ▸ Saved sender views.
    @ViewBuilder private func senderViewMenu(_ m: ParsedMessage?) -> some View {
        if let m {
            let sender = m.from.address
            let saved = state.readerViewMemory.senderPref(for: sender)
            let current = ReaderViewMemoryStore.ViewChoice(original: mode == .original,
                                                           loadImages: loadRemote)
            let drifted = saved != nil && saved != current
            TriageMenu(systemName: saved == nil ? "pin" : "pin.fill",
                       help: saved == nil
                           ? "Save this view for \(sender)"
                           : "Saved view for \(sender): \(saved!.summary)"
                             + (drifted ? " — current view differs" : ""),
                       side: 28,                                  // flush with the cluster's
                       iconFont: .system(size: 13, weight: .medium),   // .regular controls
                       activeTint: saved == nil ? nil : (drifted ? Theme.flag : Theme.accent),
                       capsuleTrack: true) {                      // visible hitbox beside the capsules
                if let saved {
                    // State first, verbs after — the menu answers "what's
                    // saved?" before offering to change it.
                    Text("Saved: \(saved.summary)")
                    if drifted { Text("Current: \(current.summary)") }
                    Divider()
                    if drifted {
                        Button("Save Current View for This Sender") {
                            state.readerViewMemory.setSenderPref(current, for: sender)
                            pinTick += 1
                        }
                    }
                    Button("Stop Saving View for This Sender") {
                        state.readerViewMemory.setSenderPref(nil, for: sender)
                        pinTick += 1
                    }
                } else {
                    Button("Always Show \(sender) Like This") {
                        state.readerViewMemory.setSenderPref(current, for: sender)
                        pinTick += 1
                    }
                }
            }
        }
    }

    /// Does this HTML body carry any remote image the Load Images pill could
    /// reveal? Cheap regex probe; pure test pin.
    nonisolated static func hasRemoteImages(_ m: ParsedMessage) -> Bool {
        guard m.isHTML else { return false }
        return m.body.range(of: #"<img[^>]{0,2000}?src\s*=\s*["']?(https?:)?//"#,
                            options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// 0.0.76 — "pink's roles" review: Load Images used to be the ONE
    /// accent-filled capsule in this cluster, which made it read as the
    /// primary action beside Reply/Reply All/Forward rather than the quiet,
    /// occasional escape hatch it actually is (most mail never needs it).
    /// A neutral `TextPillButton` — same shape STYLEGUIDE already uses for
    /// every other quiet capsule action — replaces the old accent-filled
    /// `CapsuleActionButton`. Accent stays reserved for Reply and selection.
    private func loadImagesButton() -> some View {
        TextPillButton(title: "Load Images", tint: .secondary, filled: true) {
            loadRemote = true; rememberViewChoice()
        }
        .help("Load remote images in this message")
    }

    /// Fallen mail's overflow menu (narrow reader column, `overflowActions`):
    /// the same 3 verbs `triageBar`'s fallen branch shows as icons, folded
    /// into one "…" pulldown so the toolbar still fits the pane's 380pt
    /// floor. "Open in New Window" stays — reading isn't an action that
    /// assumes a live server copy. Unlike the standard path below, Fallen
    /// mail's action surface is already minimal (`MessageActions.showsTriage`
    /// collapses it to Restore/Delete Forever), so it keeps its own small
    /// icon-only menu rather than folding into the labeled More menu.
    @ViewBuilder private func fallenOverflowMenu(_ m: ParsedMessage) -> some View {
        let focused = actsOnSingleMessage
        let actions = state.messageActions(for: m)
        TriageMenu(systemName: "ellipsis.circle", help: "More actions",
                   side: Theme.headerControlHeight) {
            if !isWindow {
                Button(MessageActions.readerLabel(.openInWindow)) {
                    state.openMessageWindow?(MessageWindowRequest(messageID: m.id, solo: focused))
                }
                Divider()
            }
            Button(actions.restoreFallenLabel) {
                state.restoreFromFallen(messageID: m.id)
                advancePastCurrent()
            }
            Button(actions.restoreOriginalLabel) {
                state.restoreFromFallenToOriginal(messageID: m.id)
                advancePastCurrent()
            }
            Button(actions.deleteForeverLabel, role: .destructive) {
                deleteForeverTarget = [m.id]
            }
        }
    }

    /// The reader toolbar's labeled **"More"** menu (0.0.76 decluttering pass
    /// — a design review of 0.0.75's toolbar found "the long sequence of
    /// small icons on the right… much harder to scan" than Reply/Reply All/
    /// Forward). Everything that ISN'T a top-frequency verb — open in new
    /// window, translate, snooze/remind, move, labels, change flock, save as
    /// .eml, view raw source, print, unsubscribe, report abuse — lives here
    /// instead of its own toolbar icon, built from the `MessageActions`
    /// oracle so labels/availability never drift from the right-click menu's
    /// (`MessageMenuItems`, the same shape at message-block zoom). Every
    /// shortcut these carry (⌘P, ⇧⌘S) fires from the global `.commands` menu,
    /// not this button, so folding the action in here never breaks it.
    ///
    /// `includeFrequent` additionally folds the visible flag/read/archive/
    /// trash/spam cluster in here too — the narrow reader column
    /// (`ReaderColumnLayout.isOverflow`) has no room to show them separately,
    /// so this ONE menu becomes the toolbar's entire action surface there.
    @ViewBuilder private func moreMenuContent(_ m: ParsedMessage, focused: Bool,
                                              includeFrequent: Bool) -> some View {
        let inSpam = state.isSpamContext(state.sidebarSelection)
        if !isWindow {
            Button(MessageActions.readerLabel(.openInWindow)) {
                state.openMessageWindow?(MessageWindowRequest(messageID: m.id, solo: focused))
            }
            Divider()
        }
        if includeFrequent {
            let actions = state.messageActions(for: m)
            Button(actions.flagToggle.label) {
                flagged.toggle(); if flagged { flagPop += 1 }
                state.setFlag(flagged, messageID: m.id)
            }
            Button(actions.readToggle.label) {
                unread.toggle(); state.setUnread(unread, messageID: m.id)
            }
        }
        // Translate the open message through the translate-assigned engine;
        // results are stored per (message, language) in assist.sqlite, so a
        // revisit shows the same translation with no new call. The band
        // above the conversation displays it.
        if state.llm.isTranslateConfigured {
            Menu("Translate") {
                ForEach(ComposeAssistEngine.translationLanguages, id: \.self) { language in
                    Button(language) { translator.translate(m, into: language, config: state.llm) }
                }
            }
        }
        // Snooze / Remind Me — always thread-level (a return ticket for the
        // conversation); the system banner brings it back. Same two-item
        // shape as the right-click menu (MessageMenuItems), not the single
        // combined "Snooze or Remind" the old icon-cluster pulldown used.
        Menu("Snooze") {
            SnoozeMenuItems { date in
                state.snoozeThread(messageID: m.id, until: date,
                                   subject: m.subject, sender: m.from.display)
                advancePastCurrent()
            } custom: {
                state.customSnoozeRequest = CustomSnoozeRequest(kind: .snooze) { [weak state] date in
                    state?.snoozeThread(messageID: m.id, until: date,
                                        subject: m.subject, sender: m.from.display)
                }
            }
        }
        Menu("Remind Me") {
            SnoozeMenuItems { date in
                state.remindThread(messageID: m.id, at: date,
                                   subject: m.subject, sender: m.from.display)
            } custom: {
                state.customSnoozeRequest = CustomSnoozeRequest(kind: .reminder) { [weak state] date in
                    state?.remindThread(messageID: m.id, at: date,
                                        subject: m.subject, sender: m.from.display)
                }
            }
        }
        // Move to a folder — whole thread (conversation) or just the focused
        // message, mirroring archive/trash. Leaves the current view afterward.
        Menu(MessageActions.readerLabel(.moveToFolder)) {
            MoveToFolderItems(state: state) { folder in
                if focused { state.move(messageID: m.id, to: folder) }
                else { state.moveThread(messageID: m.id, to: folder) }
                advancePastCurrent()
            }
        }
        // The reader is where REMOVAL lives: it holds the real message, so
        // its files can answer the last-copy question the list can't.
        // Labelling never advances past the message — the mail didn't go
        // anywhere, and jumping away would misreport what just happened.
        let labelActions = state.messageActions(for: m)
        if labelActions.showsAddToFolder {
            Menu(MessageActions.readerLabel(.addToFolder)) {
                AddToFolderItems(state: state,
                           accountMaildirs: MessageFolders.locations(files: m.filenames).map(\.accountMaildir),
                           current: Set(labelActions.currentFolders)) { folder in
                    if focused { state.addToFolder(messageID: m.id, folder: folder) }
                    else { state.addToFolderForThread(messageID: m.id, folder: folder) }
                } onRemove: { folder in
                    if focused { state.removeFromFolder(messageID: m.id, folder: folder) }
                    else { state.removeFromFolderForThread(messageID: m.id, folder: folder) }
                }
            }
        }
        // Change Flock — correct the assistant's mail-kind for this message; the
        // nested "Always File … Here" pins the sender. Assistant-only.
        let flockActions = state.messageActions(for: m)
        if flockActions.showsChangeFlock {
            Menu("Change Flock") {
                ChangeFlockItems(current: flockActions.currentKind, senderLabel: m.from.address) { kind, remember in
                    state.setMessageKind(messageID: m.id, kind: kind,
                                         sender: remember ? m.from.address : nil, remember: remember)
                }
            }
        }
        Divider()
        // Inspection verbs (0.0.76: pulled in from the toolbar's right-click
        // sibling, MessageMenuItems, for discoverability without a dedicated
        // icon) — each already has its own global shortcut (⇧⌘S, ⌘P), which
        // fires independently of this menu ever being opened.
        Button("Save As…") { state.exportMessage(m) }
        Button("View Raw Source") {
            state.openRawSourceWindow?(RawSourceRequest(messageID: m.id, subject: m.subject))
        }
        Button("Print…") { MessagePrinter.printCurrentMessage() }
        if includeFrequent {
            Divider()
            Button(MessageActions.readerLabel(.archive)) {
                if focused { state.archive(messageID: m.id) } else { state.archiveThread(messageID: m.id) }
                advancePastCurrent()
            }
            // isFallen never reaches here — the toolbar branches to
            // `fallenOverflowMenu` before this function is ever called.
            if state.messageActions(for: m).isTrashed {
                Button("Restore to Inbox") {
                    state.restore(messageID: m.id)
                    advancePastCurrent()
                }
            } else {
                Button(MessageActions.readerLabel(.trash)) {
                    if focused { state.trash(messageID: m.id) } else { state.trashThread(messageID: m.id) }
                    advancePastCurrent()
                }
            }
            Button(inSpam ? "Not Spam" : "Mark as Spam") {
                if inSpam { state.markNotSpam(messageID: m.id) } else { state.markSpam(messageID: m.id) }
                advancePastCurrent()
            }
        }
        // Same oracle-driven Unsubscribe/Report as the right-click menu —
        // resolved when the menu opens (menu content builds lazily).
        let actions = state.messageActions(for: m)
        if actions.showsUnsubscribe, let sub = state.knownSubscription(for: m) {
            Divider()
            Button(actions.unsubscribeAction.label) { state.unsubscribe(sub) }
        }
        if actions.showsReportAbuse {
            if !actions.showsUnsubscribe { Divider() }
            Button(actions.reportAbuseAction.label) { state.reportAbuse(messageID: m.id) }
                .disabled(!actions.reportAbuseEnabled)
        }
    }

    /// The toolbar's labeled "More" pulldown — `MoreActionsChip` wraps
    /// `moreMenuContent` in the hover-chip contract (STYLEGUIDE Rule #0).
    private func moreActionsMenu(_ m: ParsedMessage, focused: Bool, includeFrequent: Bool) -> some View {
        MoreActionsChip(iconOnly: compactActions) {
            moreMenuContent(m, focused: focused, includeFrequent: includeFrequent)
        }
    }

    @ViewBuilder private func triageBar(_ m: ParsedMessage) -> some View {
        let focused = actsOnSingleMessage   // one message (collapsed focus or in-thread selection) vs whole thread
        let actions = state.messageActions(for: m)
        if actions.isFallen {
            // Fallen collapses the ENTIRE cluster to Restore/Delete
            // Forever (owner ruling 2026-07-23) — see `MessageActions
            // .showsTriage`. Always message-scoped, like the trash/restore
            // slot below: you restore/delete the copy you're looking at.
            HStack(spacing: 2) {
                TriageButton(side: Theme.headerControlHeight, systemName: "arrow.uturn.backward", help: actions.restoreFallenLabel) {
                    state.restoreFromFallen(messageID: m.id)
                    advancePastCurrent()
                }
                TriageButton(side: Theme.headerControlHeight, systemName: "folder", help: actions.restoreOriginalLabel) {
                    state.restoreFromFallenToOriginal(messageID: m.id)
                    advancePastCurrent()
                }
                TriageButton(side: Theme.headerControlHeight, systemName: "trash.slash", help: actions.deleteForeverLabel) {
                    deleteForeverTarget = [m.id]
                }
            }
        } else {
            triageBarStandard(m, focused: focused)
        }
    }

    /// The always-visible "file" cluster (0.0.76 decluttering pass): just the
    /// top-frequency verbs — the single-key, no-modifier triage shortcuts
    /// (`ShortcutCatalog` ▸ Triage: E/#/!/S/U) — grouped a small gap after the
    /// Reply / Reply All / Forward "respond" cluster. Everything else
    /// (translate, snooze/remind, move, labels, change flock…) moved into the
    /// labeled `moreMenuContent` — STYLEGUIDE ▸ Button taxonomy.
    private func triageBarStandard(_ m: ParsedMessage, focused: Bool) -> some View {
        HStack(spacing: 2) {
            // `pop` increments only in the gesture closures (here + the More
            // menu) and only when flagging ON — the selection-change reseeds of
            // `flagged` can never replay it (STYLEGUIDE ▸ Motion).
            TriageButton(side: Theme.headerControlHeight, systemName: flagged ? "star.fill" : "star",
                         help: flagged ? "Unflag" : "Flag", active: flagged, activeTint: Theme.flag,
                         pop: flagPop) {
                flagged.toggle(); if flagged { flagPop += 1 }
                state.setFlag(flagged, messageID: m.id)
            }
            // Icon + label preview the resulting state: read shows a closed envelope
            // ("Mark as Unread"); unread shows an open one ("Mark as Read").
            TriageButton(side: Theme.headerControlHeight, systemName: unread ? "envelope.open" : "envelope",
                         help: unread ? "Mark as Read" : "Mark as Unread") {
                unread.toggle(); state.setUnread(unread, messageID: m.id)
            }
            // Conversation view → act on the whole thread; a focused sub-message →
            // act on just that message.
            TriageButton(side: Theme.headerControlHeight, systemName: "archivebox",
                         help: focused ? "Archive" : "Archive (e)") {
                if focused { state.archive(messageID: m.id) } else { state.archiveThread(messageID: m.id) }
                advancePastCurrent()
            }
            // Already in Trash (the message's own state OR a Trash-folder view —
            // the oracle folds both) → the trash slot becomes Restore (un-delete).
            // Always message-scoped: you restore the copy you're looking at.
            // isFallen never reaches here — `triageBar` branches to its own
            // collapsed bar before this function is ever called.
            if state.messageActions(for: m).isTrashed {
                TriageButton(side: Theme.headerControlHeight, systemName: "arrow.uturn.backward", help: "Restore to Inbox") {
                    state.restore(messageID: m.id)
                    advancePastCurrent()
                }
            } else {
                TriageButton(side: Theme.headerControlHeight, systemName: "trash",
                             help: focused ? "Trash" : "Trash (#)") {
                    if focused { state.trash(messageID: m.id) } else { state.trashThread(messageID: m.id) }
                    advancePastCurrent()
                }
            }
            // Spam: in the Spam view this rescues (Not Spam); elsewhere it files to spam.
            let inSpam = state.isSpamContext(state.sidebarSelection)
            TriageButton(side: Theme.headerControlHeight, systemName: inSpam ? "checkmark.shield" : "xmark.bin",
                         help: inSpam ? "Not spam" : "Mark as spam") {
                if inSpam { state.markNotSpam(messageID: m.id) } else { state.markSpam(messageID: m.id) }
                advancePastCurrent()
            }
        }
    }

    /// When the assistant flagged the open message as spam but hasn't acted on it
    /// (Confirm-first / Preview), show its reason + let the user confirm or reject
    /// right here in the reader.
    /// The AI summary of the open conversation (keyed to the thread's top message,
    /// same as the list row), with Summarize / Re-summarize on demand. Only when
    /// summaries are on; the spinner rides the same slot while a call runs.
    /// Keyed to the LOADED thread (`loadedID`), not the live selection — held
    /// arrow keys move the selection many times per second, and a strip bound to
    /// it flickered through stale summaries while the body (debounced) held still.
    @State private var loadedID: String?

    /// Whether the summary strip renders — the user's Appearance toggle gates
    /// it on top of the assistant preconditions. Pure pin for tests
    /// (ReaderSummaryStripTests); the view reads it via `summaryStripVisible`.
    nonisolated static func showsSummaryStrip(userEnabled: Bool,
                                              summariesConfigured: Bool,
                                              hasLoadedThread: Bool,
                                              suspectedSpam: Bool) -> Bool {
        userEnabled && summariesConfigured && hasLoadedThread && !suspectedSpam
    }

    private var summaryStripVisible: Bool {
        Self.showsSummaryStrip(userEnabled: showSummaryInReader,
                               summariesConfigured: state.llm.isConfigured && state.llm.summaries,
                               hasLoadedThread: loadedID != nil,
                               suspectedSpam: threadHoldsUndecidedSuspect)
    }

    /// The one-line headline a COMPLETED summary collapses to (0.0.76 —
    /// design review: the strip stayed a permanent full sentence, pushing
    /// reading down the page) — the summary's first sentence, or the whole
    /// trimmed string when it has none (the view's own `lineLimit(1)`
    /// truncates a still-too-long headline visually; this only prefers a
    /// clean sentence break over an arbitrary mid-word cut). PURE — pin for
    /// `ReaderSummaryStripTests`.
    nonisolated static func summaryHeadline(_ summary: String) -> String {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: #"[.!?](\s|$)"#, options: .regularExpression) else {
            return trimmed
        }
        return String(trimmed[..<trimmed.index(after: range.lowerBound)])
    }

    /// Per-message expand/collapse choice for the summary strip — SESSION
    /// state, kept in the view (DESIGN.md ▸ "AppState stays spare": this is
    /// pure UI-visit-scoped state, not a persisted preference or anything a
    /// second window needs to see). Collapsed (not in the set) is the
    /// default for a completed summary; the toggle remembers per message ID
    /// for as long as the app stays open.
    @State private var expandedSummaryIDs: Set<String> = []

    /// An undecided suspect anywhere in the loaded thread suppresses ALL
    /// summarization UI and triggers: the 0.0.63 posture is that nothing is
    /// summarized until the user answers the Spam?/Not Spam question — so no
    /// strip, no "Summarizing…", no summarize-on-view. Clears the moment the
    /// tag does (Not Spam removes `suspected-spam`; Mark as Spam files it).
    ///
    /// 0.0.76: the ASSISTANT's own unanswered "Review" verdict (`verdict ==
    /// "spam"`, not applied, not resolved — exactly what `assistantBanner`
    /// shows Mark as Spam / Not spam for) counts the same way. Matt saw the
    /// spam question and a "Summarizing…" bar stacked on one message; the
    /// question comes first, and answering Not spam resolves the entry so the
    /// summary strip takes the banner's place.
    private var threadHoldsUndecidedSuspect: Bool {
        messages.contains { m in
            if m.tags.contains("suspected-spam") { return true }
            if let v = activity.byMessage[m.id], v.verdict == "spam", v.applied != true, v.resolved != true {
                return true
            }
            return false
        }
    }

    @ViewBuilder private func summaryStrip() -> some View {
        if summaryStripVisible, let id = loadedID {
            let summary = activity.byMessage[id]?.summary
            let working = activity.summarizing.contains(id)
            let trimmedSummary = summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasSummary = !(trimmedSummary?.isEmpty ?? true)
            let headline = trimmedSummary.map(Self.summaryHeadline)
            // Only a MULTI-sentence summary has anything to disclose — a
            // one-liner already IS its own headline, so no chevron for it.
            let hasMore = hasSummary && headline != trimmedSummary
            let expanded = hasMore && expandedSummaryIDs.contains(id)
            // 0.0.76 — design review: "API performance report for Tuesday,
            // September 15 2026" largely repeated a subject that already said
            // as much. SummaryRelevance is the pure rule; when the headline
            // adds nothing beyond the subject, the row below drops it in
            // favor of a tiny "Summary" label + chevron only — never a muted
            // sentence explaining that there's nothing to say (still a whole
            // line to read).
            let subject = (messages.first(where: { $0.id == id }) ?? activeMessage)?.subject ?? ""
            let isRedundant = hasSummary && (headline.map {
                SummaryRelevance.isRedundant(headline: $0, subject: subject)
            } ?? false)
            VStack(alignment: .leading, spacing: expanded ? 4 : 0) {
                // CONSTANT height, whatever the content: a wrapping summary
                // used to make the strip taller than "No summary yet", so
                // every selection change shoved the message body up/down in
                // sync with the click (0.0.76: completed summaries now
                // collapse to their headline — first sentence — one line,
                // with a chevron to disclose the rest on demand instead of
                // the strip always paying for its tallest possible content).
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.caption)
                        .foregroundStyle(Theme.accent)
                    if hasSummary, isRedundant {
                        // Minimal form: the summary doesn't say anything the
                        // subject didn't already say, so no headline text —
                        // just a tiny caption label, one caption-height line.
                        // The chevron (when there IS more than one sentence)
                        // still discloses the full text on demand; nothing
                        // stored or deleted, just de-emphasized.
                        Text("Summary")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        if hasMore {
                            HoverIconButton(size: CGSize(width: 18, height: 18), action: {
                                if expanded { expandedSummaryIDs.remove(id) } else { expandedSummaryIDs.insert(id) }
                            }) {
                                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Color.secondary)
                            }
                            .help(expanded ? "Show less" : "Show full summary")
                            .accessibilityLabel(expanded ? "Collapse summary" : "Expand summary")
                        }
                    } else if hasSummary, let headline {
                        Text(headline)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .textSelection(.enabled)
                            .help(trimmedSummary ?? "")
                        if hasMore {
                            HoverIconButton(size: CGSize(width: 18, height: 18), action: {
                                if expanded { expandedSummaryIDs.remove(id) } else { expandedSummaryIDs.insert(id) }
                            }) {
                                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Color.secondary)
                            }
                            .help(expanded ? "Show less" : "Show full summary")
                            .accessibilityLabel(expanded ? "Collapse summary" : "Expand summary")
                        }
                    } else {
                        Text(working ? "Summarizing…" : "No summary yet")
                            .font(.callout).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 8)
                    if working {
                        ProgressView().controlSize(.small)
                    } else {
                        HoverIconButton(size: CGSize(width: 22, height: 22), action: { resummarize(id) }) {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                        }
                        .help(summary == nil ? "Summarize this conversation" : "Re-summarize")
                    }
                }
                .frame(height: 24)
                // The full summary, wrapped, only while expanded — the strip
                // costs one extra line only for a summary someone actually asked
                // to see in full.
                if expanded, let trimmedSummary {
                    Text(trimmedSummary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, Theme.gutter).padding(.vertical, 4)
            .background(Theme.accent.opacity(0.05))
        }
    }

    /// Pending "Remind Me" on the loaded conversation — an accent-tinted band
    /// under the summary strip: the bell, when it fires (ReminderPhrase), and a
    /// trailing menu to move or cancel it. Same constant-height treatment as the
    /// summary strip so selection changes never shove the body around.
    /// Bumped on every ReminderStore change; read below so SwiftUI re-evaluates.
    @State private var remindersTick = 0

    @ViewBuilder private func reminderStrip() -> some View {
        let _ = remindersTick
        if let id = loadedID,
           let pending = state.reminders.pending(forMessageID: id),
           pending.kind == .reminder {
            HStack(spacing: 8) {
                Image(systemName: "bell.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.accent)
                Text(ReminderPhrase.text(fire: pending.fireDate))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                // Same icon treatment as the summary strip's refresh above.
                TriageMenu(systemName: "ellipsis",
                           help: "Change or cancel this reminder",
                           side: 22, iconFont: .caption2) {
                    Section("Change to") {
                        SnoozeMenuItems { date in
                            rescheduleReminder(pending, to: date)
                        } custom: {
                            state.customSnoozeRequest = CustomSnoozeRequest(kind: .reminder) { [weak state] date in
                                guard let state else { return }
                                if let live = state.reminders.pending(forMessageID: pending.messageID) {
                                    state.cancelReminder(live)
                                }
                                state.remindThread(messageID: pending.messageID, at: date,
                                                   subject: pending.subject, sender: pending.sender)
                            }
                        }
                    }
                    Divider()
                    Button("Cancel Reminder", role: .destructive) {
                        state.cancelReminder(pending)
                    }
                }
            }
            .frame(height: 24)
            .padding(.horizontal, Theme.gutter).padding(.vertical, 4)
            .background(Theme.accent.opacity(0.12))
        }
    }

    /// The invite card's target: the acting message's calendar part, else the
    /// newest message in the thread carrying one — an invite is often the
    /// thread ROOT with human replies after it, and the RSVP must stay
    /// reachable from the conversation view.
    private var calendarInviteMessage: ParsedMessage? {
        if let active = activeMessage, active.calendarPart != nil { return active }
        return messages.last { $0.calendarPart != nil }
    }

    /// The parsed invite for `calendarInviteMessage` (resolved by the `.task`
    /// in `body`). Held HERE, not in the card, so `displayedAttachments` can
    /// suppress the exact .ics chip the card presents.
    @State private var resolvedInvite: ResolvedCalendarInvite?

    /// The calendar event card (CalendarInviteCard, in CalendarInviteBar.swift)
    /// — mounts in the strip slot under the summary/reminder strips.
    @ViewBuilder private func calendarInviteStrip() -> some View {
        if let r = resolvedInvite, let m = messages.first(where: { $0.id == r.messageID }) {
            CalendarInviteCard(invite: r.invite, message: m, rsvps: state.calendarRSVPs)
        }
    }

    /// Swap a reminder's fire time: cancel + recreate with the same message.
    private func rescheduleReminder(_ pending: MailReminder, to date: Date) {
        if let live = state.reminders.pending(forMessageID: pending.messageID) {
            state.cancelReminder(live)
        }
        state.remindThread(messageID: pending.messageID, at: date,
                           subject: pending.subject, sender: pending.sender)
    }

    /// The summarize-on-answer body (see the `.onChange` in `body`): the
    /// Spam?/Not spam gate just cleared on the thread that is still open —
    /// request its summary now if it has none and none is in flight.
    private func summarizeOnAnswer(wasHeld: Bool, isHeld: Bool) {
        guard wasHeld, !isHeld,
              state.llm.isConfigured, state.llm.summaries,
              let id = sourceID, loadedID != nil,
              activity.byMessage[id]?.summary == nil,
              !activity.summarizing.contains(id) else { return }
        resummarize(id)
    }

    private func resummarize(_ id: String) {
        let top = messages.first { $0.id == id } ?? activeMessage
        assistant.resummarize(messageID: id, from: top?.from.display ?? "",
                          subject: top?.subject ?? "")
    }

    /// "Mark as Spam / Not Spam" answered on a suspected message this session —
    /// hides its banner immediately (`m.tags` is a parse-time snapshot that
    /// doesn't refresh in place, unlike the assistant banner's live activity log).
    @State private var answeredSuspects: Set<String> = []

    /// Per-message expand choice for the warning strips below (0.0.76: one
    /// line + a "Details" disclosure, rather than a permanent two-line band)
    /// — SESSION state kept in the view, the same pattern as
    /// `expandedSummaryIDs` (DESIGN.md ▸ "AppState stays spare"). Shared by
    /// `suspectedSpamBanner` and `assistantBanner` since only one of the two
    /// is ever visible for a given message at once.
    @State private var expandedWarningIDs: Set<String> = []

    /// The deterministic twin of `assistantBanner`: a heuristic spam layer
    /// (rules/bogofilter) suspects this message. Heuristics mark, never file
    /// (the 0.0.63 posture — SpamPipeline.classificationTagPlan), so the mail
    /// sits in the inbox with this banner asking the user to answer. Hidden
    /// while the assistant's own spam banner is up — one question at a time.
    @ViewBuilder private func suspectedSpamBanner(_ m: ParsedMessage) -> some View {
        let assistantAsking = activity.byMessage[m.id].map {
            $0.verdict == "spam" && $0.applied != true && $0.resolved != true
        } ?? false
        if m.tags.contains("suspected-spam"), !answeredSuspects.contains(m.id), !assistantAsking {
            let expanded = expandedWarningIDs.contains(m.id)
            let serverFlagged = m.tags.contains(ReplyRescue.serverSpamTag)
            HStack(spacing: 10) {
                Image(systemName: "questionmark.diamond").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(SuspectedSpamWording.bannerTitle(serverFlagged: serverFlagged))
                            .font(.callout.weight(.medium)).lineLimit(1)
                        HoverLinkText(text: expanded ? "Hide" : "Details", font: .caption2, tint: .secondary) {
                            if expanded { expandedWarningIDs.remove(m.id) } else { expandedWarningIDs.insert(m.id) }
                        }
                    }
                    if expanded {
                        Text(SuspectedSpamWording.bannerDetail(serverFlagged: serverFlagged))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                TextPillButton(title: "Mark as Spam", tint: .orange, filled: true) {
                    answeredSuspects.insert(m.id)
                    state.markSpam(messageID: m.id)
                    advancePastCurrent()   // filed to spam → flow to the next message
                }
                // "Not Spam" clears the flag and vouches for the sender — the
                // message stays right here, so don't advance.
                TextPillButton(title: "Not Spam", tint: .secondary) {
                    answeredSuspects.insert(m.id)
                    state.markNotSpam(messageID: m.id)
                }
            }
            .padding(.horizontal, Theme.gutter).padding(.vertical, 8)
            .background(Color.orange.opacity(0.10))
        }
    }

    @ViewBuilder private func assistantBanner(_ m: ParsedMessage) -> some View {
        if let v = activity.byMessage[m.id], v.verdict == "spam", v.applied != true, v.resolved != true {
            // Evidence-first wording (0.0.76): "Assistant flagged this as spam" read as a
            // conclusion the reason line then undercut with hedged, mismatch-shaped
            // language. VerdictWording is the one place list/reader/assistant agree on
            // how to phrase a verdict — see its header comment. The banner is one line
            // by default; the evidence sits behind a Details disclosure so the stack
            // above the message stays short.
            let vk = VerdictKind.from(verdict: v.verdict, applied: v.applied, trusted: false)
            let rawFrom = m.from.name.map { "\($0) <\(m.from.address)>" } ?? m.from.address
            let evidence = VerdictWording.evidence(for: vk, from: rawFrom, reason: v.reason)
            let hasEvidence = !(evidence?.isEmpty ?? true)
            let expanded = hasEvidence && expandedWarningIDs.contains(m.id)
            HStack(spacing: 10) {
                Image(systemName: "sparkles").foregroundStyle(.yellow)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(VerdictWording.title(for: vk, from: rawFrom, reason: v.reason))
                            .font(.callout.weight(.medium)).lineLimit(1)
                        if hasEvidence {
                            HoverLinkText(text: expanded ? "Hide" : "Details", font: .caption2, tint: .secondary) {
                                if expanded { expandedWarningIDs.remove(m.id) } else { expandedWarningIDs.insert(m.id) }
                            }
                        }
                    }
                    if expanded, let evidence {
                        Text(evidence).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                TextPillButton(title: "Mark as Spam", tint: .orange, filled: true) {
                    state.approveFlagged(v)
                    advancePastCurrent()   // filed to spam → flow to the next message
                }
                // "Not spam" rescues it — the message stays in the inbox, so don't advance.
                TextPillButton(title: "Not spam", tint: .secondary) { state.rejectFlagged(v, reason: "") }
                // Pop-out: the assistant panel's per-message detail — the model's
                // reason, confidence, and raw response for THIS message.
                HoverIconButton(size: CGSize(width: 26, height: 22), action: {
                    state.requestedAssistantPane = .messageDetail(m.id)
                    state.showAssistantDrawer = true
                }) {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .help("Show details in the assistant panel")
            }
            .padding(.horizontal, Theme.gutter).padding(.vertical, 8)
            .background(Color.yellow.opacity(0.10))
        }
    }

    private func load() async {
        selectedInThread = nil   // a different thread is opening — drop the in-thread selection
        revealInThread = nil
        guard let id = sourceID else {
            DebugLog.log("reader: selection cleared (nil)")
            loadRemote = false
            messages = []
            loadedID = nil
            return
        }
        // Debounce: while the selection is still moving (held arrow keys, fast
        // triage), `.task(id:)` cancels this task as the selection changes — so the
        // sleep throws and we bail before doing any heavy work. The row highlight
        // updates instantly; only a *settled* selection actually loads. (Standalone
        // windows have a fixed message, so they skip the wait.)
        if !isWindow {
            do { try await Task.sleep(nanoseconds: 180_000_000) } catch { return }
            guard sourceID == id else { return }
        }
        DebugLog.log("reader: load thread for id=\(id)")
        loadFailed = false
        do {
            let thread = await resolveEmbeddedMessages(resolveInlineImages(scopedToSolo(try await loadThreadResilient(id))))
            // The awaits above can run for SECONDS on a stale-path reconcile; if the selection
            // moved meanwhile, don't clobber the reader (or mark the wrong thread read).
            guard sourceID == id else { return }
            guard let newest = thread.last else {   // empty even after reconcile — error, not a silent blank
                loadRemote = false
                messages = []; loadedID = nil; loadFailed = true; return
            }
            DebugLog.log("reader: thread OK \(thread.count) message(s), subject=\(newest.subject)")
            // Decide the view BEFORE anything renders — session memory (the
            // view you left this thread in) → saved sender rule (an explicit
            // rule or a remembered flip) → the carried mode → the setting,
            // whose Automatic default classifies the newest message's HTML
            // (ReaderModeResolver). One shot with the thread publish below;
            // seeding in two stages rendered the default and flipped a beat
            // later ("it shouldn't flash" — owner, 2026-07-29).
            let memory = state.readerViewMemory
            let session = memory.sessionChoice(forThread: id)
            let senderPref = memory.senderPref(for: newest.from.address)
            let carried: Mode? = didSeedMode && keepModeAcrossMessages ? mode : nil
            let setting = openSetting
            // The scan is cheap but runs off the main actor anyway — only
            // when its verdict actually decides.
            let kind: HTMLMailKind = ReaderModeResolver.needsClassification(
                sessionChoice: session, senderPref: senderPref, carriedMode: carried, setting: setting)
                ? await Task.detached(priority: .userInitiated) { HTMLMailKind.classify(newest) }.value
                : .designed
            guard sourceID == id else { return }
            let newMode = ReaderModeResolver.initialMode(sessionChoice: session, senderPref: senderPref,
                                                         carriedMode: carried, setting: setting,
                                                         kind: { kind })
            let newRemote = (session ?? senderPref)?.loadImages ?? false
            didSeedMode = true
            if mode != newMode { mode = newMode }
            if loadRemote != newRemote { loadRemote = newRemote }
            // Pre-build every message's HTML OFF the main actor before publishing
            // the thread: sanitize+linkify on a heavy marketing email blocks for
            // 100s of ms, and doing it during render made held-arrow navigation
            // stutter (2026-07-07). After this, the render path is cache hits.
            let reader = newMode == .reader, remote = newRemote
            let strip = reader   // quote collapse rides reader mode everywhere (0.0.70)
            // Pre-warm the variant the render path will ask for: the single
            // full-page view pre-expands a dominant quote (E3), conversation
            // blocks never do (0.0.73). A later sub-message focus rebuilds
            // its one message synchronously — acceptable, like a mode toggle.
            let preExpand = thread.count == 1
            let t0 = Date()
            await Task.detached(priority: .userInitiated) {
                for m in thread {
                    _ = ReaderHTML.built(m, reader: reader, stripQuotes: strip, loadRemote: remote,
                                         preExpandQuotes: preExpand)
                    _ = ReaderHTML.hasVisibleContent(m, stripQuotes: strip, loadRemote: remote)
                }
            }.value
            let buildMS = Int(Date().timeIntervalSince(t0) * 1000)
            if buildMS > 100 { DebugLog.info("reader: html build \(thread.count) message(s) took \(buildMS)ms (off-main)") }
            messages = thread
            loadedID = id   // the summary strip keys off the LOADED thread (see summaryStrip)
            if let active = activeMessage { state.noteSubscription(active) }   // harvest List-Unsubscribe
            // Drop a focus that belongs to a different thread (e.g. after switching).
            // Only the main reader owns the global focus; windows leave it alone.
            if !isWindow, let f = selection.focusedMessageID, !thread.contains(where: { $0.id == f }) {
                selection.focusedMessageID = nil
            }
            // A focus that arrived WITH the thread (a child row of a thread that
            // wasn't open yet): jump to it now that its block exists.
            if !isWindow, let f = selection.focusedMessageID, thread.count > 1 {
                selectedInThread = f
                revealInThread = ConversationReveal(messageID: f)
            }
            flagged = activeMessage.map(state.effectiveIsFlagged) ?? false
            unread = false                       // opening it marks the thread read
            state.optimisticallyRead.insert(id)  // clear the list dot NOW; notmuch commits below
            state.markThreadRead(messageID: newest.id)
        } catch {
            DebugLog.log("reader: thread load FAILED: \(error)")
            guard sourceID == id else { return }   // a newer selection is loading; don't flag the old one
            loadRemote = false
            messages = []
            loadedID = nil
            loadFailed = true                       // show a visible error + Retry, never a silent blank
        }
    }

    /// `showThread`, resilient to a stale index path. On the staleIndex signal (a message file
    /// was renamed/moved out from under notmuch), reconcile through the app's indexer — which
    /// detects the rename AND runs the refresh cascade, so nothing is silently dropped — then
    /// retry. If the file is truly gone, fall back to the partial thread (the messages notmuch
    /// could still read). Never blanks.
    private func loadThreadResilient(_ id: String) async throws -> [ParsedMessage] {
        do {
            return try await state.notmuch.showThread(messageID: id)
        } catch let NotmuchClient.ShowError.staleIndex(partial) {
            DebugLog.warn("reader: stale index path — reconciling and retrying")
            reconciling = true
            defer { reconciling = false }
            await state.reconcileIndex()
            guard sourceID == id else { throw CancellationError() }   // selection moved during the reconcile
            if let recovered = try? await state.notmuch.showThread(messageID: id), !recovered.isEmpty {
                return recovered
            }
            return partial   // file truly gone — render what we could read (may be empty → the error view)
        }
    }

    /// reader.css loaded once from the bundle.
    // (ReaderHTML — the memoized body builder — lives at file scope below.)

    static let readerCSS: String = {
        guard let url = Bundle.main.url(forResource: "reader", withExtension: "css"),
              let css = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return css
    }()

    static func escaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }
}

/// One labelled line of recipient chips (From / To / Cc). Caps at 10 with an
/// "and N more" chip that expands the rest in place.
/// The reader header's Unsubscribe affordance — the reader's ONLY
/// non-menu Unsubscribe surface (the triage-cluster icon was removed by
/// owner ruling 2026-07-19; menus keep the verb). Observes BOTH live
/// sources the oracle reads (AppState publishes neither): the
/// `SubscriptionStore` — so the link appears the moment the open message
/// is harvested and re-renders when the unsubscribed flag flips, whichever
/// surface flipped it (header, menu, drawer, one-click 2xx) — and the
/// `UnsubscribeEngine` — whose hand-off acknowledgment turns the link into
/// quiet "Opened in browser" text after an unverifiable click (owner
/// feedback 2026-07-19: the link silently staying put read as
/// nothing-happened). `HoverLinkText` per the STYLEGUIDE — plain text, no
/// fill (a pill here read as a second sender chip); once done, calm
/// tertiary "Unsubscribed" state text (menus keep the live verb).
/// Vertical padding matches the ContactChip text line so the link sits on
/// the chips' baseline inside the flow row.
private struct ReaderUnsubscribeAffordance: View {
    let state: AppState
    @ObservedObject var subscriptions: SubscriptionStore
    @ObservedObject var engine: UnsubscribeEngine
    let message: ParsedMessage

    var body: some View {
        let actions = state.messageActions(for: message)
        if let header = actions.headerUnsubscribe {
            Group {
                if header.isActionable, let sub = state.knownSubscription(for: message) {
                    HoverLinkText(text: header.text, font: .caption, tint: .secondary,
                                  help: actions.unsubscribeAction.help) {
                        state.unsubscribe(sub)
                    }
                } else if !header.isActionable {
                    Text(header.text).font(.caption).foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 3)
        }
    }
}

private struct RecipientRow<Trailing: View>: View {
    let label: String
    let people: [EmailAddress]
    /// Show each chip's raw address beneath its display name — the From row's
    /// sender-identity pass (0.0.76). Off by default for To/Cc, which can carry
    /// many chips.
    var showsAddress: Bool = false
    /// Optional affordance flowed IMMEDIATELY AFTER the recipients (the From
    /// row's Unsubscribe link) — adjacent to the sender by owner's ruling;
    /// the LINK styling (plain text, no fill) is what keeps it from reading
    /// as a second sender chip (a filled pill there did, 2026-07-19).
    @ViewBuilder var trailing: Trailing
    @State private var expanded = false
    private let cap = 10

    init(label: String, people: [EmailAddress], showsAddress: Bool = false) where Trailing == EmptyView {
        self.label = label
        self.people = people
        self.showsAddress = showsAddress
        self.trailing = EmptyView()
    }

    init(label: String, people: [EmailAddress], showsAddress: Bool = false,
         @ViewBuilder trailing: () -> Trailing) {
        self.label = label
        self.people = people
        self.showsAddress = showsAddress
        self.trailing = trailing()
    }

    var body: some View {
        let shown = expanded ? people : Array(people.prefix(cap))
        let overflow = people.count - shown.count
        HStack(alignment: .top, spacing: 6) {
            Text(label)
                .font(.caption).foregroundStyle(.secondary)
                .frame(width: 34, alignment: .leading).padding(.top, 3)
            FlowLayout(spacing: 5) {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, person in
                    ContactChip(person: person, showsAddress: showsAddress)
                }
                if overflow > 0 {
                    Button { expanded = true } label: {
                        Text("and \(overflow) more")
                            .font(.caption)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Color.secondary.opacity(0.12)))
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                trailing
            }
        }
    }
}



/// Memoized reader-body builder. Sanitize (SwiftSoup parse #1) + linkify
/// (parse #2) are pure functions of (message, mode, quotes, remote-images) and
/// far too slow for the main thread on large HTML mail — so results cache by
/// key and ReaderView.load() pre-warms each thread off the main actor before
/// it renders. NSCache: thread-safe, evicts under memory pressure.
enum ReaderHTML {
    private static let cache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 300
        return c
    }()

    nonisolated static func built(_ m: ParsedMessage, reader: Bool,
                                  stripQuotes: Bool, loadRemote: Bool,
                                  preExpandQuotes: Bool = true) -> String {
        // `embeddedMessages` resolves asynchronously at load time (like
        // inlineData) — the count keys the cache so a pre-resolution build
        // can't mask the resolved forward cards.
        let key = "\(m.id)|\(reader)|\(stripQuotes)|\(loadRemote)|p\(preExpandQuotes)|e\(m.embeddedMessages.count)" as NSString
        if let hit = cache.object(forKey: key) { return hit as String }
        let html = build(m, reader: reader, stripQuotes: stripQuotes, loadRemote: loadRemote,
                         preExpandQuotes: preExpandQuotes)
        cache.setObject(html as NSString, forKey: key)
        return html
    }

    /// Whether the READER render of `m` shows anything at all — false swaps
    /// the web view for the no-content fallback (image-only marketing mail
    /// with remote images blocked renders a solid blank page otherwise).
    /// Memoized like built() and pre-warmed by load(), so the render path is
    /// a cache hit, not a main-thread parse.
    private static let visibleFlags: NSCache<NSString, NSNumber> = {
        let c = NSCache<NSString, NSNumber>()
        c.countLimit = 300
        return c
    }()

    nonisolated static func hasVisibleContent(_ m: ParsedMessage, stripQuotes: Bool,
                                              loadRemote: Bool) -> Bool {
        guard m.isHTML else {
            return !m.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let key = "\(m.id)|visible|\(stripQuotes)|\(loadRemote)|e\(m.embeddedMessages.count)" as NSString
        if let hit = visibleFlags.object(forKey: key) { return hit.boolValue }
        let html = built(m, reader: true, stripQuotes: stripQuotes, loadRemote: loadRemote)
        let visible = HTMLSanitizer.hasVisibleContent(html, allowRemoteImages: loadRemote)
        visibleFlags.setObject(NSNumber(value: visible), forKey: key)
        return visible
    }

    private nonisolated static func build(_ m: ParsedMessage, reader: Bool,
                                          stripQuotes: Bool, loadRemote: Bool,
                                          preExpandQuotes: Bool) -> String {
        // cid: image references pass through untouched — MailWebView speaks the
        // cid: scheme natively (CIDSchemeHandler serves the part bytes), so the
        // HTML stays small. An early data:-URI rewrite here pushed multi-MB
        // base64 strings through TWO SwiftSoup parses per message (field report:
        // "a very long time to load").
        let body: String
        if reader {
            if m.isHTML {
                let sanitized = HTMLSanitizer.sanitize(m.body, allowRemoteImages: loadRemote,
                                                       stripQuotes: stripQuotes, subject: m.subject,
                                                       preExpandDominantQuote: preExpandQuotes).html
                body = Linkify.linkify(inSanitizedHTML: sanitized)
            } else if stripQuotes {
                // Plaintext parity (0.0.70): a forward marker protects its
                // tail (card), a reply tail collapses behind the chip.
                body = plaintextDisplayHTML(m.body, preExpand: preExpandQuotes)
            } else {
                body = "<div style=\"white-space:pre-wrap\">\(Linkify.escapedLinkified(m.body))</div>"
            }
        } else {
            if m.isHTML {
                body = stripQuotes
                    ? HTMLSanitizer.stripQuotesHTML(m.body, subject: m.subject,
                                                    preExpandDominantQuote: preExpandQuotes)
                    : m.body
            } else {
                let text = stripQuotes ? HTMLSanitizer.stripQuotesPlaintext(m.body) : m.body
                body = "<pre>\(Linkify.escapedLinkified(text))</pre>"
            }
        }
        // Embedded rfc822 forwards render as cards in reader mode only —
        // Original stays the sender's raw markup (the chip still saves them).
        return body + unrenderedImagesHTML(m) + (reader ? embeddedMessagesHTML(m) : "")
    }

    /// A plaintext body assembled for the reader (E6): visible text, then a
    /// forward card for a marker-protected tail, then a collapse chip for a
    /// reply tail — with the E3 proportionality guard deciding whether the
    /// chip renders pre-expanded (`preExpand` false disables the guard, same
    /// thread-context contract as `sanitize`).
    nonisolated static func plaintextDisplayHTML(_ text: String, preExpand: Bool = true) -> String {
        let split = HTMLSanitizer.splitPlaintextForDisplay(text)
        var out = ""
        if !split.visible.isEmpty {
            out += "<div style=\"white-space:pre-wrap\">\(Linkify.escapedLinkified(split.visible))</div>"
        }
        if let fwd = split.forwarded {
            let attribution = HTMLSanitizer.parseForwardAttribution(in: fwd)
            var meta = ""
            if attribution.isParseable {
                let rows: [(String, String?)] = [("From", attribution.from), ("Date", attribution.date),
                                                 ("Subject", attribution.subject)]
                let rendered = rows.compactMap { name, value in
                    value.map { "<div class=\"vireo-forward-meta-row\">\(name): \(ReaderView.escaped($0))</div>" }
                }
                meta = "<div class=\"vireo-forward-meta\">\(rendered.joined())</div>"
            }
            out += """
            <div class="\(HTMLSanitizer.forwardCardClass)">\
            <div class="vireo-forward-label">\(HTMLSanitizer.forwardCardLabel)</div>\
            <a class="\(HTMLSanitizer.forwardOpenLinkClass)" href="pmfwd:0">\(HTMLSanitizer.forwardOpenLinkLabel)</a>\(meta)\
            <div class="vireo-forward-body"><div style="white-space:pre-wrap">\(Linkify.escapedLinkified(fwd))</div></div>\
            </div>
            """
        }
        if let tail = split.collapsed {
            let open = preExpand
                && split.visible.count < HTMLSanitizer.quoteGuardMinSurvivorChars
                && tail.count > split.visible.count * HTMLSanitizer.quoteGuardDominanceRatio
            out += """
            <details class="\(HTMLSanitizer.quoteWrapperClass)"\(open ? " open" : "")>\
            <summary><div class="\(HTMLSanitizer.quoteShowLabelClass)">\(HTMLSanitizer.quoteSummaryLabel)</div>\
            <div class="\(HTMLSanitizer.quoteHideLabelClass)">\(HTMLSanitizer.quoteSummaryOpenLabel)</div></summary>\
            <div style="white-space:pre-wrap">\(Linkify.escapedLinkified(tail))</div>\
            </details>
            """
        }
        return out.isEmpty ? "<div style=\"white-space:pre-wrap\"></div>" : out
    }

    /// Every resolved `message/rfc822` attachment as an inline forward card
    /// (E5) — mini-header, recursively sanitized body with remote images
    /// blocked, nested attachments as inert name chips. Appended below the
    /// body like the unrendered-images strip.
    /// Fetch the bytes of every image the reader will show: inline parts the
    /// HTML references via `cid:`, PLUS the unrendered set — orphan images
    /// (no Content-ID; the iPhone-photo shape) and cid images the body never
    /// cites — which ReaderHTML appends below the body, Apple Mail-style.
    /// Runs on the reader's own load (a user gesture); the embedded-forward
    /// window reuses it for its carrier message. One summary log line per
    /// message with images: the line that answers "the image doesn't render"
    /// field reports (2026-08-03).
    nonisolated static func resolvingInlineImages(_ thread: [ParsedMessage],
                                                  notmuch: NotmuchClient) async -> [ParsedMessage] {
        var out = thread
        for i in out.indices {
            let m = out[i]
            let unrendered = m.unrenderedImageParts
            guard m.inlineData.isEmpty,
                  (m.isHTML && !m.inlineParts.isEmpty
                    && m.body.range(of: "cid:", options: .caseInsensitive) != nil)
                    || !unrendered.isEmpty else { continue }
            var resolved: [String: Data] = [:]
            var referenced = 0
            if m.isHTML {
                for part in m.inlineParts where m.references(part) {
                    referenced += 1
                    guard let bytes = try? await notmuch.attachmentData(messageID: m.id,
                                                                        partID: part.partID),
                          !bytes.isEmpty else { continue }
                    resolved[part.contentID] = bytes
                }
            }
            for part in unrendered where resolved[part.contentID] == nil {
                guard let bytes = try? await notmuch.attachmentData(messageID: m.id,
                                                                    partID: part.partID),
                      !bytes.isEmpty else { continue }
                resolved[part.contentID] = bytes
            }
            out[i].inlineData = resolved
            DebugLog.log("reader: images for \(m.id) — inline=\(m.inlineParts.count) referenced=\(referenced) unrendered=\(unrendered.count) resolved=\(resolved.count)")
        }
        return out
    }

    private nonisolated static func embeddedMessagesHTML(_ m: ParsedMessage) -> String {
        guard !m.embeddedMessages.isEmpty else { return "" }
        return m.embeddedMessages.map { forwardCardHTML(for: $0, openable: true) }.joined()
    }

    /// One embedded message's card. Internal (not private) as a test pin.
    /// `openable` adds the "Open in New Window" link (`pmembed:` — the
    /// JS-free link channel; the hosting view owns the window) — true for
    /// inline cards, false where there is no window to open from (the
    /// embedded-message window itself, which reuses the inner render).
    nonisolated static func forwardCardHTML(for e: ParsedMessage.EmbeddedMessage,
                                            openable: Bool = false) -> String {
        let open = openable
            ? "<a class=\"\(HTMLSanitizer.forwardOpenLinkClass)\" href=\"pmembed:\(e.partID)\">\(HTMLSanitizer.forwardOpenLinkLabel)</a>"
            : ""
        return """
        <div class="\(HTMLSanitizer.forwardCardClass)">\
        <div class="vireo-forward-label">\(HTMLSanitizer.forwardCardLabel)</div>\(open)\
        \(forwardCardInnerHTML(for: e))\
        </div>
        """
    }

    /// The card's content without the bordered card chrome: mini-header,
    /// sanitized body, nested-attachment chips. The embedded-message window
    /// renders THIS as its whole page (its title bar plays the card label).
    nonisolated static func forwardCardInnerHTML(for e: ParsedMessage.EmbeddedMessage) -> String {
        var meta = ""
        let rows: [(String, String)] = [("From", e.from), ("Date", e.date), ("Subject", e.subject)]
            .filter { !$0.1.isEmpty }
        if !rows.isEmpty {
            let rendered = rows.map {
                "<div class=\"vireo-forward-meta-row\">\($0.0): \(ReaderView.escaped($0.1))</div>"
            }
            meta = "<div class=\"vireo-forward-meta\">\(rendered.joined())</div>"
        }
        let inner: String
        if e.isHTML {
            // Recursively sanitized; an embedded (foreign) message's remote
            // images stay blocked regardless of the carrier's Load Images.
            let sanitized = HTMLSanitizer.sanitize(e.body, allowRemoteImages: false, stripQuotes: false).html
            inner = Linkify.linkify(inSanitizedHTML: sanitized)
        } else {
            inner = "<div style=\"white-space:pre-wrap\">\(Linkify.escapedLinkified(e.body))</div>"
        }
        var chips = ""
        if !e.attachmentNames.isEmpty {
            let rendered = e.attachmentNames.map {
                "<div class=\"vireo-forward-attachment-chip\">\(ReaderView.escaped($0))</div>"
            }
            chips = "<div class=\"vireo-forward-attachments\">\(rendered.joined())</div>"
        }
        return "\(meta)<div class=\"vireo-forward-body\">\(inner)</div>\(chips)"
    }

    /// The images the body itself won't show — orphans (no Content-ID; the
    /// iPhone-photo shape) and uncited cid parts — appended below the body in
    /// BOTH modes, the way Apple Mail renders attached photos. Served through
    /// the same cid: handler; styles inline because Original mode has no
    /// reader.css. Empty string when there's nothing to append (cache-safe:
    /// derived from the message alone).
    private nonisolated static func unrenderedImagesHTML(_ m: ParsedMessage) -> String {
        let parts = m.unrenderedImageParts
        guard !parts.isEmpty else { return "" }
        let imgs = parts.map {
            "<img src=\"cid:\($0.contentID)\" alt=\"\" style=\"display:block;max-width:100%;height:auto;margin:12px 0 0;border-radius:6px\">"
        }.joined()
        return "<div class=\"vireo-attached-images\">\(imgs)</div>"
    }
}

/// Shown in place of the Reader-mode web view when sanitization leaves nothing
/// visible — image-only marketing mail with remote images blocked is the
/// canonical case. Plain factual copy + the one action that helps; centered
/// and box-free (the settings empty-state standard). Deliberately NOT a bird
/// moment: the reader pane's bird is the no-selection state, and this surface
/// carries an action button (DESIGN.md bird rules / empty-state carve-out).
private struct ReaderNoContentView: View {
    let showOriginal: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text("No content for Reader view")
                .font(Theme.body)
                .foregroundStyle(.secondary)
            TextPillButton(title: "Show Original", filled: true) { showOriginal() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Reports the hosting NSWindow via a zero-size background view — used to scope
/// the reader's Delete-key monitor to ITS window (the main window and each
/// standalone reader window install their own monitor; only the one whose
/// window received the event handles it).
private struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in onWindow(view?.window) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { [weak view] in onWindow(view?.window) }
    }
}

/// A LABELED toolbar action with `TriageButton`'s hover contract — faint chip
/// always visible as the hit area, deepens on hover, pointing-hand cursor
/// (STYLEGUIDE Rule #0). Sized by its label rather than the fixed square, for
/// the reply cluster's Reply / Reply All / Forward; `iconOnly` collapses to
/// the icon on narrow panes.
private struct HoverChipButton: View {
    let title: String
    let systemImage: String
    var iconOnly = false
    let action: () -> Void

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Button(action: action) {
            Group {
                if iconOnly {
                    Label(title, systemImage: systemImage).labelStyle(.iconOnly)
                        .frame(width: Theme.headerControlHeight, height: Theme.headerControlHeight)
                } else {
                    Label(title, systemImage: systemImage)
                        .padding(.horizontal, 8)
                        .frame(height: Theme.headerControlHeight)
                }
            }
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                .fill(hovering ? Color.secondary.opacity(0.18) : Color.secondary.opacity(0.06)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()   // labels never wrap/truncate (toolbar rule)
        .help(title)
        .onHover { inside in
            withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
            if inside {
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor {
                NSCursor.pop(); pushedCursor = false
            }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}

/// A LABELED pulldown ("More ⌄") with `TriageMenu`'s hover contract — the
/// reader toolbar's one destination for occasional message actions (0.0.76
/// decluttering pass — STYLEGUIDE ▸ Button taxonomy). Deliberately a text
/// label + chevron, not another anonymous icon: a design review called out
/// the old icon-only "…" as carrying its whole meaning in a tooltip. Sized by
/// its content like `HoverChipButton`, not the fixed square `HoverIconMenu`/
/// `TriageMenu` use — "More" needs more room than a single glyph.
/// `iconOnly` (the reader's compact stage, `ReaderColumnLayout`) falls back
/// to a bare "…" glyph — the one place this control goes icon-only, since
/// there's no room for the word at all.
private struct MoreActionsChip<Content: View>: View {
    var iconOnly = false
    @ViewBuilder var content: () -> Content

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Menu {
            content()
        } label: {
            Group {
                if iconOnly {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: Theme.headerControlHeight, height: Theme.headerControlHeight)
                } else {
                    HStack(spacing: 3) {
                        Text("More").font(.callout)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .frame(height: Theme.headerControlHeight)
                }
            }
            .foregroundStyle(Color.secondary)
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                .fill(hovering ? Color.secondary.opacity(0.18) : Color.secondary.opacity(0.06)))
            .contentShape(Rectangle())
        }
        // .button + .plain renders the label VERBATIM, chip included — the
        // HoverIconMenu recipe. .borderlessButton substituted its own label
        // chrome: the chip vanished and the chevron jumped in front of the
        // word, so "More" sat boxless beside a row of boxed controls
        // (2026-10-04).
        .menuStyle(.button).buttonStyle(.plain)
        .menuIndicator(.hidden).fixedSize()
        .tint(Color.secondary)
        .help("More actions")
        .accessibilityLabel("More actions")
        // `.onHover` doesn't fire on a Menu label — AppKit tracking area
        // instead (same workaround as TriageMenu/HoverIconMenu).
        .background(HoverTracking { inside in
            withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
            if inside {
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor {
                NSCursor.pop(); pushedCursor = false
            }
        })
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}
