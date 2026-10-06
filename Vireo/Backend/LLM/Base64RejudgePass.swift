import Foundation

/// One-time re-judge of spam votes cast on an undecoded base64 body (issue #3).
/// Before 0.0.86, `extract()` split off the headers that declared a single-part
/// message's base64 encoding, so the model saw base64 noise and judged on
/// From/Subject alone. Micro Center's "Order Received – Await Final Pickup
/// Confirmation" was voted spam ("Mismatch; the sender domain … does not
/// match") and still wears `llm-spam`. `LLMClassifier.singlePartBody` fixed
/// NEW reviews only.
///
/// WHICH messages: stored spam votes the MODEL cast (never the user's, never a
/// sender rule replaying) on a message that is non-multipart with
/// `Content-Transfer-Encoding: base64`. Detection reads the message headers,
/// not the LLM call log: the log is an unindexed, never-cleared JSONL file whose
/// request text would have to be pattern-matched for "looks like base64", while
/// the headers state the condition exactly. There is no install-date record to
/// split "before 0.0.86" from "after", so every such vote is re-judged once —
/// the population is small (single-part base64 AND a model spam vote), and a
/// vote cast since 0.0.86 already saw the decoded body, so re-judging it costs
/// one call and returns the same answer.
///
/// Only spam votes, by design: a false spam is the harm the issue reports, and
/// re-judging old ham could flip a long-settled message to spam.
///
/// WHAT changes: only a HAM re-verdict, which lands through the classifier's
/// normal path — the activity entry is replaced (pill, reason, summary) and
/// `onVerdict` makes the one background-lane L1 tag write that swaps
/// `llm-spam` for `llm-ham`. A spam re-verdict, an abstain, or an error keeps
/// the original entry (its resolved/dismissed state included). Nothing is filed
/// or moved. Mail in Spam or Trash is out of reach on purpose (notmuch's
/// excludes hide it): a full-auto filing is a mailbox move only the user undoes.
///
/// Runs on the background lane, paged, once per install (`versionKey` in
/// `AppDefaults.store`, stamped only on completion — a quit or an unreachable
/// model mid-pass leaves it to re-run).
@MainActor
struct Base64RejudgePass {
    static let version = 1
    static let versionKey = "base64RejudgePassVersion"
    static let defaultPageSize = 500
    /// Header bytes read per message — headers only, never the body.
    private static let headerReadLimit = 16 * 1024

    let notmuch: NotmuchClient
    let log: LLMActivityLog
    var pageSize = Base64RejudgePass.defaultPageSize

    static var isDone: Bool { AppDefaults.store.integer(forKey: versionKey) >= version }

    struct Result: Equatable { var rejudged = 0; var cleared = 0 }

    /// A spam vote the model cast — the only kind this pass may revisit.
    nonisolated static func isModelSpamVote(_ entry: LLMActivity) -> Bool {
        entry.verdict == "spam" && entry.userDecided != true && entry.model != "sender-rule"
    }

    nonisolated static func candidateIDs(_ byMessage: [String: LLMActivity]) -> [String] {
        byMessage.compactMap { isModelSpamVote($0.value) ? $0.key : nil }.sorted()
    }

    /// Whether a message file is single-part with a whole-body base64 encoding.
    nonisolated static func isSinglePartBase64(file: String) -> Bool {
        guard let head = MaildirMessage.headData(atPath: file, limit: headerReadLimit),
              let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1)
        else { return false }
        let unfolded = text.replacingOccurrences(of: "\r\n", with: "\n")
        let headers = unfolded.range(of: "\n\n").map { String(unfolded[..<$0.lowerBound]) } ?? unfolded
        return LLMClassifier.isSinglePartBase64(headers: headers)
    }

    /// Re-judge every affected message once. `classifier` is the assistant's
    /// standard one (its `onVerdict` is the verdict-tag write); `skipSender`
    /// leaves mail from a sender the user has ruled on alone; `isReachable` is
    /// asked when a call yields no verdict. Returns nil when the pass didn't
    /// run to completion (already done, notmuch failed, model went away).
    func runIfNeeded(classifier: LLMClassifier,
                     skipSender: (String) -> Bool,
                     isReachable: () async -> Bool) async -> Result? {
        guard !Self.isDone else { return nil }
        await log.ready()
        guard let affected = await affectedMessages() else {
            DebugLog.log("assistant: base64 re-judge stopped — notmuch lookup failed; retrying later")
            return nil
        }
        var result = Result()
        log.enqueue(affected.map(\.id))
        defer { log.clearQueue() }
        for (mid, file) in affected {
            guard let before = log.byMessage[mid], Self.isModelSpamVote(before) else { continue }
            if let sender = MailSender.address(file: file), skipSender(sender) { continue }
            log.beginProcessing(mid)
            _ = await classifier.classify(file: file)
            log.endProcessing(mid)
            let after = log.byMessage[mid]?.verdict
            if after == "ham" {
                result.rejudged += 1
                result.cleared += 1
                continue
            }
            log.record(before)   // spam again, abstain or error: the original record stands
            if after == "spam" { result.rejudged += 1; continue }
            guard await isReachable() else {
                DebugLog.log("assistant: base64 re-judge halted — model unreachable; retrying later")
                return nil
            }
        }
        AppDefaults.store.set(Self.version, forKey: Self.versionKey)
        DebugLog.log("assistant: base64 re-judge v\(Self.version) — re-judged \(result.rejudged) of \(affected.count) spam vote(s) cast on a base64 body, \(result.cleared) cleared")
        return result
    }

    /// (id, file) for every model spam vote on a single-part base64 message —
    /// pages of `pageSize` ids, header reads off the main actor, a yield between
    /// pages. nil when notmuch fails.
    func affectedMessages() async -> [(id: String, file: String)]? {
        let ids = Self.candidateIDs(log.byMessage)
        let step = max(pageSize, 1)
        var affected: [(id: String, file: String)] = []
        for start in stride(from: 0, to: ids.count, by: step) {
            let page = Array(ids[start..<min(start + step, ids.count)])
            let pairs: [(id: String, file: String)]
            do {
                pairs = try await notmuch.firstFiles(forMessageIDs: page, lane: .background)
            } catch {
                return nil
            }
            affected += await Task.detached(priority: .utility) {
                pairs.filter { Self.isSinglePartBase64(file: $0.file) }
            }.value
            await Task.yield()
        }
        return affected
    }
}
