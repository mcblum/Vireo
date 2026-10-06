import Foundation
@testable import Vireo

/// An in-memory `NotmuchIndexing` (GitLab #28): messages + tags held in a
/// dictionary, queries answered by `FakeNotmuchQuery`, every call recorded
/// with its LANE so a test can assert the ARCHITECTURE.md lane rule
/// ("no gesture → `.background`") as well as the answer.
///
/// Two ways to answer:
/// - **Evaluated** (default): seed `Message`s, and each call runs the real
///   query string — including `NotmuchClient.excluding(...)`'s wrapping and
///   the config-level `deleted`/`spam` exclusion the CLI applies to
///   `files`/`messageIDs`/`show` — against them.
/// - **Stubbed**: `stubThreadIDs` / `stubCount` / `stubAddresses` … return a
///   canned answer for an exact query string, skipping evaluation. The perf
///   suite uses these at 90k-message scale so it measures the ENGINE, not
///   this fake's linear scan.
///
/// Semantics the fake reproduces (and the ones it doesn't) are stated per
/// method; when an engine test needs real Xapian behaviour (stemming,
/// probabilistic `from:` terms, lastmod), it belongs in a tier-2 test against
/// the real binary instead.
actor FakeNotmuchIndex: NotmuchIndexing {

    struct Message: Equatable {
        var id: String
        var threadID: String
        var from: EmailAddress
        var to: [EmailAddress] = []
        var cc: [EmailAddress] = []
        var subject: String = ""
        var date: Date
        var tags: Set<String> = []
        /// notmuch `folder:` paths (account-qualified, no cur/new) — one per file.
        var folders: [String] = []
        /// Absolute file paths, parallel to `folders` when both are set.
        var files: [String] = []
        var body: String = ""
        var isHTML: Bool = false
    }

    struct Call: Equatable, CustomStringConvertible {
        let method: String
        let query: String
        let lane: NotmuchClient.Lane
        var description: String { "\(method)[\(lane)] \(query)" }
    }

    private(set) var messages: [String: Message] = [:]
    private(set) var calls: [Call] = []

    private var threadIDStubs: [String: [String]] = [:]
    private var countStubs: [String: Int] = [:]
    private var addressStubs: [String: [EmailAddress]] = [:]
    private var recipientCountStubs: [String: [String: Int]] = [:]
    private var searchStubs: [String: [ThreadSummary]] = [:]
    private var firstFileStubs: [String: String] = [:]

    init(_ seed: [Message] = []) {
        for m in seed { messages[m.id] = m }
    }

    // MARK: - Seeding

    func add(_ seed: [Message]) { for m in seed { messages[m.id] = m } }
    func tags(of id: String) -> Set<String> { messages[id]?.tags ?? [] }
    func resetCalls() { calls = [] }

    /// Canned answers, keyed by the EXACT query string the engine passes
    /// (for `count`/`search`/`addresses`, the base query's `.string`, before
    /// exclusions are added).
    func stubThreadIDs(_ selector: String, _ ids: [String]) { threadIDStubs[selector] = ids }
    func stubCount(_ query: String, _ n: Int) { countStubs[query] = n }
    func stubAddresses(_ query: String, _ a: [EmailAddress]) { addressStubs[query] = a }
    func stubRecipientCounts(_ query: String, _ c: [String: Int]) { recipientCountStubs[query] = c }
    func stubSearch(_ query: String, _ rows: [ThreadSummary]) { searchStubs[query] = rows }
    /// One file per id for `firstFiles`, bypassing message seeding.
    func stubFirstFiles(_ pairs: [String: String]) { firstFileStubs.merge(pairs) { _, new in new } }

    /// Lanes used by every recorded call of `method` (or all calls when nil).
    func lanes(of method: String? = nil) -> Set<NotmuchClient.Lane> {
        Set(calls.filter { method == nil || $0.method == method }.map(\.lane))
    }

    // MARK: - NotmuchIndexing

    /// Threads grouped from matched messages: `date` = newest MATCHED message
    /// (notmuch's thread timestamp), `topMessageID` = that message, `tags` =
    /// union over the whole thread, `total` = every message in the thread.
    func search(_ query: NotmuchQuery, limit: Int?, offset: Int?,
                sort: NotmuchClient.SearchSort, includeSnoozed: Bool,
                lane: NotmuchClient.Lane) async throws -> [ThreadSummary] {
        record("search", query.string, lane)
        if let stub = searchStubs[query.string] { return page(stub, limit: limit, offset: offset) }
        let matched = try evaluate(NotmuchClient.excluding(query, includeSnoozed: includeSnoozed))
        var rows = Dictionary(grouping: matched, by: \.threadID).map { tid, msgs in
            summary(threadID: tid, matched: msgs)
        }
        rows.sort { sort == .newestFirst ? $0.date > $1.date : $0.date < $1.date }
        return page(rows, limit: limit, offset: offset)
    }

    func count(_ query: NotmuchQuery, output: NotmuchClient.CountOutput,
               includeSnoozed: Bool, lane: NotmuchClient.Lane) async throws -> Int {
        record("count", query.string, lane)
        if let stub = countStubs[query.string] { return stub }
        let matched = try evaluate(NotmuchClient.excluding(query, includeSnoozed: includeSnoozed))
        return output == .threads ? Set(matched.map(\.threadID)).count : matched.count
    }

    /// No exclusions, as the CLI's `notmuch tag` applies none.
    func tag(add: [String], remove: [String], matching query: String,
             lane: NotmuchClient.Lane) async throws {
        record("tag", "+\(add.joined(separator: ",")) -\(remove.joined(separator: ",")) \(query)", lane)
        guard !add.isEmpty || !remove.isEmpty else { return }
        for m in try evaluate(query) {
            messages[m.id]?.tags.formUnion(add)
            messages[m.id]?.tags.subtract(remove)
        }
    }

    /// Distinct name/address pairings, senders then recipients, newest mail first.
    func addresses(_ query: NotmuchQuery, lane: NotmuchClient.Lane) async throws -> [EmailAddress] {
        record("addresses", query.string, lane)
        if let stub = addressStubs[query.string] { return stub }
        var seen = Set<EmailAddress>()
        var out: [EmailAddress] = []
        for m in try evaluate(query.string, configExcludes: true).sorted(by: { $0.date > $1.date }) {
            for a in [m.from] + m.to + m.cc where seen.insert(a).inserted { out.append(a) }
        }
        return out
    }

    func recipients(of query: NotmuchQuery, lane: NotmuchClient.Lane) async throws -> [EmailAddress] {
        record("recipients", query.string, lane)
        guard !query.string.isEmpty else { return [] }
        var seen = Set<EmailAddress>()
        return try evaluate(query.string, configExcludes: true)
            .flatMap { $0.to + $0.cc }
            .filter { seen.insert($0).inserted }
    }

    func recipientCounts(of query: NotmuchQuery, lane: NotmuchClient.Lane) async throws -> [String: Int] {
        record("recipientCounts", query.string, lane)
        guard !query.string.isEmpty else { return [:] }
        if let stub = recipientCountStubs[query.string] { return stub }
        var out: [String: Int] = [:]
        for m in try evaluate(query.string, configExcludes: true) {
            for a in Set((m.to + m.cc).map { $0.address.lowercased() }) { out[a, default: 0] += 1 }
        }
        return out
    }

    /// `--exclude=false`: no exclusions at all.
    func threadIDs(matching selector: String, lane: NotmuchClient.Lane) async throws -> [String] {
        record("threadIDs", selector, lane)
        if let stub = threadIDStubs[selector] { return stub }
        var seen = Set<String>()
        return try evaluate(selector).sorted { $0.date > $1.date }
            .map(\.threadID).filter { seen.insert($0).inserted }
    }

    func messageIDs(matching selector: String, limit: Int?, lane: NotmuchClient.Lane) async throws -> [String] {
        record("messageIDs", selector, lane)
        let ids = try evaluate(selector, configExcludes: true).sorted { $0.date > $1.date }.map(\.id)
        return limit.map { Array(ids.prefix($0)) } ?? ids
    }

    func files(matching selector: String, limit: Int?, lane: NotmuchClient.Lane) async throws -> [String] {
        record("files", selector, lane)
        let msgs = try evaluate(selector, configExcludes: true).sorted { $0.date > $1.date }
        let capped = limit.map { Array(msgs.prefix($0)) } ?? msgs
        return capped.flatMap(\.files)
    }

    func firstFiles(forMessageIDs ids: [String], lane: NotmuchClient.Lane) async throws -> [(id: String, file: String)] {
        record("firstFiles", "\(ids.count) id(s)", lane)
        return ids.compactMap { id in
            if let stub = firstFileStubs[id] { return (id: id, file: stub) }
            guard let m = messages[id], !Self.configExcluded(m, query: ""), let file = m.files.first else { return nil }
            return (id: id, file: file)
        }
    }

    func show(messageID: String, lane: NotmuchClient.Lane) async throws -> ParsedMessage {
        record("show", messageID, lane)
        guard let m = messages[messageID], !Self.configExcluded(m, query: "") else {
            throw NotmuchClient.ShowError.noMessage
        }
        return Self.parsed(m)
    }

    func showThread(messageID: String, lane: NotmuchClient.Lane) async throws -> [ParsedMessage] {
        record("showThread", messageID, lane)
        guard let top = messages[messageID] else { return [] }
        return messages.values.filter { $0.threadID == top.threadID }
            .sorted { $0.date < $1.date }
            .map(Self.parsed)
    }

    // MARK: - Internals

    private func record(_ method: String, _ query: String, _ lane: NotmuchClient.Lane) {
        calls.append(Call(method: method, query: query, lane: lane))
    }

    /// The CLI applies `search.exclude_tags` (deleted, spam) unless the query
    /// names the tag — `files`/`messageIDs`/`show`/`address` all inherit it.
    private static func configExcluded(_ m: Message, query: String) -> Bool {
        (m.tags.contains("deleted") && !query.contains("tag:deleted"))
            || (m.tags.contains("spam") && !query.contains("tag:spam"))
    }

    private func evaluate(_ text: String, configExcludes: Bool = false) throws -> [Message] {
        let q = try FakeNotmuchQuery.parse(text)
        var threadCache: [FakeNotmuchQuery: Set<String>] = [:]
        let all = Array(messages.values)
        func threads(_ sub: FakeNotmuchQuery) -> Set<String> {
            if let hit = threadCache[sub] { return hit }
            let ids = Set(all.filter { sub.matches($0, threadsMatching: threads) }.map(\.threadID))
            threadCache[sub] = ids
            return ids
        }
        return all.filter {
            q.matches($0, threadsMatching: threads) && !(configExcludes && Self.configExcluded($0, query: text))
        }
    }

    private func summary(threadID: String, matched: [Message]) -> ThreadSummary {
        let newest = matched.max { $0.date < $1.date }!
        let thread = messages.values.filter { $0.threadID == threadID }
        let authors = matched.sorted { $0.date < $1.date }.map { $0.from.name ?? $0.from.address }
        var seenAuthors = Set<String>()
        return ThreadSummary(threadID: threadID, topMessageID: newest.id,
                             authors: authors.filter { seenAuthors.insert($0).inserted }.joined(separator: ", "),
                             subject: newest.subject, date: newest.date, dateRelative: "",
                             tags: Array(thread.reduce(into: Set<String>()) { $0.formUnion($1.tags) }).sorted(),
                             matched: matched.count, total: thread.count)
    }

    private func page(_ rows: [ThreadSummary], limit: Int?, offset: Int?) -> [ThreadSummary] {
        let start = min(max(offset ?? 0, 0), rows.count)
        let rest = rows[start...]
        return Array(limit.map { rest.prefix($0) } ?? rest)
    }

    private static func parsed(_ m: Message) -> ParsedMessage {
        var p = ParsedMessage(id: m.id, from: m.from, to: m.to, cc: m.cc, subject: m.subject,
                              date: m.date, tags: m.tags.sorted(), body: m.body, isHTML: m.isHTML)
        p.filenames = m.files
        return p
    }
}
