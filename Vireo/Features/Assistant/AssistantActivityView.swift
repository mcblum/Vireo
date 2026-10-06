import SwiftUI
import AppKit

/// Right-side panel (VSCode-style, like the chat sidebar) hosting the assistant's
/// activity inside the main window — toggled from the sidebar's Assistant row.
/// Today it's the decision log + a control footer; the structure leaves room for
/// an interactive assistant later.
/// The tabs in the assistant drawer.
enum AssistantTab: String, CaseIterable, Identifiable {
    case activity, workflows, subscriptions, logs, chat
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .activity:      return "sparkles"
        case .workflows:     return "arrow.trianglehead.branch"
        case .subscriptions: return "bell.slash"
        case .logs:          return "doc.text"
        case .chat:          return "bubble.left.and.bubble.right"
        }
    }
    var title: String {
        switch self {
        case .activity:      return "Assistant review"
        case .workflows:     return "Workflow activity"
        case .subscriptions: return "Subscriptions"
        case .logs:          return "Logs"
        case .chat:          return "Chat"
        }
    }
}

/// A deep-link into the assistant panel: which pane to land on next time it shows.
/// Richer than a bare tab because the review tab has two scopes — the selected
/// message's detail (default) and the recent-decisions feed (what Settings ▸
/// Assistant's "Preview on recent mail" needs to be watching).
enum AssistantPaneRequest: Equatable {
    case tab(AssistantTab)
    /// The review tab's recent-decisions feed.
    case recentActivity
    /// The review tab's per-message detail, pinned to this Message-ID (the
    /// reader banner's pop-out) until the selection moves on.
    case messageDetail(String)
}

struct AssistantPanel: View {
    @EnvironmentObject var assistant: AssistantEngine
    @EnvironmentObject var state: AppState
    @EnvironmentObject var activity: LLMActivityLog   // per-message detail lookups
    @EnvironmentObject var selection: SelectionModel  // the detail scope follows selection
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow
    @State private var confirmingReset = false
    @State private var tab: AssistantTab = .activity

    /// The review tab's two scopes: the selected message's detail (the default,
    /// normal-user face) and the chronological decisions feed (the tuning/audit
    /// view, one segment over).
    enum ActivityScope: String, CaseIterable, Identifiable {
        case message, recent
        var id: String { rawValue }
        var title: String { self == .message ? "This Message" : "Recent Activity" }
    }
    @State private var scope: ActivityScope = .message
    /// Message-ID the banner pop-out pinned the detail to — beats the live
    /// selection until the user selects something else.
    @State private var detailMessageID: String? = nil

    private var modeBinding: Binding<AssistantMode> {
        Binding(get: { state.llm.mode },
                set: { var updated = state.llm; updated.mode = $0; state.llm = updated })
    }
    private var modelBinding: Binding<String> {
        Binding(get: { state.llm.model },
                set: { var updated = state.llm; updated.model = $0; state.llm = updated })
    }
    /// Chat is a dead-end "coming soon" pane until the assistant is configured —
    /// hide the tab entirely so a stranger never lands on it.
    private var visibleTabs: [AssistantTab] {
        state.llm.isConfigured ? AssistantTab.allCases : AssistantTab.allCases.filter { $0 != .chat }
    }
    /// Synced models, always including the current selection.
    private var modelOptions: [String] {
        guard !state.llm.model.isEmpty, !assistant.availableModels.contains(state.llm.model) else { return assistant.availableModels }
        return [state.llm.model] + assistant.availableModels
    }

    var body: some View {
        // No manual left border — the inspector draws its own separator; a second one
        // showed as a stray stroke. One opaque base grey behind everything so the
        // whole panel matches the reader pane and doesn't shift on focus loss.
        VStack(spacing: 0) {
            header
            Divider()
            content
            // The mode/model footer is only meaningful for the LLM-backed tabs, and only
            // when the assistant is actually on.
            if state.llm.isConfigured && tab != .subscriptions && tab != .logs && tab != .workflows {
                Divider()
                footer
            }
        }
        // The `.inspector` inherits the SIDEBAR's vibrancy material, so its
        // background AND its leading separator both shift with window focus — just
        // like the far-left sidebar, and unlike the content panes. Pin the whole
        // pane to the opaque content (window) background so the header/footer read
        // like the index search bar and reader toolbar and never change on focus,
        // and draw our own stable full-height leading divider.
        .background(Color(nsColor: .windowBackgroundColor))
        // Pin the inspector's vibrancy to its calm/inactive state so macOS stops
        // drawing the focus-only highlight border around the panel (the "double
        // border" when focused). With the system in its inactive look it no longer
        // paints the leading divider either — so we draw our own, always.
        .background(InspectorMaterialPin())
        // Width is driven from RootView's `pmInspectorWidth` via the reader/panel drag
        // handle now (the panel is a sibling of the reader inside the detail column, not a
        // split column), so there's no enclosing inspector split to observe here.
        // No leading separator: inside the detail column it can only span the content (it
        // can't paint up into the window's title-bar strip), so it always stopped short of
        // the top and read as a stray stub. The resize handle's gap separates the panes.
        // Populate the model list so the footer picker is usable without a trip
        // to Settings.
        .task { if assistant.availableModels.isEmpty, state.llm.isConfigured { _ = await assistant.syncLLMModels() } }
        // The Chat tab is hidden while unconfigured — don't leave the panel stuck
        // on a tab that no longer exists in the picker.
        .onChange(of: state.llm.isConfigured) {
            if !state.llm.isConfigured && tab == .chat { tab = .activity }
        }
        // Deep-link: land on a requested pane (Settings ▸ Workflows' "View all
        // activity" jumps to the workflow traces; the reader banner's pop-out
        // lands on that message's detail; Settings' preview opens the feed).
        .onAppear(perform: consumeRequestedPane)
        .onChange(of: state.requestedAssistantPane) { consumeRequestedPane() }
        // A pinned detail is only meaningful for the selection it came from —
        // moving on returns the detail scope to following the selection.
        .onChange(of: selection.selectedMessageID) { detailMessageID = nil }
    }

    private func consumeRequestedPane() {
        guard let requested = state.requestedAssistantPane else { return }
        switch requested {
        case .tab(let t):
            tab = t
        case .recentActivity:
            tab = .activity; scope = .recent
        case .messageDetail(let id):
            tab = .activity; scope = .message; detailMessageID = id
        }
        state.requestedAssistantPane = nil
    }

