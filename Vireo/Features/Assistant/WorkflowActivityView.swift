import SwiftUI
import AppKit

/// The assistant panel's "Workflow activity" tab — the cross-workflow trace
/// viewer: every firing receipt from every workflow (`workflow-activity.json`),
/// newest first, one row per firing. The per-workflow "Recent activity" card in
/// Settings ▸ Workflows shows a workflow its own last few receipts; this is the
/// superset — "which workflows did which things to my mail" — and it lives in
/// the inspector because those are mail-context questions: with a message
/// selected in the list, the stream defaults to THAT message's receipts
/// ("what touched this email"), with a one-click escape back to everything.
struct WorkflowActivityView: View {
    @EnvironmentObject var state: AppState
    /// The context scope follows the main window's selection — observed via the
    /// model (selection moved off AppState; see SelectionModel).
    @EnvironmentObject var selection: SelectionModel
    /// Observed directly (not through AppState) so a firing that lands while
    /// the panel is open republishes `entries`/`revision` and the list updates
    /// live — the same wiring as the assistant activity list beside it.
    @ObservedObject var log: WorkflowActivityLog

    @State private var filterWorkflowID: UUID?     // nil = all workflows
    @State private var problemsOnly = false
    @State private var search = ""                 // what's typed — updates instantly
    @State private var query = ""                  // debounced — what we filter on
    /// entry id → prebuilt lowercased search text, rebuilt once per log
    /// revision — never per keystroke (the assistant list's discipline).
    @State private var haystack: [UUID: String] = [:]
    @State private var haystackRevision = -1
    /// The message-ids of the selected conversation (the context scope). Seeded
    /// synchronously with the selected id, then widened to the whole thread by
    /// an async notmuch lookup — receipts key on the message a workflow acted
    /// on, which may be an older message in the selected thread.
    @State private var contextIDs: Set<String> = []
    /// "Show All" pressed while THIS message was selected — context filtering
    /// stays off until the selection moves (a new selection is a new question).
    @State private var contextDismissedFor: String?

    // MARK: - Context scope (the point of living in the inspector)

    /// The message the main window has open: a focused sub-message wins, else
    /// the selected thread row. nil = no selection → the full stream.
    private var contextTarget: String? {
        selection.focusedMessageID ?? selection.selectedMessageID
    }

    private var contextActive: Bool {
        guard let target = contextTarget else { return false }
        return target != contextDismissedFor
    }

    /// Equatable token for the `.task(id:)` that reloads the thread scope.
    private var contextKey: String {
        "\(selection.focusedMessageID ?? "")|\(selection.selectedMessageID ?? "")"
    }

    // MARK: - Filtering

    private var filter: WorkflowActivityTrace.Filter {
        .init(workflowID: filterWorkflowID, problemsOnly: problemsOnly, query: query)
    }

    private var filtered: [WorkflowActivityLog.Entry] {
        let base = log.entries.filter {
            WorkflowActivityTrace.matches($0, filter: filter, haystack: haystack[$0.id] ?? "")
        }
        guard contextActive else { return base }
        return base.filter { contextIDs.contains($0.messageID) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !log.entries.isEmpty {
                AssistantSearchBar(text: $search, prompt: "Search workflow activity")
                filterRow
                if contextActive { contextBanner }
                Divider()
            }
            listContent.frame(maxWidth: .infinity, maxHeight: .infinity)
            if !log.entries.isEmpty {
                Divider()
                footer
            }
        }
        .onAppear { rebuildHaystackIfNeeded() }
        // New firings while the panel is open: refresh the search index (cheap,
        // ≤ entryLimit rows) so they're findable immediately.
        .onChange(of: log.revision) { rebuildHaystackIfNeeded() }
        // Debounce: filter (and reload the table) once typing settles.
        .task(id: search) {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            query = search
        }
        // Selection moved → rebuild the context scope. Seed with the selected
        // id NOW (instant filter), widen to the thread's ids when the (cheap,
        // background-lane) lookup lands. Exclusion-lifting clause so spam/
        // trash-filed thread members still count — a workflow's markSpam is
        // exactly the receipt you'd be looking for.
        .task(id: contextKey) {
            guard let target = contextTarget else { contextIDs = []; return }
            if contextDismissedFor != nil, contextDismissedFor != target { contextDismissedFor = nil }
            contextIDs = [target]
            guard selection.focusedMessageID == nil else { return }   // one message, not the thread
            let selector = "(thread:{\(NotmuchClient.idTerm(target))})"
                + " and (tag:deleted or not tag:deleted) and (tag:spam or not tag:spam)"
            let ids = (try? await state.notmuch.messageIDs(matching: selector,
                                                           lane: .background)) ?? []
            guard !Task.isCancelled else { return }
            contextIDs.formUnion(ids)
        }
    }

    // MARK: - Filter bar

