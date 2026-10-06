import XCTest
@testable import Vireo

/// The reply bump must reach every inbox view, and a row whose date moves must
/// move. Field case 2026-10-02 ("Hello and question"): the maintainer's real
/// sidebar selection is `gfolder:Inbox:All Accounts`, whose query is a union of
/// `folder:"<acct>/INBOX"` terms — no `tag:inbox` — so the old string guard in
/// `refreshSentDates` emptied the sent-date map and the replied-to thread stayed
/// at its September 25 position after two replies on October 2.
@MainActor
final class ReplyBumpTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_790_958_042)   // 2026-10-02 11:20 CDT
    private let sep25 = Date(timeIntervalSince1970: 1_790_365_600)  // 2026-09-25 14:46 CDT

    private static func account(_ maildir: String) -> Account {
        Account(displayName: maildir, address: "\(maildir)@x.com", username: maildir,
                server: "S", maildir: maildir, keychainService: "k")
    }

    /// A QueryBuilder wired the way AppState wires it, over two accounts whose
    /// scanned folders are INBOX / Sent / Spam — no real config, no FolderStore.
    private func builder(selection: String, search: String = "") -> QueryBuilder {
        let accounts = [Self.account("matt_mattblum_com"), Self.account("remodel_mattblum_com")]
        let folders: [String: [MailFolder]] = Dictionary(uniqueKeysWithValues: accounts.map { a in
            (a.id, ["INBOX", "Sent", "Spam", "INBOX/Receipts"].map {
                MailFolder.classify(accountMaildir: a.maildir, relativePath: $0)
            })
        })
        let all = MailGroup(name: AppState.allAccountsName, accounts: accounts.map(\.id))
        return QueryBuilder(
            accounts: accounts, savedSearches: [], nestGroups: [],
            sidebarSelection: SidebarRoute(rawString: selection), activeSavedSearch: nil,
            searchTerms: search, listFilterTerms: [], reminderMessageIDs: [],
            resolveGroup: { $0 == AppState.allAccountsName ? all : nil },
            folders: { folders[$0] ?? [] },
            junkPaths: { accounts.map { "\($0.maildir)/Spam" } },
            trashPaths: { [] },
            sentPaths: { accounts.map { "\($0.maildir)/Sent" } })
    }

    private func thread(_ id: String, _ date: Date, unread: Bool = false) -> ThreadSummary {
        ThreadSummary(threadID: id, topMessageID: "\(id)@m", authors: "A", subject: id,
                      date: date, dateRelative: "orig", tags: unread ? ["inbox", "unread"] : ["inbox"],
                      matched: 1, total: 2)
    }

    // MARK: - Which views bump

    func testAllAccountsInboxQualifies() {
        // The field case: the folder-union inbox never says `tag:inbox`.
        let q = builder(selection: "gfolder:Inbox:All Accounts").effectiveQuery.string
        XCTAssertFalse(q.contains("tag:inbox"), "precondition: folder-based inbox query, got \(q)")
        XCTAssertTrue(ReplyBump.applies(toQuery: q), "All Accounts ▸ Inbox must reply-bump: \(q)")
    }

    func testAllAccountsInboxSearchQualifies() {
        let q = builder(selection: "gfolder:Inbox:All Accounts", search: "from:ethan").effectiveQuery.string
        XCTAssertTrue(ReplyBump.applies(toQuery: q), q)
    }

    func testAccountInboxFolderQualifies() {
        let q = builder(selection: "folder:matt_mattblum_com/INBOX").effectiveQuery.string
        XCTAssertTrue(ReplyBump.applies(toQuery: q), q)
    }

    func testTagInboxStillQualifies() {
        XCTAssertTrue(ReplyBump.applies(toQuery: builder(selection: "inbox").effectiveQuery.string))
    }

    func testNonInboxViewsDoNot() {
        for sel in ["folder:matt_mattblum_com/Sent", "folder:matt_mattblum_com/INBOX/Receipts",
                    "gfolder:Sent:All Accounts", "group:All Accounts", "all", "flagged"] {
            let q = builder(selection: sel).effectiveQuery.string
            XCTAssertFalse(ReplyBump.applies(toQuery: q), "\(sel) → \(q)")
        }
    }

    // MARK: - The bump itself

    func testReplyLiftsThreadToSentDate() {
        let reply = now.addingTimeInterval(-3 * 3600)
        let b = ReplyBump.bumped(thread("2571c", sep25), sentDates: ["2571c": reply],
                                 wakeDates: [:], now: now)
        XCTAssertEqual(b.date, reply)
        XCTAssertNotEqual(b.dateRelative, "orig")
    }

    func testOlderReplyNeverMovesThreadEarlier() {
        let b = ReplyBump.bumped(thread("t", now), sentDates: ["t": sep25], wakeDates: [:], now: now)
        XCTAssertEqual(b.date, now)
    }

    // MARK: - A row whose date moved must move (splice / reconcile)

    func testReplacingARowWhoseDateMovedResorts() {
        let rows = [thread("a", now.addingTimeInterval(-60)),
                    thread("b", now.addingTimeInterval(-3600)),
                    thread("c", sep25)]
        let lifted = thread("c", now)
        let out = ReplyBump.replacing(rows, at: 2, with: lifted, newestFirst: true)
        XCTAssertEqual(out.map(\.threadID), ["c", "a", "b"])
        let oldestFirst = ReplyBump.replacing(ReplyBump.sorted(rows, newestFirst: false),
                                              at: 0, with: lifted, newestFirst: false)
        XCTAssertEqual(oldestFirst.map(\.threadID), ["b", "a", "c"])
    }

    func testReplacingWithSameDateKeepsOrder() {
        let rows = [thread("a", now), thread("b", now.addingTimeInterval(-60)), thread("c", sep25)]
        let flagged = ThreadSummary(threadID: "b", topMessageID: "b@m", authors: "A", subject: "b",
                                    date: rows[1].date, dateRelative: "orig",
                                    tags: ["inbox", "flagged"], matched: 1, total: 2)
        let out = ReplyBump.replacing(rows, at: 1, with: flagged, newestFirst: true)
        XCTAssertEqual(out.map(\.threadID), ["a", "b", "c"])
        XCTAssertTrue(out[1].isFlagged)
    }
}