    /// The selected tab's content.
    @ViewBuilder private var content: some View {
        switch tab {
        case .activity:
            // Review is an AI feature — when the assistant is off, guide the user to
            // turn it on rather than showing an empty pane. (Logs & Subscriptions still work.)
            if state.llm.isConfigured {
                VStack(spacing: 0) {
                    scopeBar
                    switch scope {
                    case .message: messageDetail
                    case .recent:  recentFeed
                    }
                }
            } else {
                aiDisabledPrompt
            }
        case .workflows:
            // Workflow traces are NOT an AI feature — the tab works with the
            // assistant off (workflows run regardless).
            WorkflowActivityView(log: state.workflowActivity)
        case .subscriptions:
            SubscriptionsList(store: state.subscriptions) { sub in
                state.unsubscribe(sub)
            }
        case .logs:
            AssistantLogView()
        case .chat:
            if state.llm.isConfigured {
                ContentUnavailableView("Chat is coming soon", systemImage: "bubble.left.and.bubble.right",
                    description: Text("A conversational assistant — ask about your mail, draft replies — will live here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                aiDisabledPrompt
            }
        }
    }

    /// The review tab's scope switch — per-message detail vs. the decisions feed.
    private var scopeBar: some View {
        CapsulePicker(selection: $scope, options: Array(ActivityScope.allCases)) {
            Text($0.title)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    /// Candidate ids for the detail scope, in priority order: the banner pop-out's
    /// pinned id, then the collapsed single-message focus, then the list selection.
    private var detailCandidateIDs: [String?] {
        [detailMessageID, selection.focusedMessageID, selection.selectedMessageID]
    }

    private var messageDetail: some View {
        let entry = AssistantMessageDetailView.resolveEntry(ids: detailCandidateIDs,
                                                            byMessage: activity.byMessage)
        let trusted = entry.flatMap { MailSender.extractAddress($0.from) }
            .map(state.senderRules.contains) ?? false
        return AssistantMessageDetailView(
            entry: entry,
            hasSelection: detailCandidateIDs.contains { $0 != nil },
            isTrusted: trusted,
            isRetrying: entry?.messageID.map(assistant.retryingMessageIDs.contains) ?? false,
            onApprove: { state.approveFlagged($0) },
            onReject: { state.rejectFlagged($0, reason: $1) },
            onUnspam: { state.unmarkSpam($0) },
            onRetry: { assistant.retryAssistant($0) })
    }

    private var recentFeed: some View {
        AssistantActivityView(log: state.llmActivity,
                              senderRules: state.senderRules,
                              retrying: assistant.retryingMessageIDs,
                              onReveal: { entry in
                                  if let mid = entry.messageID {
                                      // Already-moved mail lives in Spam — switch there so it can be highlighted.
                                      state.revealMessage(mid, in: entry.applied == true ? SidebarRoute.spam : .inbox)
                                  }
                              },
                              onApprove: { state.approveFlagged($0) },
                              onReject: { state.rejectFlagged($0, reason: $1) },
                              onUnspam: { state.unmarkSpam($0) },
                              onRetry: { assistant.retryAssistant($0) },
                              onReclassifySpam: { state.flagAsSpam($0, reason: "") })
    }

    /// Shown on the AI tabs when the assistant is unconfigured — the inspector itself
    /// is always available (for Logs and this setup nudge), the AI panes just aren't
    /// populated. This is the designated connect-an-endpoint CTA.
    private var aiDisabledPrompt: some View {
        ContentUnavailableView {
            Label("AI assistant is off", systemImage: "sparkles")
        } description: {
            Text("Vireo's AI features are optional — and dormant until you connect a local model server (like Ollama). Your mail never goes to a third party. Once connected, the assistant can catch spam & phishing the filter misses and generate one-line message summaries.")
        } actions: {
            Button("Set Up in Settings…") {
                state.requestedSettingsTab = .assistant
                openWindow(id: "settings")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(spacing: 8) {
            // The drawer's primary nav: just tabs (Activity / Subscriptions / Chat).
            CapsulePicker(selection: $tab, options: visibleTabs) { t in
                Image(systemName: t.icon).help(t.title)
            }
            Spacer()
            if tab == .activity && state.llm.isConfigured {
                if assistant.llmBusy { ProgressView().controlSize(.small) }
                Menu {
                    Button("Scan next 20") { Task { await assistant.previewLLM(count: 20) } }
                        .disabled(assistant.llmBusy || state.llm.baseURL.isEmpty)
                    Divider()
                    Button("Forget all decisions…", role: .destructive) { confirmingReset = true }
                        .disabled(state.llmActivity.byMessage.isEmpty)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .confirmationDialog("Forget all assistant decisions?",
                                    isPresented: $confirmingReset, titleVisibility: .visible) {
                    Button("Forget All Decisions", role: .destructive) { assistant.resetAssistantDecisions() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Removes every assistant verdict (the llm-reviewed / llm-spam / llm-ham tags) and the saved reasons. This can't be undone.")
                }
            }
            Button { state.showAssistantDrawer = false } label: { Image(systemName: "chevron.right") }
                .buttonStyle(.borderless).help("Hide")
        }
        // Match the reader toolbar / search header height so all the dividers align.
        .padding(.horizontal, 14).frame(height: Theme.toolbarHeight)
    }

    // Control footer: the mode and model selection as small text chips. The mode
    // chip carries the stoplight color of its mode (green Preview → yellow Confirm
    // → red Full auto), echoing the verdict gradient.
    private var footer: some View {
        HStack(spacing: 10) {
            ChipMenu(options: AssistantMode.allCases, selection: modeBinding,
                     title: { $0.title }, icon: { $0.icon },
                     tint: Self.modeColor(state.llm.mode), filled: true)
            Spacer()
            ChipMenu(options: modelOptions, selection: modelBinding,
                     title: { $0 }, showChevron: false)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    /// Stoplight color for a mode — matches how active the assistant is.
    static func modeColor(_ mode: AssistantMode) -> Color {
        switch mode {
        case .previewOnly:  return .green    // safe — never touches mail
        case .confirmFirst: return .yellow   // queues for approval
        case .fullAuto:     return .red       // acts on its own
        }
    }
}

/// Small text chip used as a menu label (matches the action pills' text size), with
/// a hover background and the hand cursor. `filled` tints the background in `tint`;
/// otherwise it's a neutral chip.
private struct ChipLabel: View {
    let text: String
    var icon: String? = nil
    var showChevron: Bool = true
    var tint: Color = .secondary
    var filled: Bool = false

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon) }
            Text(text)
            if showChevron {
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).opacity(0.7)
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 8).padding(.vertical, 2)
        .background(Capsule().fill(background))
        .contentShape(Capsule())
        .onHover { inside in
            hovering = inside
            if inside { if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true } }
            else if pushedCursor { NSCursor.pop(); pushedCursor = false }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }

    private var background: Color {
        if filled { return tint.opacity(hovering ? 0.34 : 0.22) }   // yellow is light → needs a touch more
        return tint.opacity(hovering ? 0.20 : 0.12)
    }
}

/// A `ChipLabel` that opens a small selection popover *above* itself (these live in
/// the panel footer, at the window bottom, so the list must grow upward). Built on a
/// plain Button + popover rather than `Menu` — the borderless menu style overrides
/// the chip's background/font and only ever drops downward.
private struct ChipMenu<T: Hashable>: View {
    let options: [T]
    @Binding var selection: T
    let title: (T) -> String
    var icon: ((T) -> String?)? = nil
    var showChevron: Bool = true
    var tint: Color = .secondary
    var filled: Bool = false

    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            ChipLabel(text: title(selection), icon: icon?(selection) ?? nil,
                      showChevron: showChevron, tint: tint, filled: filled)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .top) {   // arrow on the source's TOP edge → popover opens UP, above the footer
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(options, id: \.self) { opt in
                        MenuRow(label: title(opt),
                                systemImage: opt == selection ? "checkmark" : (icon?(opt) ?? nil)) {
                            selection = opt; open = false
                        }
                    }
                }
                .padding(6)
            }
            .frame(minWidth: 200, maxHeight: 320)
        }
    }
}

/// One row in a `ChipMenu` popover — checkmark/icon gutter, hover highlight.
private struct MenuRow: View {
    let label: String
    var systemImage: String? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Group {
                    if let systemImage { Image(systemName: systemImage) } else { Color.clear }
                }
                .frame(width: 14)
                Text(label).lineLimit(1)
                Spacer(minLength: 12)
            }
            .font(.caption)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                .fill(hovering ? Color.secondary.opacity(0.15) : .clear))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
    }
}

