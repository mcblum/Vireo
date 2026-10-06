import XCTest
@testable import Vireo

/// The sidebar badge counts (UnreadCounter), driven against the in-memory
/// index (#28) — no notmuch binary, no scratch store. The folder cache is
/// still real: FolderStore scans a temp maildir tree (TestBundleObserver's
/// per-test root), because the per-account INBOX resolution is part of what
/// is under test.
@MainActor
final class UnreadCounterTests: XCTestCase {

    private static let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    private let a1 = Account(displayName: "One", address: "one@x.example", username: "one@x.example",
                             server: "S", maildir: "one", keychainService: "k")
    private let a2 = Account(displayName: "Two", address: "two@x.example", username: "two@x.example",
                             server: "S", maildir: "two", keychainService: "k")
    /// Configured but never synced: no maildir on disk, so no INBOX folder.
    private let a3 = Account(displayName: "New", address: "new@x.example", username: "new@x.example",
                             server: "S", maildir: "new", keychainService: "k")

    private static func msg(_ id: String, thread: String, folder: String,
                            tags: Set<String>) -> FakeNotmuchIndex.Message {
        .init(id: id, threadID: thread, from: EmailAddress(name: nil, address: "s@z.example"),
              date: t0, tags: tags, folders: [folder])
    }

    /// FolderScanner strips the root prefix from enumerated paths, and the
    /// enumerator reports `/private/var/…` for a `/var/…` temp root — so the
    /// root must be realpath(3)'d or every folder classifies wrong (the
    /// VaultKeeperTests.setUp lesson).
    override func setUpWithError() throws {
        let root = URL(fileURLWithPath: MbsyncConfig.maildirRoot)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let real = realpath(root.path, nil) else { return }
        defer { free(real) }
        MbsyncConfig.maildirRootOverride = String(cString: real)
    }

    private func makeFolderTree(_ paths: [String]) throws {
        for path in paths {
            let cur = URL(fileURLWithPath: MbsyncConfig.maildirRoot).appendingPathComponent("\(path)/cur")
            try FileManager.default.createDirectory(at: cur, withIntermediateDirectories: true)
        }
    }

    private func folderStore(_ index: FakeNotmuchIndex) async -> FolderStore {
        let accounts = [a1, a2, a3]
        let store = FolderStore(notmuch: index, hooks: .init(
            accounts: { accounts }, mailServer: { _ in nil },
            smtpAuth: { _, _ in .login(password: "x") }, reindex: {}, bumpInboxVersion: {},
            refreshMail: {}, refreshUnreadCounts: {}, remapSelection: { _, _ in },
            publishPurge: { _, _ in }, rekeyExternalPaths: { _, _, _, _ in }))
        for account in accounts { await store.warmFolderCache(for: account) }
        return store
    }

    private func seededIndex() -> FakeNotmuchIndex {
        FakeNotmuchIndex([
            Self.msg("u1", thread: "T1", folder: "one/INBOX", tags: ["inbox", "unread"]),
            Self.msg("u2", thread: "T1", folder: "one/INBOX", tags: ["inbox", "unread"]),   // same thread
            Self.msg("u3", thread: "T2", folder: "one/INBOX", tags: ["inbox", "unread"]),
            Self.msg("r1", thread: "T3", folder: "one/INBOX", tags: ["inbox"]),
            Self.msg("u4", thread: "T4", folder: "two/INBOX", tags: ["inbox", "unread"]),
            Self.msg("d1", thread: "T5", folder: "two/INBOX", tags: ["inbox", "unread", "deleted"]),
            Self.msg("z1", thread: "T6", folder: "two/INBOX", tags: ["inbox", "unread", "snoozed"]),
            Self.msg("l1", thread: "T7", folder: "two/Receipts", tags: ["unread"]),
        ])
    }

    private func counter(_ index: FakeNotmuchIndex, folders: FolderStore,
                         nests: [SavedSearch] = []) -> (UnreadCounter, UnreadCounter.Scope) {
        let scope = UnreadCounter.Scope(
            groups: [MailGroup(name: "All Accounts", accounts: [a1.id, a2.id, a3.id])],
            accounts: [a1, a2, a3], nests: nests)
        let counter = UnreadCounter(notmuch: index, folders: folders,
                                    hooks: .init(scope: { scope }, allMailScope: { _ in nil }))
        return (counter, scope)
    }

    func test_recount_countsUnreadThreadsPerInbox_withExclusions() async throws {
        try makeFolderTree(["one/INBOX", "two/INBOX", "two/Receipts"])
        let index = seededIndex()
        let (counter, scope) = counter(index, folders: await folderStore(index))

        await counter.recount(scope)

        XCTAssertEqual(counter.accountUnread[a1.id], 2, "threads, not messages: T1's two unread are one row")
        XCTAssertEqual(counter.accountUnread[a2.id], 1, "deleted and snoozed mail never badge an inbox")
        XCTAssertEqual(counter.groupUnread["All Accounts"], 3)
        XCTAssertEqual(counter.snoozedCount, 1)
    }

    func test_accountWithNoInboxFolder_isZero_neverTheGlobalInboxTag() async throws {
        try makeFolderTree(["one/INBOX", "two/INBOX"])
        let index = seededIndex()
        let (counter, scope) = counter(index, folders: await folderStore(index))

        await counter.recount(scope)

        XCTAssertEqual(counter.accountUnread[a3.id], 0)
        let calls = await index.calls
        XCTAssertFalse(calls.contains { $0.query == "(tag:inbox) AND (tag:unread)" },
                       "an unsynced account must not fall back to every account's tag:inbox")
    }

    func test_inboxOnlyNest_narrowsToTheInbox() async throws {
        try makeFolderTree(["one/INBOX", "two/INBOX", "two/Receipts"])
        let index = seededIndex()
        let all = SavedSearch(name: "Everything unread", query: "tag:unread")
        var inbox = SavedSearch(name: "Inbox unread", query: "tag:unread")
        inbox.inboxOnly = true
        let (counter, scope) = counter(index, folders: await folderStore(index), nests: [all, inbox])

        await counter.recount(scope)

        XCTAssertEqual(counter.savedSearchUnread["Everything unread"], 4, "T1, T2, T4 and the label's T7")
        XCTAssertEqual(counter.savedSearchUnread["Inbox unread"], 3)
    }

    /// ARCHITECTURE.md rule 2: badges recount without a user gesture, so
    /// every one of their reads is background-lane.
    func test_everyCountIsBackgroundLane() async throws {
        try makeFolderTree(["one/INBOX", "two/INBOX"])
        let index = seededIndex()
        let (counter, scope) = counter(index, folders: await folderStore(index))

        await counter.recount(scope)

        let lanes = await index.lanes()
        XCTAssertEqual(lanes, [.background])
        let methods = Set(await index.calls.map(\.method))
        XCTAssertEqual(methods, ["count"])
    }
}
