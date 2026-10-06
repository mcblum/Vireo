import Foundation

/// One-time heal of summaries STORED before 0.0.86 (issue #2). 0.0.86 stopped
/// new summaries from stating things the email doesn't say — an empty body gets
/// no summary (`hasSummarizableBody`), a format echo is rejected
/// (`summaryEchoesInstructions`), and every figure must appear in the message
/// (`grounded`) — but those checks only guard NEW work. Rows summarized earlier
/// kept their previews: a Micro Center receipt still read "$142.60 due July 28"
/// (the prompt's own worked example; the real total was $879.07), and a "Hi ,"
/// mail still read "response format in json".
///
/// The pass re-applies the same three checks to every stored summary and DROPS
/// the ones that fail. Dropping (not re-summarizing) is deliberate: it costs no
/// model calls, the row falls back to the body snippet — the message's own
/// honest preview — and summarize-on-view (the reader's 2 s dwell) and
/// summarize-on-expand refill a missing summary on the clean prompt the moment
/// the user actually looks at that message. Re-summarizing up front would spend
/// a model call per failing row on mail nobody may open again.
///
/// Runs on the background lane, in pages of `pageSize` ids with a yield between
/// pages, and exactly once per install: `versionKey` in `AppDefaults.store` is
/// stamped only when the pass completes, so a quit mid-pass re-runs it next
/// time (idempotent — a kept summary passes again, a dropped one is gone).
@MainActor
struct SummaryHealPass {
    /// Bump to re-run the heal after the checks themselves change.
    static let version = 1
    static let versionKey = "summaryHealPassVersion"
    static let defaultPageSize = 500

    let notmuch: NotmuchClient
    let log: LLMActivityLog
    var pageSize = SummaryHealPass.defaultPageSize

    static var isDone: Bool { AppDefaults.store.integer(forKey: versionKey) >= version }

    /// Why a stored summary fails — or `.keep`.
    enum Outcome: Equatable {
        case keep
        case echoesInstructions
        case nothingToSummarize
        case ungrounded
        var drops: Bool { self != .keep }
    }

    /// The three 0.0.86 checks, exactly as the live paths apply them. `msg` nil
    /// means the message file is gone: only the format-echo check, which needs
    /// no body, can still convict. `context` is the earlier-thread text the
    /// reader's conversation summary was allowed to draw on — that path may
    /// summarize a near-empty reply and may cite a figure from the thread.
    nonisolated static func check(_ summary: String, msg: LLMClassifier.Extracted?,
                                  context: String?) -> Outcome {
        if LLMClassifier.summaryEchoesInstructions(summary) { return .echoesInstructions }
        guard let msg else { return .keep }
        let hasContext = context?.isEmpty == false
        guard hasContext || LLMClassifier.hasSummarizableBody(msg.snippet) else { return .nothingToSummarize }
        return LLMClassifier.grounded(summary, in: msg, context: context) == nil ? .ungrounded : .keep
    }

    /// Run the heal if this install hasn't yet. Returns how many summaries were
    /// dropped, or nil when the pass didn't run (already done, or a notmuch
    /// failure — then it is NOT stamped and retries next time).
    @discardableResult
    func runIfNeeded() async -> Int? {
        guard !Self.isDone else { return nil }
        await log.ready()   // the durable store, not an empty-because-loading one
        let ids = log.byMessage.compactMap { $0.value.summary == nil ? nil : $0.key }.sorted()
        var dropped = 0
        for start in stride(from: 0, to: ids.count, by: max(pageSize, 1)) {
            let page = Array(ids[start..<min(start + max(pageSize, 1), ids.count)])
            guard let failing = await failingIDs(in: page) else {
                DebugLog.log("assistant: summary heal stopped — notmuch lookup failed; retrying next launch")
                return nil
            }
            log.clearSummaries(failing)
            dropped += failing.count
            await Task.yield()
        }
        AppDefaults.store.set(Self.version, forKey: Self.versionKey)
        DebugLog.log("assistant: summary heal v\(Self.version) — dropped \(dropped) of \(ids.count) stored summar\(ids.count == 1 ? "y" : "ies") that failed the 0.0.86 checks")
        return dropped
    }

    /// The ids in `page` whose stored summary fails, or nil if notmuch failed.
    private func failingIDs(in page: [String]) async -> [String]? {
        let sets: [(id: String, files: [String])]
        do {
            // Hidden (deleted/spam) mail included: a trashed row's summary is
            // just as wrong, and with excludes on it would read as file-less.
            sets = try await notmuch.fileSets(forMessageIDs: page, lane: .background, excludeHidden: false)
        } catch {
            return nil
        }
        let fileByID = Dictionary(sets.compactMap { s in s.files.first.map { (s.id, $0) } },
                                  uniquingKeysWith: { first, _ in first })
        let rows = page.compactMap { id in log.byMessage[id]?.summary.map { (id: id, summary: $0, file: fileByID[id]) } }
        // File reads off the main actor — a page is up to 500 bounded reads.
        let firstLook = await Task.detached(priority: .utility) {
            rows.map { row in
                let msg = row.file.flatMap(LLMClassifier.extract)
                return (row.id, row.summary, msg, Self.check(row.summary, msg: msg, context: nil))
            }
        }.value
        var failing: [String] = []
        for (id, summary, msg, outcome) in firstLook where outcome.drops {
            // A body-dependent failure may still pass on the thread the reader's
            // conversation summary was shown — look it up only for these few.
            if outcome != .echoesInstructions, let msg,
               let context = await LLMClassifier.threadContext(messageID: id, notmuch: notmuch),
               Self.check(summary, msg: msg, context: context) == .keep { continue }
            failing.append(id)
        }
        return failing
    }
}

extension LLMClassifier {
    /// Earlier-thread context for a message, rendered the way the prompts see it
    /// — the newest couple of OTHER messages in its thread; nil when it stands
    /// alone. Background lane: no caller runs on a user gesture (the assistant's
    /// passes, summarize-on-view, the summary heal).
    static func threadContext(messageID mid: String, notmuch: NotmuchClient) async -> String? {
        let others = "thread:{\(NotmuchClient.idTerm(mid))} and not \(NotmuchClient.idTerm(mid))"
        guard let files = try? await notmuch.files(matching: others, limit: 3, lane: .background),
              !files.isEmpty else { return nil }
        return threadContext(files: files)
    }
}