/// Small search field at the top of the Activity / Subscriptions lists, styled like the
/// message-list search bar. Shared with the Workflow activity tab
/// (WorkflowActivityView) so the panel's filter fields all read the same.
struct AssistantSearchBar: View {
    @Binding var text: String
    var prompt: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
            TextField(prompt, text: $text).textFieldStyle(.plain).font(.callout)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.tertiary).help("Clear")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(.quaternary.opacity(0.5)))
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
    }
}

/// The auditable record of what the assistant did — newest first, with the model's
/// reason. Click a row to open the message; flagged rows offer Move-to-Spam /
/// Not-spam (with a reason), and "looks fine" rows can be flagged as spam.
struct AssistantActivityView: View {
    @ObservedObject var log: LLMActivityLog
    /// Trusted-sender allowlist — a row whose sender is trusted shows "Trusted", never a
    /// stale pre-trust verdict (ham/spam/error/Retry).
    @ObservedObject var senderRules: SenderRuleStore
    /// Message-IDs currently being retried — those rows show a spinner instead of Retry.
    var retrying: Set<String> = []
    var onReveal: (LLMActivity) -> Void = { _ in }
    var onApprove: (LLMActivity) -> Void = { _ in }
    var onReject: (LLMActivity, String) -> Void = { _, _ in }
    var onUnspam: (LLMActivity) -> Void = { _ in }
    var onRetry: (LLMActivity) -> Void = { _ in }
    var onReclassifySpam: (LLMActivity) -> Void = { _ in }
    @State private var search = ""          // what's typed — updates instantly
    @State private var query = ""           // debounced — what we actually filter on
    @State private var haystack: [UUID: String] = [:]   // entry id → decoded, lowercased text
    @State private var haystackRevision = -1
    /// Debounced mirror of `log.revision`. The assistant classifies in bursts (a sync or a
    /// "Summarize recent" pass records many entries back-to-back); reloading the table — which
    /// re-measures every row's SwiftUI height — on EACH one storms the main thread and makes
    /// the whole app jump. Settle once per quiet window instead. (The message list debounces
    /// the same signal; the panel didn't.)
    @State private var displayRevision = 0

    /// One decoded+lowercased searchable string per entry, rebuilt once per log
    /// revision — NOT per keystroke. Re-decoding subject/from for up to 1000 rows on
    /// every character was what made the search stutter.
    private func rebuildHaystackIfNeeded() {
        guard haystackRevision != log.revision else { return }
        var out: [UUID: String] = [:]
        out.reserveCapacity(log.recent.count)
        for e in log.recent {
            out[e.id] = (MIMEHeader.decode(e.subject) + "\u{1}" + MIMEHeader.decode(e.from)
                + "\u{1}" + (e.reason ?? "") + "\u{1}" + e.verdict + "\u{1}" + e.model).lowercased()
        }
        haystack = out
        haystackRevision = log.revision
    }

    /// The feed shows the assistant's DECISIONS — spam/ham/trusted/error — not the
    /// summary-only records the summarize/metadata pass creates. Those surface
    /// inline in the message list; here they'd bury the real verdicts (a typical
    /// mailbox has far more summaries than classifications) and, before this, all
    /// rendered as a false "Error". An entry that WAS classified keeps its verdict
    /// even when it also carries a summary, so it still appears.
    private var decisions: [LLMActivity] {
        log.recent.filter { $0.verdict != "summary" }
    }

