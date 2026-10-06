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
    @EnvironmentObject var state: AppState
    @EnvironmentObject var mailTicker: MailTicker   // per-sync bump → refresh the open thread (#13)
    @EnvironmentObject var selection: SelectionModel  // the reader FOLLOWS selection — observed
                                                      // here, not via AppState (per-click isolation)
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
    /// Read by `ReaderSummaryStrip` (its own `@AppStorage`), not by this body.
    static let showSummaryInReaderKey = "pmShowReaderSummary"
    /// Settings ▸ Appearance ▸ "Message view" — which mode a newly opened message
    /// starts in (`ReaderOpenMode`; Automatic = by HTMLMailKind), and whether
    /// flipping the toggle sticks as you move down the list.
    /// Sticky was the old (only) behavior: switching ONE message to Original left
    /// every message after it in Original, which reads as the app forgetting your
    /// default rather than honoring a per-message choice.
    @AppStorage(ReaderView.defaultModeKey) private var defaultModeRaw = ReaderOpenMode.fallback.rawValue
    @AppStorage(ReaderView.keepModeAcrossMessagesKey) var keepModeAcrossMessages = false
    static let defaultModeKey = "pmReaderDefaultMode"
    static let keepModeAcrossMessagesKey = "pmReaderKeepMode"
    var openSetting: ReaderOpenMode { ReaderOpenMode(storedValue: defaultModeRaw) }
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
    var sourceID: Message.ID? { overrideMessageID ?? selection.selectedMessageID }
    var isWindow: Bool { overrideMessageID != nil }

    @State var messages: [ParsedMessage] = []   // the whole thread, oldest → newest
    @State var loadFailed = false               // showThread threw even after reconcile — show an error, not a blank
    @State var reconciling = false              // reconciling a stale index path (notmuch new) — show a spinner
    @State private var hoveredLink: LinkHoverInfo?      // link under the pointer → the destination capsule (LinkHover.swift)
    /// Seeded from `defaultMode` on first appearance and re-seeded per message
    /// unless the user asked the choice to stick (see keepModeAcrossMessages).
    @State var mode: Mode = .reader
    @State var didSeedMode = false
    @State var loadRemote = false
    // Local mirrors of the open message's tags, for responsive toolbar icons
    // (the index update is async; we don't reload the message to see it).
    @State var flagged = false
    /// Flag micro-bounce trigger — bumped ONLY in the flag gesture closures
    /// (never by the `flagged` reseeds on selection change / thread load).
    @State private var flagPop = 0
    @State var unread = false
    // "Discard Draft" pending confirmation (destructive → always confirm) —
    // one item-based dialog for every reader discard path: the toolbar button,
    // the Delete key, and the web-view body menu.
    @State var draftToDiscard: ParsedMessage?
    // "Delete Forever" pending confirmation (Fallen's escape hatch) — the
    // overflow menu and the toolbar cluster both report into this one item.
    @State private var deleteForeverTarget: [String]?
    // This reader's window + Delete-key monitor (see installDeleteMonitor).
    @State var hostWindow: NSWindow?
    @State var deleteMonitor: Any?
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
    @State var selectedInThread: String? = nil
    /// The jump request ConversationView scrolls to (a list child-row click, or
    /// a focus that arrived with the thread load). Token-keyed so re-jumping to
    /// the same message scrolls again.
    @State var revealInThread: ConversationReveal?

    /// The in-conversation selection, if it's still part of the open thread.
    var selectedMessage: ParsedMessage? {
        guard let sid = selectedInThread else { return nil }
        return messages.first { $0.id == sid }
    }
    /// Whether the toolbar should act on ONE message (a collapsed focus or an in-thread
    /// selection) rather than the whole conversation.
    private var actsOnSingleMessage: Bool { selectedMessage != nil }

    /// The message the toolbar/metadata act on: the collapsed-focused one, else the
    /// in-conversation selection, else the latest.
    var activeMessage: ParsedMessage? { selectedMessage ?? messages.last }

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
                        .environmentObject(state.assistant)
                        .environmentObject(state.llmActivity)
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
                  state.llmActivity.byMessage[id]?.summary == nil,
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
        .onChange(of: mailTicker.inboxVersion) { Task { await refreshOpenThread() } }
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
                    // The watcher observes the activity log (this body no
                    // longer does — #29) and carries the same `.onChange`.
                    .background(suspectGateWatcher())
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

    // MARK: - Subviews (#29)
    //
    // Each piece of chrome is its own struct view taking the inputs it reads
    // (ReaderToolbar.swift, ReaderMetadataBox.swift, ReaderSummaryStrip.swift,
    // ReaderReminderStrip.swift, ReaderWarningBanners.swift). Built in these
    // small functions — not inline — so neither `body`'s root chain (at the
    // type-checker's limit) nor `scrolledContent` pays for their initializers.

    private func toolbar(_ m: ParsedMessage?) -> some View {
        ReaderToolbar(message: m, isWindow: isWindow,
                      actsOnSingleMessage: actsOnSingleMessage,
                      replyTarget: { replyTarget }, translator: translator,
                      flagged: $flagged, unread: $unread, flagPop: $flagPop,
                      draftToDiscard: $draftToDiscard, deleteForeverTarget: $deleteForeverTarget,
                      onEditDraft: { openDraftEditor($0) }, onAdvance: advancePastCurrent)
    }

    private func metadataBox(_ m: ParsedMessage, count: Int) -> some View {
        ReaderMetadataBox(message: m, count: count, mode: mode, loadRemote: loadRemote,
                          onSetMode: { userSetMode($0) },
                          onLoadImages: { loadRemote = true; rememberViewChoice() },
                          onPinChanged: { pinTick += 1 })
    }

    /// The summarize-on-answer `.onChange` (see `scrolledContent`), carried by
    /// a watcher that observes the activity log — this body no longer does.
    private func suspectGateWatcher() -> some View {
        ReaderSuspectGateWatcher(activity: state.llmActivity, messages: messages) {
            summarizeOnAnswer(wasHeld: $0, isHeld: $1)
        }
    }

    private func summaryStrip() -> some View {
        ReaderSummaryStrip(activity: state.llmActivity, loadedID: loadedID, messages: messages,
                           activeSubject: activeMessage?.subject,
                           summariesConfigured: state.llm.isConfigured && state.llm.summaries,
                           expandedSummaryIDs: $expandedSummaryIDs,
                           onResummarize: { resummarize($0) })
    }

    private func reminderStrip() -> some View {
        ReaderReminderStrip(reminders: state.reminders, state: state, loadedID: loadedID)
    }

    private func assistantBanner(_ m: ParsedMessage) -> some View {
        ReaderAssistantBanner(activity: state.llmActivity, state: state, message: m,
                              expandedWarningIDs: $expandedWarningIDs,
                              onAdvance: advancePastCurrent)
    }

    private func suspectedSpamBanner(_ m: ParsedMessage) -> some View {
        ReaderSuspectedSpamBanner(activity: state.llmActivity, state: state, message: m,
                                  answeredSuspects: $answeredSuspects,
                                  expandedWarningIDs: $expandedWarningIDs,
                                  onAdvance: advancePastCurrent)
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
    func advancePastCurrent() {
        guard !isWindow else { return }
        if let id = selection.selectedMessageID { selection.advanceSelection(pastThreadID: id) }
        else { selection.selectedMessageID = nil }
    }

    static func dateString(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .shortened) }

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

    /// Keyed to the LOADED thread (`loadedID`), not the live selection — held
    /// arrow keys move the selection many times per second, and a strip bound to
    /// it flickered through stale summaries while the body (debounced) held still.
    @State var loadedID: String?

    /// Per-message expand/collapse choice for the summary strip — SESSION
    /// state, kept in the view (DESIGN.md ▸ "AppState stays spare": this is
    /// pure UI-visit-scoped state, not a persisted preference or anything a
    /// second window needs to see). Collapsed (not in the set) is the
    /// default for a completed summary; the toggle remembers per message ID
    /// for as long as the app stays open.
    @State private var expandedSummaryIDs: Set<String> = []

    /// `ReaderView.holdsUndecidedSuspect` (ReaderSummaryStrip.swift) over the
    /// LOADED thread. Read off the log WITHOUT observing it: this body no
    /// longer re-renders per activity publish (#29) — the strips/banners and
    /// `ReaderSuspectGateWatcher` observe it instead.
    private var threadHoldsUndecidedSuspect: Bool {
        Self.holdsUndecidedSuspect(messages, byMessage: state.llmActivity.byMessage)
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

    /// The summarize-on-answer body (see the `.onChange` in `body`): the
    /// Spam?/Not spam gate just cleared on the thread that is still open —
    /// request its summary now if it has none and none is in flight.
    private func summarizeOnAnswer(wasHeld: Bool, isHeld: Bool) {
        guard wasHeld, !isHeld,
              state.llm.isConfigured, state.llm.summaries,
              let id = sourceID, loadedID != nil,
              state.llmActivity.byMessage[id]?.summary == nil,
              !state.llmActivity.summarizing.contains(id) else { return }
        resummarize(id)
    }

    private func resummarize(_ id: String) {
        let top = messages.first { $0.id == id } ?? activeMessage
        state.assistant.resummarize(messageID: id, from: top?.from.display ?? "",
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

    /// reader.css loaded once from the bundle.
    // (ReaderHTML — the memoized body builder — lives at file scope below.)

    // main-actor I/O: a few-KB bundle resource, read once per process (static let).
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
