import XCTest
@testable import Vireo

/// The label-pill index (0.0.74) over the in-memory index (#28): one
/// background `threadIDs` per label and per account, folded into
/// thread → labels and thread → accounts.
@MainActor
final class FolderMembershipIndexTests: XCTestCase {

    private static let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    private static func msg(_ id: String, thread: String, folders: [String]) -> FakeNotmuchIndex.Message {
        .init(id: id, threadID: thread, from: EmailAddress(name: nil, address: "s@z.example"),
              date: t0, folders: folders)
    }

    private static func folder(_ account: String, _ path: String) -> MailFolder {
        MailFolder.classify(accountMaildir: account, relativePath: path)
    }

    func test_rebuild_mapsThreadsToLabelsAndAccounts_onTheBackgroundLane() async {
        let index = FakeNotmuchIndex([
            Self.msg("m1", thread: "T1", folders: ["one/INBOX", "one/Receipts"]),
            Self.msg("m2", thread: "T2", folders: ["one/INBOX"]),
            Self.msg("m3", thread: "T3", folders: ["two/Receipts"]),
            Self.msg("m4", thread: "T1", folders: ["two/INBOX"]),   // a thread spanning accounts
        ])
        let labels = [Self.folder("one", "INBOX"), Self.folder("one", "Receipts"), Self.folder("two", "Receipts")]
        let membership = FolderMembershipIndex(notmuch: index, folders: { labels }, warmFolders: {},
                                               allAccountMaildirs: { ["one", "two"] })

        await membership.rebuildIndex()

        XCTAssertEqual(membership.byThread["T1"], ["one/Receipts"], "INBOX is a role, not a label")
        XCTAssertEqual(membership.byThread["T3"], ["two/Receipts"])
        XCTAssertNil(membership.byThread["T2"])
        XCTAssertEqual(membership.accounts(forThreadID: "T1"), ["one", "two"])
        XCTAssertEqual(membership.accounts(forThreadID: "T2"), ["one"])
        let lanes = await index.lanes()
        XCTAssertEqual(lanes, [.background])
    }

    func test_rebuild_withNoLabels_clearsTheMaps_withoutQuerying() async {
        let index = FakeNotmuchIndex([Self.msg("m1", thread: "T1", folders: ["one/INBOX"])])
        let membership = FolderMembershipIndex(notmuch: index, folders: { [Self.folder("one", "INBOX")] },
                                               warmFolders: {}, allAccountMaildirs: { ["one"] })

        await membership.rebuildIndex()

        XCTAssertTrue(membership.byThread.isEmpty)
        XCTAssertTrue(membership.accountsByThread.isEmpty)
        let calls = await index.calls
        XCTAssertTrue(calls.isEmpty)
    }
}