    /// Filter by subject / sender / reason / verdict / model — a cheap substring test
    /// against the prebuilt index.
    private var filtered: [LLMActivity] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return decisions }
        return decisions.filter { haystack[$0.id]?.contains(q) ?? false }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !decisions.isEmpty { AssistantSearchBar(text: $search, prompt: "Search activity") }
            listContent.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { displayRevision = log.revision; rebuildHaystackIfNeeded() }
        // Coalesce a burst of new verdicts into ONE table reload + haystack rebuild.
        .task(id: log.revision) {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            rebuildHaystackIfNeeded()
            displayRevision = log.revision
        }
        // Debounce: filter (and reload the table) only once typing settles, so a fast
        // typist doesn't trigger a filter pass per character.
        .task(id: search) {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            query = search
        }
    }

    @ViewBuilder private var listContent: some View {
        if decisions.isEmpty {
            ContentUnavailableView("No assistant activity yet", systemImage: "sparkles",
                description: Text("When the AI assistant reviews incoming mail, every decision it makes shows up here."))
        } else if filtered.isEmpty {
            ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                description: Text("No activity matches “\(query)”."))
        } else {
            // Same fixed-height NSTableView engine as the message list. The version folds in the
            // debounced query so the list rebuilds only when the filter settles. Row height is
            // fixed (taller than the subscriptions list) so rows never measure or reflow.
            NativeList(items: filtered,
                       version: displayRevision &+ query.hashValue &+ retrying.hashValue
                           &+ senderRules.rules.count &+ senderRules.blocked.count,
                       rowHeight: 104) { entry in
                ActivityRow(entry: entry,
                            isRetrying: entry.messageID.map(retrying.contains) ?? false,
                            isTrusted: MailSender.extractAddress(entry.from).map(senderRules.contains) ?? false,
                            onReveal: { onReveal(entry) },
                            onApprove: { onApprove(entry) },
                            onReject: { onReject(entry, $0) },
                            onUnspam: { onUnspam(entry) },
                            onRetry: { onRetry(entry) },
                            onReclassifySpam: { onReclassifySpam(entry) })
            }
        }
    }
}

/// Placeholder rows shown while the activity table measures its rows on first open — same
/// silhouette as `ActivityRow` (a verdict pill + three text lines), pulsing softly.
/// How an activity-feed entry's verdict maps to a badge + row actions. The single
/// source of truth for both the label and the action chips, kept as a pure,
/// internal enum so it's unit-testable: a missing case here once painted every
/// summary-only entry (the majority of the feed) as a grey "Error" with a Retry
/// button, because `"summary"` fell through to `default`. A trusted sender (live
/// allowlist, or an entry the assistant recorded as `trusted`) supersedes any
/// stale per-message verdict — trusted mail is never spam/error.
enum VerdictKind: Equatable {
    case ok, trusted, wouldFlag, spam, summary, abstain, error

    static func from(verdict: String, applied: Bool?, trusted: Bool) -> VerdictKind {
        if trusted || verdict == "trusted" { return .trusted }
        switch verdict {
        case "ham":     return .ok
        case "spam":    return applied == true ? .spam : .wouldFlag
        case "summary": return .summary
        // The model DECLINED the content (guardrail / unsupported language) —
        // a skip, not a decision and not a failure. Must never read as OK or
        // Error: the FoundationModels guardrail refusal once rendered as a
        // confident spam:false (field find 2026-07-19).
        case "abstain": return .abstain
        default:        return .error
        }
    }

    /// Fixed-width badge label + tint. Severity gradient for spam: yellow
    /// "Review" (not yet moved — a human call is needed) → red "Spam"
    /// (actually filed). "Review" replaces the old "Flag?"/"Would flag"
    /// wording (0.0.76 design review: neither named what the badge was
    /// asking for); `VerdictWording.detailLabel` carries the spelled-out
    /// form ("Needs review — assistant thinks this may be spam") for
    /// surfaces with room to say more.
    var badge: (label: String, color: Color) {
        switch self {
        case .trusted:   return ("Trusted", .blue)
        case .ok:        return ("OK", .green)
        case .wouldFlag: return ("Review", .yellow)
        case .spam:      return ("Spam", .red)
        case .summary:   return ("Summary", .secondary)
        case .abstain:   return ("Skipped", .secondary)
        case .error:     return ("Error", .gray)
        }
    }
}

private struct ActivityRow: View {
    let entry: LLMActivity
    var isRetrying = false
    var isTrusted = false                           // sender is on the allowlist
    var onReveal: () -> Void = {}
    var onApprove: () -> Void = {}
    var onReject: (String) -> Void = { _ in }     // not spam, with reason
    var onUnspam: () -> Void = {}                  // undo a move-to-spam
    var onRetry: () -> Void = {}                   // re-run the assistant on an errored message
    var onReclassifySpam: () -> Void = {}          // model said OK but it's spam
    @State private var rejecting = false
    @State private var reason = ""
    @State private var hovering = false
    @State private var pushedCursor = false
    @State private var showingRaw = false

    var body: some View {
        // Badge in its own column; the tappable content AND the actions share the
        // right column, so the actions left-align with the subject/body.
        HStack(alignment: .top, spacing: 10) {
            badge
            VStack(alignment: .leading, spacing: 6) {
                Button(action: onReveal) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.subject.isEmpty ? "(no subject)" : MIMEHeader.decode(entry.subject))
                            .font(.subheadline).lineLimit(1)
                            .strikethrough(entry.outcome != nil, color: .secondary)
                        Text(MIMEHeader.decode(entry.from)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        if let reason = entry.reason, !reason.isEmpty {
                            // Rows are FIXED height (NativeList) — an essay of a
                            // reason must truncate, not paint past the row bounds.
                            // Hover shows the full text.
                            Text(reason).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(2)
                                .help(reason)
                        }
                        HStack(spacing: 6) {
                            Text(entry.model)
                            if let c = entry.confidence { Text("· \(Int((c * 100).rounded()))%") }
                            Text("· \(entry.date.formatted(date: .abbreviated, time: .shortened))")
                        }
                        .font(.caption2).foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(entry.outcome != nil ? 0.55 : 1)   // dim once handled elsewhere

                actions
            }
        }
        // Content padding sits inside a FULL-WIDTH highlight (side to side).
        .padding(.vertical, 7).padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(hovering ? Color.secondary.opacity(0.10) : Color.clear)
        .onHover { inside in
            hovering = inside
            if inside { if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true } }
            else if pushedCursor { NSCursor.pop(); pushedCursor = false }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
        .popover(isPresented: $rejecting) { reasonForm }
        .popover(isPresented: $showingRaw) { rawResponseView }
    }