    /// Compact second filter line under the search field — panel width is
    /// tight, so it's one row: workflow picker + problems checkbox + count.
    private var filterRow: some View {
        HStack(spacing: 8) {
            Picker("", selection: $filterWorkflowID) {
                Text("All workflows").tag(UUID?.none)
                ForEach(WorkflowActivityTrace.workflowChoices(log.entries), id: \.id) { choice in
                    Text(choice.name).tag(UUID?.some(choice.id))
                }
            }
            .labelsHidden().controlSize(.small)
            .frame(maxWidth: 170, alignment: .leading)
            Toggle("Problems only", isOn: $problemsOnly)
                .toggleStyle(.checkbox).font(.caption).controlSize(.small)
                .help("Only receipts with a failed action or a skip (budget spent, gate closed, user-marked not spam).")
            Spacer()
            Text("\(filtered.count)").font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    /// The context strip: says the list is scoped to the open message and
    /// offers the obvious escape. Accent-tinted so the scoping is impossible
    /// to miss (a filtered list that doesn't say so reads as missing data).
    private var contextBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "scope").font(.caption).foregroundStyle(Theme.accent)
            Text("Activity for the selected message")
                .font(.caption).foregroundStyle(Theme.accent)
                .lineLimit(1)
            Spacer()
            TextPillButton(title: "Show All", tint: Theme.accent) {
                contextDismissedFor = contextTarget
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(Theme.accent.opacity(0.08))
    }

    // MARK: - The receipt list

    @ViewBuilder private var listContent: some View {
        if log.entries.isEmpty {
            ContentUnavailableView {
                Label("No workflow activity yet", systemImage: "arrow.trianglehead.branch")
            } description: {
                Text("Every time a workflow acts on a message, the receipt lands here — which workflow, which message, what it did, and what failed or skipped.")
            }
        } else if filtered.isEmpty, contextActive, filter.query.isEmpty,
                  !problemsOnly, filterWorkflowID == nil {
            // The context scope itself came up empty — say so honestly, and
            // offer the whole stream.
            ContentUnavailableView {
                Label("No workflow has touched this message", systemImage: "scope")
            } description: {
                Text("None of your workflows have acted on the selected message.")
            } actions: {
                Button("Show All Activity") { contextDismissedFor = contextTarget }
            }
        } else if filtered.isEmpty {
            ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                description: Text("No receipts match the current filter."))
        } else {
            // Fixed row height (the 0.0.37 rule: tables never measure rows) —
            // same NSTableView engine as the assistant activity list. Filter
            // state folds into `version`; the list is capped at
            // WorkflowActivityLog.entryLimit rows, so reloads are cheap.
            NativeList(items: filtered,
                       version: log.revision &+ query.hashValue &+ (problemsOnly ? 1 : 0)
                           &+ (filterWorkflowID?.hashValue ?? 0)
                           &+ (contextActive ? contextIDs.hashValue : 0),
                       rowHeight: 64) { entry in
                WorkflowTraceRow(entry: entry)
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("Vireo keeps the last \(WorkflowActivityLog.entryLimit) workflow operations.")
                .font(.caption2).foregroundStyle(.tertiary)
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func rebuildHaystackIfNeeded() {
        guard haystackRevision != log.revision else { return }
        var out: [UUID: String] = [:]
        out.reserveCapacity(log.entries.count)
        for entry in log.entries { out[entry.id] = WorkflowActivityTrace.haystack(entry) }
        haystack = out
        haystackRevision = log.revision
    }
}

/// One receipt row: workflow name + origin badge + problem marker + relative
/// time, the message (from — subject), and the compact taken/outcome summary.
/// Full-row hit target, hover background, hand cursor (Rule #0), hand-drawn
/// edge-to-edge like the assistant activity rows (NativeList rows own their
/// clicks). Clicking opens the FULL receipt in a popover — the panel's idiom
/// for row detail (the assistant list's raw-response popover).
private struct WorkflowTraceRow: View {
    let entry: WorkflowActivityLog.Entry

    @State private var hovering = false
    @State private var pushedCursor = false
    @State private var showingReceipt = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(entry.workflowName.isEmpty ? "(unnamed workflow)" : entry.workflowName)
                    .font(.callout)
                    .lineLimit(1).truncationMode(.tail)
                if entry.isBatchRun {
                    Text(entry.origin)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        .foregroundStyle(.secondary)
                }
                if WorkflowActivityTrace.hasProblems(entry) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2).foregroundStyle(.orange)
                }
                Spacer()
                Text(ThreadSummary.relativeString(for: entry.date))
                    .font(.caption).foregroundStyle(.tertiary)
            }
            Text(messageLine)
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.tail)
            Text(WorkflowActivityTrace.summaryLine(entry))
                .font(.caption).foregroundStyle(Theme.accent)
                .lineLimit(1).truncationMode(.tail)
        }
        .padding(.vertical, 7).padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(hovering ? Color.secondary.opacity(0.10) : Color.clear)
        .onTapGesture { showingReceipt = true }
        .onHover { inside in
            hovering = inside
            if inside { if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true } }
            else if pushedCursor { NSCursor.pop(); pushedCursor = false }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
        .popover(isPresented: $showingReceipt) { WorkflowReceiptView(entry: entry) }
    }

    private var messageLine: String {
        let subject = entry.subject.isEmpty ? "(no subject)" : MIMEHeader.decode(entry.subject)
        let from = MIMEHeader.decode(entry.from)
        return from.isEmpty ? subject : "\(from) — \(subject)"
    }
}

