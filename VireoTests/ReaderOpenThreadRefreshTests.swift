import XCTest
@testable import Vireo

/// The reader's open-thread refresh decision (ReaderView.openThreadRefresh):
/// when the index changes under an open conversation, the reader re-fetches it
/// and — only if the thread has PROVABLY left the index — flows to the next
/// one. A lookup that FAILS proves nothing: sending a reply purges the draft's
/// maildir file and reindexes, and a refresh landing between those two steps
/// gets "Error opening …: No such file" from `notmuch show` for every member
/// of the thread. Reading that as "gone" dismissed the whole conversation from
/// the list the moment the reply went out (field bug 2026-10-04).
@MainActor
final class ReaderOpenThreadRefreshTests: XCTestCase {

    private func message(_ id: String) -> ParsedMessage {
        ParsedMessage(id: id,
                      from: EmailAddress(name: nil, address: "matt@example.com"),
                      to: [EmailAddress(name: nil, address: "kess@example.com")],
                      cc: [],
                      subject: "s",
                      date: Date(timeIntervalSince1970: 1_700_000_000),
                      tags: ["inbox"],
                      body: "b",
                      isHTML: false)
    }

    private func refresh(anchor: String = "root@x", otherMembers: [String] = ["reply@x"],
                         show: @escaping (String) async throws -> [ParsedMessage]) async -> ReaderView.OpenThreadRefresh {
        await ReaderView.openThreadRefresh(anchor: anchor, otherMembers: otherMembers, show: show)
    }

    func testAnchorStillIndexedShowsTheFreshThread() async {
        let thread = [message("root@x"), message("reply@x"), message("sent@x")]
        let result = await refresh { _ in thread }
        XCTAssertEqual(result, .show(thread))
    }

    // The 2026-08-07 ghost: the row was keyed on a draft that was just purged,
    // so the anchor is gone but the conversation is not.
    func testVanishedAnchorReResolvesThroughAnotherMember() async {
        let thread = [message("reply@x")]
        let result = await refresh(anchor: "draft@x") { id in id == "reply@x" ? thread : [] }
        XCTAssertEqual(result, .show(thread))
    }

    func testEveryMemberCleanlyAbsentMeansTheThreadVanished() async {
        let result = await refresh { _ in [] }
        XCTAssertEqual(result, .vanished)
    }

    // The reported bug: mid-purge, every lookup throws the stale-index error.
    func testUnreadableThreadIsKeptNotDismissed() async {
        let result = await refresh { _ in throw NotmuchClient.ShowError.staleIndex(partial: []) }
        XCTAssertEqual(result, .keep)
    }

    // One failed lookup is enough doubt: absence must be proven by EVERY member.
    func testAbsentAnchorWithAnUnreadableMemberIsKept() async {
        let result = await refresh(anchor: "draft@x") { id in
            if id == "draft@x" { return [] }
            throw NotmuchClient.ShowError.staleIndex(partial: [])
        }
        XCTAssertEqual(result, .keep)
    }

    func testUnreadableAnchorStillShowsAReadableMember() async {
        let thread = [message("reply@x")]
        let result = await refresh { id in
            if id == "root@x" { throw NotmuchClient.ShowError.staleIndex(partial: []) }
            return thread
        }
        XCTAssertEqual(result, .show(thread))
    }
}