    /// The model's raw JSON response (pretty-printed) — so you can see exactly how it
    /// judged a message, e.g. why an obvious spam came back as "ham". Entries logged
    /// before raw-capture shipped show the parsed summary instead.
    private var rawResponseView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Model response").font(.subheadline.weight(.semibold))
            Text("\(entry.model) · \(entry.verdict)\(entry.confidence.map { " · \(Int(($0 * 100).rounded()))% confident" } ?? "")")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                Text(displayBody)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 340, height: 180)
        }
        .padding(12)
    }

    private var displayBody: String { entry.responseDisplayText }

    /// Bottom action line: the spam chips that make sense for this verdict on the left,
    /// the "⋯" menu always right-justified. Chip set mirrors the badge:
    ///   OK → Mark as Spam · Would flag → Mark as Spam + Not Spam · Spam → Not Spam.
    @ViewBuilder private var actions: some View {
        HStack(spacing: 8) {
            if let outcome = entry.outcome {
                // Handled outside the assistant (deleted/archived/moved) — show what
                // happened; the row above is struck through and dimmed. No spam chips.
                Label(outcome, systemImage: Self.outcomeIcon(outcome)).font(.caption2).foregroundStyle(.secondary)
            } else {
                switch verdictKind {
                case .trusted:   EmptyView()   // trusted sender — nothing to act on
                case .ok:        markSpamChip
                case .wouldFlag: markSpamChip; notSpamChip
                case .spam:      notSpamChip
                case .summary:   EmptyView()   // a summary isn't a decision — nothing to act on
                case .abstain:   markSpamChip; if isRetrying { retryingIndicator } else { rescanChip }
                case .error:     if isRetrying { retryingIndicator } else { retryChip }
                }
            }
            Spacer(minLength: 8)
            menuButton
        }
    }

    private var verdictKind: VerdictKind {
        VerdictKind.from(verdict: entry.verdict, applied: entry.applied, trusted: isTrusted)
    }

    /// File it as spam (the mail-event listeners handle training + correcting the model).
    private var markSpamChip: some View {
        TextPillButton(title: "Mark as Spam", tint: .orange, filled: true) { onApprove() }
    }
    /// Not spam: for an applied move, undo it; for a flag, offer the teach-the-model form.
    private var notSpamChip: some View {
        TextPillButton(title: "Not Spam", tint: .secondary) {
            if entry.applied == true { onUnspam() } else { reason = ""; rejecting = true }
        }
    }
    /// Re-run the assistant on a message it couldn't classify (e.g. a transient outage).
    private var retryChip: some View {
        TextPillButton(title: "Retry", tint: Theme.accent, filled: true) { onRetry() }
    }
    /// Re-run the assistant on a message it ABSTAINED from (the model declined the
    /// content). Deliberately quieter than Retry — it usually re-abstains — but a
    /// rescan is how the raw diagnostic gets recaptured, and how a smarter model
    /// (an OS update) gets a second look at the same mail.
    private var rescanChip: some View {
        TextPillButton(title: "Rescan", tint: .secondary) { onRetry() }
    }
    /// Shown in place of Retry while the re-run is in flight, so it can't be re-clicked.
    private var retryingIndicator: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("Retrying…").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// "⋯" overflow menu — just the raw model response now (spam actions are chips).
    /// Always visible (inline), right-justified on the action line.
    private var menuButton: some View {
        Menu {
            Button { showingRaw = true } label: { Label("Show LLM response", systemImage: "curlybraces") }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 18)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("More actions")
    }

    private static func outcomeIcon(_ outcome: String) -> String {
        switch outcome {
        case "Deleted":  return "trash"
        case "Archived": return "archivebox"
        case "Moved":    return "folder"
        default:         return "checkmark"
        }
    }

    /// "You're wrong, and here's why" — optional reason that teaches the model.
    private var reasonForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Why isn’t this spam?").font(.subheadline.weight(.semibold))
            TextField("Optional — helps the assistant learn", text: $reason, axis: .vertical)
                .lineLimit(2...4).frame(width: 260)
            HStack {
                Spacer()
                Button("Not spam") { onReject(reason); rejecting = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
    }

    @ViewBuilder private var badge: some View {
        let (label, color) = verdictKind.badge
        Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.18)))
            .foregroundStyle(color)
            .frame(width: 78, alignment: .leading)   // fixed column so subjects align
            // Short label stays (this is a dense feed — 78pt is fixed for
            // alignment), but the full "why" is a hover away, same wording the
            // reader banner and the per-message detail use (VerdictWording).
            .help(VerdictWording.explanation(for: verdictKind))
    }
}

/// What the row's "Show LLM response" popover displays. Internal (not view-private)
/// so the honesty rule is unit-testable:
///
///  - the stored raw response, pretty-printed, when there is one;
///  - for a REAL verdict logged before raw-capture, a synthesis from the parsed
///    fields — clearly labeled as synthesized;
///  - for a NON-verdict (error / abstain / trusted) with no raw, the plain truth.
///    Never response-shaped JSON: fabricating `{"spam": false}` around an entry
///    whose reason was an error string is how the FoundationModels guardrail
///    refusal ("An unsupported language or locale was used") read as a confident
///    not-spam verdict (field find 2026-07-19).
extension LLMActivity {
    var responseDisplayText: String {
        if let raw, !raw.isEmpty { return Self.prettyJSON(raw) }
        guard verdict == "spam" || verdict == "ham" else {
            return "(no model response — \(reason ?? "the model returned nothing"))"
                + "\n\n(re-scan to capture the model's raw output)"
        }
        // Older real verdicts (pre raw-capture): synthesize from the parsed fields.
        var obj: [String: Any] = ["spam": verdict == "spam"]
        if let confidence { obj["confidence"] = confidence }
        if let category { obj["category"] = category }
        if let reason { obj["reason"] = reason }
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        return (String(data: data, encoding: .utf8) ?? "{}") + "\n\n(no raw response stored — re-scan to capture)"
    }

    /// Pretty-print JSON if it parses; otherwise show the raw text as-is.
    private static func prettyJSON(_ s: String) -> String {
        guard let data = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let out = String(data: pretty, encoding: .utf8) else { return s }
        return out
    }
}

/// Pins the inspector's nearest `NSVisualEffectView` to `.inactive`, so macOS keeps
/// the panel in its calm look and never draws the focus-only highlight border (the
/// "double border" when focused). The leading divider is then supplied by the panel
/// itself. The sidebar is a sibling, so its focus behavior is untouched.
/// Uniquely-named marker NSView so the split-view walk in WindowStatePersistence can
/// positively identify the inspector column's subtree (see configureSplitViews). We own
/// this class, so `view is InspectorMarkerView` is robust — unlike scanning SwiftUI's
/// debug class names, which only incidentally embed the representable's type name.
final class InspectorMarkerView: NSView {}

private struct InspectorMaterialPin: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { let v = InspectorMarkerView(); pin(from: v); return v }
    func updateNSView(_ nsView: NSView, context: Context) { pin(from: nsView) }

    private func pin(from view: NSView) {
        DispatchQueue.main.async {
            // Pin EVERY effect view up the chain — the focus highlight is drawn by an
            // outer one, not just the innermost. The sidebar is a sibling (not an
            // ancestor), so its own vibrancy is left alone.
            var current: NSView? = view
            while let v = current {
                if let effect = v as? NSVisualEffectView { effect.state = .inactive }
                current = v.superview
            }
        }
    }
}