/// The full receipt, verbatim: every action line, every failure, run id,
/// origin, absolute timestamp, message identity — plus "Open Message" when the
/// message still resolves in the store (checked async on open, so the button
/// never dangles on since-deleted mail).
private struct WorkflowReceiptView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    let entry: WorkflowActivityLog.Entry

    /// nil while the (async) existence lookup runs.
    @State private var messageExists: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(entry.workflowName.isEmpty ? "(unnamed workflow)" : entry.workflowName)
                    .font(.subheadline.weight(.semibold))
                Text(entry.origin)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text(Self.when.string(from: entry.date))
                .font(.caption).foregroundStyle(.secondary)

            Divider()

            if entry.subject.isEmpty && entry.from.isEmpty {
                // Late-failure receipts (webhook retries) carry only the id.
                Text("No message snapshot on this receipt.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(entry.subject.isEmpty ? "(no subject)" : MIMEHeader.decode(entry.subject))
                    .font(.callout).textSelection(.enabled)
                Text(MIMEHeader.decode(entry.from))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }

            // Every receipt line verbatim — including skip receipts ("markSpam:
            // skipped — user marked not spam") and budget/llm lines.
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if entry.actions.isEmpty && entry.failures.isEmpty {
                        Text("No actions ran.").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(Array(entry.actions.enumerated()), id: \.offset) { _, line in
                        Label { Text(line).font(.caption).textSelection(.enabled) }
                            icon: { Image(systemName: "checkmark.circle").font(.caption).foregroundStyle(.secondary) }
                    }
                    ForEach(Array(entry.failures.enumerated()), id: \.offset) { _, line in
                        Label { Text(line).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
                            icon: { Image(systemName: "xmark.circle").font(.caption).foregroundStyle(.red) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)

            Divider()

            detailLine("Run", entry.runID?.uuidString ?? "not recorded (older receipt)")
            if !entry.messageID.isEmpty { detailLine("Message", entry.messageID) }

            if !entry.messageID.isEmpty {
                switch messageExists {
                case .some(true):
                    TextPillButton(title: "Open Message", tint: Theme.accent, filled: true) {
                        openMessage()
                    }
                case .some(false):
                    Label("This message is no longer in your mail store.",
                          systemImage: "questionmark.folder")
                        .font(.caption).foregroundStyle(.secondary)
                case nil:
                    ProgressView().controlSize(.small)
                }
            }
        }
        .padding(12)
        .frame(width: 340)
        .task {
            guard !entry.messageID.isEmpty else { return }
            let count = (try? await state.notmuch.count(
                .freeText(Self.existenceSelector(for: entry)),
                output: .messages, lane: .background)) ?? 0
            messageExists = count > 0
        }
    }

    /// Reveal in the message list. Spam-filed mail is excluded from All Mail,
    /// so a markSpam receipt reveals in Spam; everything else in All Mail
    /// (the one view that shows a message wherever a `move` filed it).
    private func openMessage() {
        dismiss()
        state.revealMessage(entry.messageID, in: Self.markedSpam(entry) ? SidebarRoute.spam : .all)
    }

    /// Whether this receipt filed the message as spam (its `taken` line is the
    /// action's summary vocabulary).
    private static func markedSpam(_ entry: WorkflowActivityLog.Entry) -> Bool {
        entry.actions.contains(WorkflowAction.markSpam.summary)
    }

    /// Existence probe for Open Message. A spam-filed message is excluded by
    /// notmuch's defaults, so the markSpam case lifts the exclusions (the View
    /// Raw Source trick); everything else uses the plain id term — a trashed
    /// message reads as gone, which is what the button should say.
    private static func existenceSelector(for entry: WorkflowActivityLog.Entry) -> String {
        markedSpam(entry) ? NotmuchClient.unexcludedSelector(forMessageID: entry.messageID)
                          : NotmuchClient.idTerm(entry.messageID)
    }

    private func detailLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
                .frame(width: 50, alignment: .leading)
            Text(value)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(2)
        }
    }

    /// Absolute timestamp for the receipt — the receipt is an audit record,
    /// so the detail shows the real clock, not "2 hours ago".
    private static let when: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .medium
        return f
    }()
}
