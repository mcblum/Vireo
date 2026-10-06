import Foundation

/// The narrow slice of the notmuch index the hot engines talk to (GitLab #28).
///
/// `NotmuchClient` is a 1,000-line concrete actor wrapping the CLI. Before this
/// seam, every engine test that touched the index needed the real bundled
/// binary and a scratch maildir, and a perf test could not pin the post-sync
/// tail without building a 90k-message store. The engines below take this
/// protocol instead, so a test can hand them an in-memory index
/// (`FakeNotmuchIndex` in the test support) that answers deterministically and
/// records every call with its lane.
///
/// **Deliberately narrow.** This is the inventory of what `UnreadCounter`,
/// `FolderStore`, `FolderMembershipIndex`, `ContactStore`, `SnippetStore` and
/// the reader's thread load actually call — not a mirror of `NotmuchClient`.
/// Add a method only when a converted engine needs it.
///
/// **Every call names its lane.** No requirement has a default argument, so a
/// call through the protocol must spell `lane:` at the call site — the
/// ARCHITECTURE.md rule ("code that runs without a user gesture passes
/// `lane: .background`") stays visible where it is decided, and a fake can
/// assert lane discipline. `NotmuchClient`'s own defaulted signatures still
/// witness these requirements, so its direct callers are unchanged.
///
/// Not a repository layer (internal/ARCHITECTURE-REVIEW-2026-10.md §2.8): a
/// seam over the one data source, with the lane left exposed.
protocol NotmuchIndexing: Actor {
    /// `notmuch search` → thread summaries, with the standard exclusions
    /// (`NotmuchClient.excluding`) applied.
    func search(_ query: NotmuchQuery, limit: Int?, offset: Int?,
                sort: NotmuchClient.SearchSort, includeSnoozed: Bool,
                lane: NotmuchClient.Lane) async throws -> [ThreadSummary]

    /// `notmuch count` with the standard exclusions applied.
    func count(_ query: NotmuchQuery, output: NotmuchClient.CountOutput,
               includeSnoozed: Bool, lane: NotmuchClient.Lane) async throws -> Int

    /// The one write path: `notmuch tag +a -r -- <query>`.
    func tag(add: [String], remove: [String], matching query: String,
             lane: NotmuchClient.Lane) async throws

    /// `notmuch address` (senders + recipients) — the contact harvest.
    func addresses(_ query: NotmuchQuery, lane: NotmuchClient.Lane) async throws -> [EmailAddress]

    /// Recipients of mail matching `query`; an EMPTY query returns [] (never "*").
    func recipients(of query: NotmuchQuery, lane: NotmuchClient.Lane) async throws -> [EmailAddress]

    /// Per-recipient message counts, keyed by lowercased address; empty query → [:].
    func recipientCounts(of query: NotmuchQuery, lane: NotmuchClient.Lane) async throws -> [String: Int]

    /// Thread ids matching a selector, exclusions LIFTED (`--exclude=false`).
    func threadIDs(matching selector: String, lane: NotmuchClient.Lane) async throws -> [String]

    /// Canonical message-ids matching a selector, newest first.
    func messageIDs(matching selector: String, limit: Int?, lane: NotmuchClient.Lane) async throws -> [String]

    /// Maildir file paths for messages matching a selector.
    func files(matching selector: String, limit: Int?, lane: NotmuchClient.Lane) async throws -> [String]

    /// One backing file per message, keyed by canonical id.
    func firstFiles(forMessageIDs ids: [String], lane: NotmuchClient.Lane) async throws -> [(id: String, file: String)]

    /// One fully parsed message (the reader's single-message open).
    func show(messageID: String, lane: NotmuchClient.Lane) async throws -> ParsedMessage

    /// The whole conversation for a message, date-sorted (the reader's thread load).
    func showThread(messageID: String, lane: NotmuchClient.Lane) async throws -> [ParsedMessage]
}

extension NotmuchClient: NotmuchIndexing {}