/// Subscriptions tab — mailing lists harvested from `List-Unsubscribe`, each with a
/// one-tap unsubscribe. Mirrors the activity list's styling so the drawer is cohesive.
private struct SubscriptionsList: View {
    @ObservedObject var store: SubscriptionStore
    var onUnsubscribe: (Subscription) -> Void
    @State private var search = ""
    @State private var filter: SubscriptionFilter = .all

    /// State filter first, then the search text over sender name / email / the
    /// last subject seen from them.
    private var filtered: [Subscription] {
        let byState = store.all.filter { filter.matches($0) }
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return byState }
        return byState.filter { s in
            MIMEHeader.decode(s.senderName).lowercased().contains(q)
                || s.senderEmail.lowercased().contains(q)
                || MIMEHeader.decode(s.lastSubject).lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !store.all.isEmpty {
                AssistantSearchBar(text: $search, prompt: "Search subscriptions")
                CapsulePicker(selection: $filter, options: Array(SubscriptionFilter.allCases)) {
                    Text($0.rawValue)
                }
                .controlSize(.small)
                .padding(.horizontal, 10).padding(.bottom, 8)
            }
            listContent.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var listContent: some View {
        if store.all.isEmpty {
            ContentUnavailableView("No subscriptions yet", systemImage: "bell.slash",
                description: Text("Mailing lists show up here as you open mail that includes an unsubscribe link."))
        } else if filtered.isEmpty {
            ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                description: Text(emptyDescription))
        } else {
            NativeList(items: filtered,
                       version: store.revision &+ search.hashValue &+ filter.rawValue.hashValue,
                       rowHeight: 70) { sub in
                SubscriptionRow(sub: sub,
                                onUnsubscribe: { onUnsubscribe(sub) },
                                onSetUnsubscribed: { store.setUnsubscribed(sub.id, $0) },
                                onForget: { store.remove(sub.id) })
            }
        }
    }

    private var emptyDescription: String {
        let q = search.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { return "No subscriptions match “\(q)”." }
        switch filter {
        case .all:          return "No subscriptions."
        case .subscribed:   return "Nothing still subscribed — nice."
        case .unsubscribed: return "Nothing unsubscribed yet."
        case .failed:       return "No failed unsubscribes."
        }
    }
}

private struct SubscriptionRow: View {
    let sub: Subscription
    var onUnsubscribe: () -> Void
    /// The user's manual verdict — "I finished it in the browser" (or undid it).
    var onSetUnsubscribed: (Bool) -> Void
    var onForget: () -> Void
    @State private var hovering = false
    @State private var showingAttempts = false
    @State private var pushedCursor = false
    /// Forget is a deletion → always confirm (DESIGN.md; field incident
    /// 2026-07-18: a mis-click silently dropped an entry).
    @State private var confirmingForget = false

    private var lastAttempt: UnsubscribeAttempt? { sub.attemptLog.last }
    private var lastFailed: Bool { lastAttempt?.succeeded == false }
    private var hasAttempts: Bool { !sub.attemptLog.isEmpty }
    /// Last attempt was a hand-off (browser/mailto) or an unconfirmed fetch —
    /// Vireo can't know the outcome; surface that instead of implying success.
    private var lastUnconfirmed: Bool {
        !sub.unsubscribed && lastAttempt != nil && lastAttempt?.succeeded == nil
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(MIMEHeader.decode(sub.senderName)).font(.subheadline).lineLimit(1)
                Text(sub.senderEmail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if lastFailed, let a = lastAttempt {
                    // Surface the failure inline; the click-through has the raw result.
                    Text("Unsubscribe failed · \(a.httpStatus.map { "HTTP \($0)" } ?? (a.error ?? "no response"))")
                        .font(.caption2).foregroundStyle(.orange).lineLimit(1)
                } else if lastUnconfirmed, let a = lastAttempt {
                    // A hand-off isn't a result — say so, and point at the
                    // manual confirm (right-click ▸ Mark as Unsubscribed).
                    Text("\(a.method.label) · unconfirmed — right-click to mark done")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                } else if !sub.lastSubject.isEmpty {
                    Text(MIMEHeader.decode(sub.lastSubject)).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if sub.unsubscribed {
                Label("Unsubscribed", systemImage: "checkmark").font(.caption2).foregroundStyle(.secondary)
            } else {
                TextPillButton(title: lastFailed ? "Retry" : "Unsubscribe", tint: .orange, filled: true) { onUnsubscribe() }
            }
        }
        // Full-width hover (side to side) — the cell spans the column.
        .padding(.vertical, 8).padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(hovering ? Color.secondary.opacity(0.10) : Color.clear)
        .onHover { over in
            hovering = over
            // Attempt history makes the row itself clickable → hand cursor.
            if over, hasAttempts, !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            else if !over, pushedCursor { NSCursor.pop(); pushedCursor = false }
        }
        .onTapGesture { if hasAttempts { showingAttempts = true } }
        .popover(isPresented: $showingAttempts, arrowEdge: .trailing) {
            UnsubscribeAttemptsDetail(sub: sub)
        }
        .contextMenu {
            if hasAttempts { Button("Show Unsubscribe Attempts") { showingAttempts = true } }
            // Manual verdict: hand-offs no longer flip the flag, so this is how
            // "I finished it in the browser" gets recorded — as the user's word.
            if sub.unsubscribed {
                Button("Mark as Still Subscribed") { onSetUnsubscribed(false) }
            } else {
                Button("Mark as Unsubscribed") { onSetUnsubscribed(true) }
            }
            Button("Forget this entry…", role: .destructive) { confirmingForget = true }
        }
        .confirmationDialog("Forget \(MIMEHeader.decode(sub.senderName))?",
                            isPresented: $confirmingForget, titleVisibility: .visible) {
            Button("Forget Entry", role: .destructive) { onForget() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes this subscription and its unsubscribe history from the list. It returns if another email from this sender is opened.")
        }
    }
}

/// Raw per-attempt record for one subscription — timestamp, method, target, HTTP
/// status / transport error, and the (bounded) response body exactly as the server
/// sent it. This is the "is it actually working?" view.
private struct UnsubscribeAttemptsDetail: View {
    let sub: Subscription

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Unsubscribe attempts — \(sub.senderEmail)").font(.headline)
                ForEach(Array(sub.attemptLog.reversed().enumerated()), id: \.offset) { _, a in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Circle().fill(color(for: a)).frame(width: 7, height: 7)
                            Text(a.method.label).font(.caption.weight(.semibold))
                            if let via = a.via {
                                Text(via).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(a.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Text(outcome(for: a)).font(.caption).foregroundStyle(color(for: a))
                        }
                        Text(a.target).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled).lineLimit(3)
                        if let err = a.error {
                            Text(err).font(.caption2).foregroundStyle(.orange).textSelection(.enabled)
                        }
                        if let body = a.responseSnippet {
                            Text(body).font(.caption2.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.controlRadius))
                        }
                    }
                }
            }
            .padding(14)
        }
        .frame(width: 400)
        .frame(minHeight: 120, maxHeight: 420)
    }

    private func outcome(for a: UnsubscribeAttempt) -> String {
        switch a.succeeded {
        case true?:  "HTTP \(a.httpStatus ?? 0) ✓"
        case false?: a.httpStatus.map { "HTTP \($0)" } ?? "failed"
        case nil:    "handed off"
        }
    }

    private func color(for a: UnsubscribeAttempt) -> Color {
        switch a.succeeded {
        case true?:  .green
        case false?: .orange
        case nil:    .secondary
        }
    }
}

