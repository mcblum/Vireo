import XCTest
@testable import Vireo

/// The fake index is only useful if it answers the way notmuch does on the
/// query shapes the engines emit. These pin that subset — the exclusion
/// wrapping, `folder:`/`path:`, `thread:{…}`, config-level excludes, tag
/// writes — and that it REFUSES what it can't evaluate instead of guessing.
final class FakeNotmuchIndexTests: XCTestCase {

    private static let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    private static func msg(_ id: String, thread: String, folder: String, tags: Set<String>,
                            from: String = "a@x.example", minutes: Double = 0) -> FakeNotmuchIndex.Message {
        .init(id: id, threadID: thread, from: EmailAddress(name: nil, address: from),
              to: [EmailAddress(name: nil, address: "me@y.example")], subject: "s-\(id)",
              date: t0.addingTimeInterval(minutes * 60), tags: tags, folders: [folder],
              files: ["/tmp/\(folder)/cur/\(id)"])
    }

    private func seeded() -> FakeNotmuchIndex {
        FakeNotmuchIndex([
            Self.msg("m1", thread: "T1", folder: "acct/INBOX", tags: ["inbox", "unread"], minutes: 1),
            Self.msg("m2", thread: "T1", folder: "acct/INBOX", tags: ["inbox"], minutes: 2),
            Self.msg("m3", thread: "T2", folder: "acct/Receipts", tags: ["unread"], minutes: 3),
            Self.msg("m4", thread: "T3", folder: "acct/Trash", tags: ["deleted", "unread"], minutes: 4),
            Self.msg("m5", thread: "T4", folder: "acct/INBOX", tags: ["inbox", "unread", "snoozed"], minutes: 5),
            Self.msg("m6", thread: "T5", folder: "other/INBOX", tags: ["inbox", "spam"], minutes: 6),
        ])
    }

    func test_count_appliesTheStandardExclusions() async throws {
        let index = seeded()
        let unread = try await index.count(.tag("unread"), output: .messages, includeSnoozed: false,
                                           lane: .background)
        XCTAssertEqual(unread, 2, "deleted and snoozed mail are excluded, as excluding() wraps it")
        let withSnoozed = try await index.count(.tag("unread"), output: .messages, includeSnoozed: true,
                                                lane: .background)
        XCTAssertEqual(withSnoozed, 3)
        let trash = try await index.count(.folderContents("acct/Trash"), output: .threads,
                                          includeSnoozed: false, lane: .background)
        XCTAssertEqual(trash, 1, "naming tag:deleted opts the folder view into it")
    }

    func test_search_groupsThreads_newestMatchedFirst() async throws {
        let rows = try await seeded().search(.inbox, limit: nil, offset: nil, sort: .newestFirst,
                                             includeSnoozed: false, lane: .interactive)
        XCTAssertEqual(rows.map(\.threadID), ["T1"], "spam (T5) and snoozed (T4) stay out of the inbox")
        XCTAssertEqual(rows.first?.topMessageID, "m2")
        XCTAssertEqual(rows.first?.matched, 2)
        XCTAssertEqual(rows.first?.total, 2)
        XCTAssertEqual(rows.first?.isUnread, true, "thread tags are the union over its messages")
    }

    func test_threadIDs_liftExclusions_andPathIsRecursive() async throws {
        let index = seeded()
        let acct = try await index.threadIDs(matching: "path:acct/**", lane: .background)
        XCTAssertEqual(Set(acct), ["T1", "T2", "T3", "T4"], "--exclude=false keeps trash")
        let label = try await index.threadIDs(matching: "folder:\"acct/Receipts\"", lane: .background)
        XCTAssertEqual(label, ["T2"])
    }

    func test_files_honourConfigExcludes_unlessTheQueryNamesTheTag() async throws {
        let index = seeded()
        let plain = try await index.files(matching: NotmuchClient.idTerm("m4"), limit: nil, lane: .interactive)
        XCTAssertTrue(plain.isEmpty, "a bare id: term is filtered for deleted mail, like the CLI")
        let lifted = try await index.files(matching: NotmuchClient.unexcludedSelector(forMessageID: "m4"),
                                           limit: nil, lane: .interactive)
        XCTAssertEqual(lifted, ["/tmp/acct/Trash/cur/m4"])
    }

    func test_tag_writesThroughThreadSubquery_andRecordsTheLane() async throws {
        let index = seeded()
        try await index.tag(add: [], remove: ["unread"], matching: "thread:{\(NotmuchClient.idTerm("m2"))}",
                            lane: .interactive)
        let m1 = await index.tags(of: "m1")
        XCTAssertFalse(m1.contains("unread"), "thread:{id:…} reaches every message in the thread")
        let lanes = await index.lanes(of: "tag")
        XCTAssertEqual(lanes, [.interactive])
    }

    func test_unsupportedQuery_throwsRatherThanGuessing() async {
        do {
            _ = try await seeded().threadIDs(matching: "lastmod:1..2", lane: .background)
            XCTFail("an unevaluable query must throw")
        } catch {
            XCTAssertTrue("\(error)".contains("lastmod"))
        }
    }

    func test_stubs_shortCircuitEvaluation() async throws {
        let index = FakeNotmuchIndex()
        await index.stubThreadIDs("path:big/**", ["x", "y"])
        let ids = try await index.threadIDs(matching: "path:big/**", lane: .background)
        XCTAssertEqual(ids, ["x", "y"])
    }
}