/// Virtualized, read-only log renderer. A SwiftUI `Text` re-measures its whole document on
/// layout and on every hover; NSTextView (TextKit) lays out lazily and selects natively, so
/// it stays instant no matter how long the log grows. The text storage is rebuilt only when
/// `signature` changes, and it sticks to the bottom only when already scrolled there (so a
/// 2s live-tail refresh never yanks the view away while you're reading older entries).
private struct LogTextView: NSViewRepresentable {
    let lines: [String]
    let isLLM: Bool
    let prettyCache: [String: String]
    let nsColor: (String) -> NSColor
    let signature: String

    func makeNSView(context: Context) -> NSScrollView {
        let tv = NSTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.allowsUndo = false
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 12, height: 8)
        tv.textContainer?.lineFragmentPadding = 0
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = true
        tv.autoresizingMask = [.width]

        let scroll = NSScrollView()
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        context.coordinator.textView = tv
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        guard let tv = c.textView, c.signature != signature else { return }   // skip hover/no-op re-renders
        c.signature = signature

        // Stay pinned to the latest entries only if the user is already at the bottom.
        let nearBottom: Bool = {
            guard let doc = scroll.documentView else { return true }
            return scroll.contentView.bounds.maxY >= doc.bounds.maxY - 24
        }()

        let font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        let out = NSMutableAttributedString()
        let sep = isLLM ? "\n\n" : "\n"
        for (i, line) in lines.enumerated() {
            let text = isLLM ? (prettyCache[line] ?? line) : line
            out.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: nsColor(line)]))
            if i < lines.count - 1 { out.append(NSAttributedString(string: sep, attributes: [.font: font])) }
        }
        tv.textStorage?.setAttributedString(out)
        if nearBottom { tv.scrollToEndOfDocument(nil) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { weak var textView: NSTextView?; var signature = "" }
}

/// Live tail of the app's logs, kept in the Assistant drawer with the other advanced
/// tools (Debug builds only). A footer switches between the **System log**
/// (`DebugLog.url` — sync/IMAP/reader/LLM-call diagnostics, level-filterable) and
/// the **Raw LLM log** (`llm-calls.jsonl` — every request + raw response sent to the model).
private struct AssistantLogView: View {
    @State private var lines: [String] = []
    @State private var search = ""
    @State private var levelFilter: LevelFilter = .all
    @State private var source: LogSource = .system
    @State private var note: String?          // transient "Copied" / "Cleared" feedback
    @State private var prettyCache: [String: String] = [:]   // raw JSONL line → pretty-printed (LLM source)
    /// Live tail on/off. The pane has always re-read the file every 2s — this
    /// makes that state VISIBLE and pausable (frozen scrollback while digging
    /// through a burst; flip back and it catches up immediately).
    @State private var live = true

    private static let tailLimit = 600       // system log lines
    private static let llmTailLimit = 200    // LLM calls — each renders as a multi-line JSON block

    /// Which log the pane shows — chosen in the footer.
    private enum LogSource: String, CaseIterable, Identifiable {
        case system = "System log", llm = "Raw LLM log"
        var id: String { rawValue }
        var title: String { rawValue }
        var icon: String { self == .system ? "doc.text" : "curlybraces" }
        var path: String { self == .system ? DebugLog.url.path : LLMCallLog.url.path }
    }

    /// The level chips. `.all` passes everything (including legacy un-tagged lines).
    private enum LevelFilter: String, CaseIterable, Identifiable {
        case all = "All", info = "Info", warn = "Warn", error = "Error"
        var id: String { rawValue }
        var level: DebugLog.Level? {
            switch self { case .all: return nil; case .info: return .info
                          case .warn: return .warn; case .error: return .error }
        }
    }

    /// A line's level, parsed from its `[INFO|WARN|ERROR]` tag (nil for legacy lines).
    private static func level(of line: String) -> DebugLog.Level? {
        if line.contains("[ERROR]") { return .error }
        if line.contains("[WARN]")  { return .warn }
        if line.contains("[INFO]")  { return .info }
        return nil
    }

    private var filtered: [String] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let want = source == .system ? levelFilter.level : nil   // levels only exist in the system log
        return lines.filter { line in
            (q.isEmpty || line.lowercased().contains(q)) && (want == nil || Self.level(of: line) == want)
        }
    }

    /// Per-line color for the NSTextView log: by level for the system log; by the call's
    /// verdict for the LLM log. So warnings/errors (or spam/error verdicts) jump out.
    private func nsColor(for line: String) -> NSColor {
        switch source {
        case .system:
            switch Self.level(of: line) { case .error: return .systemRed; case .warn: return .systemOrange
                                          default: return .secondaryLabelColor }
        case .llm:
            if line.contains("\"verdict\":\"error\"") { return .systemRed }
            if line.contains("\"verdict\":\"spam\"")  { return .systemOrange }
            return .secondaryLabelColor
        }
    }

    /// Pretty-print one JSONL call entry. The model's `response` (itself a JSON string)
    /// is parsed and inlined so it nests as an object instead of an escaped one-liner.
    /// Falls back to the raw line if it doesn't parse.
    private static func prettyEntry(_ line: String) -> String {
        guard let data = line.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              var obj = parsed as? [String: Any] else { return line }
        if let resp = obj["response"] as? String, let rdata = resp.data(using: .utf8),
           let robj = try? JSONSerialization.jsonObject(with: rdata) {
            obj["response"] = robj
        }
        guard let pretty = try? JSONSerialization.data(withJSONObject: obj,
                                                       options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: pretty, encoding: .utf8) else { return line }
        return string
    }

    var body: some View {
        VStack(spacing: 0) {
            AssistantSearchBar(text: $search, prompt: source == .system ? "Search logs" : "Search LLM calls")
            HStack(spacing: 8) {
                if source == .system {
                    CapsulePicker(selection: $levelFilter, options: Array(LevelFilter.allCases)) {
                        Text($0.rawValue)
                    }
                    .controlSize(.small)
                }
                Spacer()
                if let note { Text(note).font(.caption2).foregroundStyle(.secondary) }
                // Tail state — green "Live" while following, grey "Paused" when not.
                TextPillButton(title: live ? "\u{25CF} Live" : "\u{25CF} Paused",
                               tint: live ? .green : .secondary, filled: true) {
                    live.toggle()
                    if live { Task { await load() } }   // catch up NOW, not at the next tick
                }
                .help(live ? "Following the log — click to pause" : "Paused — click to follow")
                Text("\(filtered.count)").font(.caption2).foregroundStyle(.tertiary)
                logIcon("doc.on.doc", "Copy visible log") { copyLog() }
                logIcon("doc.on.clipboard", "Copy log file path") { copyPath() }
                logIcon("trash", source == .system ? "Clear the log" : "Clear the LLM log") { clearLog() }
            }
            .padding(.horizontal, 12).padding(.bottom, 6)
            Divider()
            content
            Divider()
            footer
        }
        .task {   // tail while the tab is open; cancelled when it closes
            while !Task.isCancelled {
                if live { await load() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onChange(of: source) { Task { await load() } }   // switch source without waiting for the next tick
    }

    @ViewBuilder private var content: some View {
        if filtered.isEmpty {
            ContentUnavailableView(lines.isEmpty ? "No entries" : "No matches",
                systemImage: source.icon,
                description: Text(emptyDescription))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // Native NSTextView (TextKit) rather than one SwiftUI `Text`: the log is up to
            // hundreds of multi-line JSON blocks, and `Text` isn't virtualized — it
            // re-measured the WHOLE document on layout AND on every hover (the relayout
            // storm that made this pane crawl on open). NSTextView lays out lazily, selects
            // natively, and rebuilds its storage only when `contentSignature` changes.
            LogTextView(lines: filtered, isLLM: source == .llm, prettyCache: prettyCache,
                        nsColor: { nsColor(for: $0) }, signature: contentSignature)
                .id(source)   // fresh view (re-scrolls to bottom) when the source switches
        }
    }

    /// Cheap change-token so the text view rebuilds only when the visible content really
    /// changes — unrelated re-renders (hover, the transient "Copied"/"Cleared" note) skip it.
    private var contentSignature: String {
        "\(source.rawValue)|\(search)|\(levelFilter.rawValue)|\(filtered.count)|\(filtered.last ?? "")"
    }

    private var emptyDescription: String {
        if !lines.isEmpty { return "Nothing matches the current filter." }
        return source == .system
            ? "Diagnostics (sync, IMAP, reader, LLM calls) stream in here as you use the app."
            : "Every request the assistant sends to the model — and the raw response — is recorded here, one JSON object per call."
    }

    /// Footer source switcher — the same chip control as the mode/model footer on the
    /// Activity tab, so the drawer stays cohesive.
    private var footer: some View {
        HStack(spacing: 10) {
            Spacer()
            ChipMenu(options: LogSource.allCases, selection: $source,
                     title: { $0.title }, icon: { $0.icon })
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    /// A polished toolbar icon — full hit area, hand cursor + hover bg (Rule #0), tooltip.
    private func logIcon(_ symbol: String, _ tip: String, _ action: @escaping () -> Void) -> some View {
        HoverIconButton(size: CGSize(width: 28, height: 24), action: action) {
            Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .help(tip)
    }

    /// Runs every 2 s while the tab is open, over a log of up to MBs — so the
    /// read and split happen off main (#21); main only assigns the tail.
    private func load() async {
        let current = source
        let path = current.path
        let limit = current == .llm ? Self.llmTailLimit : Self.tailLimit
        let tail = await Task.detached(priority: .utility) { Self.tailLines(ofFile: path, limit: limit) }.value
        // A source switch mid-read: that read's result is stale.
        guard current == source, tail != lines else { return }
        lines = tail
        // Pretty-print new LLM entries once (here), not per render/keystroke — keeps the
        // viewer snappy as the log grows.
        if source == .llm {
            let keep = Set(tail)
            var cache = prettyCache.filter { keep.contains($0.key) }
            for line in tail where cache[line] == nil { cache[line] = Self.prettyEntry(line) }
            prettyCache = cache
        }
    }
    /// The newest `limit` non-empty lines of `path`, newest first. Pure file
    /// read + split; never on main.
    nonisolated private static func tailLines(ofFile path: String, limit: Int) -> [String] {
        let raw = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        // Blank lines (both files end with a trailing newline) would float to the
        // top once reversed — drop them for both sources.
        let all = raw.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init).filter { !$0.isEmpty }
        // Newest first: both files append chronologically, so display the tail
        // reversed — the latest entry is what you opened the log to see.
        return Array((all.count > limit ? Array(all.suffix(limit)) : all).reversed())
    }

    private func copyLog() {
        // Copy what's shown: pretty blocks for the LLM log, raw lines for the system log.
        // (The raw JSONL file is still one click away via Copy path.)
        let text = source == .llm
            ? filtered.map { prettyCache[$0] ?? Self.prettyEntry($0) }.joined(separator: "\n\n")
            : filtered.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flash("Copied")
    }
    private func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(source.path, forType: .string)
        flash("Path copied")
    }
    private func clearLog() {
        // main-actor I/O: explicit click; truncates one file (an atomic write of zero bytes).
        try? "".write(toFile: source.path, atomically: true, encoding: .utf8)
        lines = []
        flash("Cleared")
    }

    /// Show a short confirmation next to the count, then fade it.
    private func flash(_ message: String) {
        note = message
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            if note == message { note = nil }
        }
    }
}
