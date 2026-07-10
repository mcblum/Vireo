import XCTest
@testable import Vireo

/// IMAPClient against a real (dockerized Dovecot) server — the write path the
/// unit tests can't see: auth, APPEND (Sent + Drafts), the stable-Message-ID
/// draft re-save, UID MOVE (folder + trash), folder verbs, and subscriptions.
/// Every test is skipped unless the fixture is up (see IMAPFixture.skipMessage).
final class IMAPClientIntegrationTests: XCTestCase {

    override func setUpWithError() throws {
        try XCTSkipUnless(IMAPFixture.isEnabled, IMAPFixture.skipMessage)
    }

    // MARK: - Auth

    func test_verify_acceptsFixtureCredentials() async throws {
        try await IMAPFixture.client().verify(username: IMAPFixture.username, auth: IMAPFixture.auth)
    }

    func test_verify_rejectsWrongPassword() async throws {
        do {
            try await IMAPFixture.client().verify(username: IMAPFixture.username,
                                                  auth: .login(password: "not-the-password"))
            XCTFail("verify should throw on a bad password")
        } catch {
            // expected — Dovecot answers NO [AUTHENTICATIONFAILED]
        }
    }

    // MARK: - APPEND

    func test_saveToSent_appendsSeenCopy() async throws {
        let mid = "\(IMAPFixture.uniqueID("it-sent"))@vireo.test"
        let rfc = IMAPFixture.rfc822(messageID: mid, subject: "Sent copy", body: "sent body")
        try await IMAPFixture.client().saveToSent(rfc822: rfc, folder: nil,
                                                  username: IMAPFixture.username, auth: IMAPFixture.auth)
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", "Sent", mid), "1")
        XCTAssertTrue(try IMAPFixture.imapctl("flags", "Sent", mid).contains("\\Seen"))
    }

    func test_saveToDrafts_setsDraftFlag() async throws {
        let mid = "\(IMAPFixture.uniqueID("it-draft"))@vireo.test"
        let rfc = IMAPFixture.rfc822(messageID: mid, subject: "A draft", body: "draft body")
        try await IMAPFixture.client().saveToDrafts(rfc822: rfc, messageID: mid, folder: nil,
                                                    username: IMAPFixture.username, auth: IMAPFixture.auth)
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", "Drafts", mid), "1")
        XCTAssertTrue(try IMAPFixture.imapctl("flags", "Drafts", mid).contains("\\Draft"))
    }

    /// The 0.0.15 "stale draft ghost", server half: re-saving a draft with the
    /// same stable Message-ID must REPLACE the old copy (delete + APPEND), not
    /// pile up duplicates — and the surviving copy is the new body.
    func test_saveToDrafts_reSave_replacesByStableMessageID() async throws {
        let mid = "\(IMAPFixture.uniqueID("it-resave"))@vireo.test"
        let client = IMAPFixture.client()
        let v1 = IMAPFixture.rfc822(messageID: mid, subject: "Draft v1", body: "FIRST-VERSION-BODY")
        try await client.saveToDrafts(rfc822: v1, messageID: mid, folder: nil,
                                      username: IMAPFixture.username, auth: IMAPFixture.auth)
        let v2 = IMAPFixture.rfc822(messageID: mid, subject: "Draft v2", body: "SECOND-VERSION-BODY")
        try await client.saveToDrafts(rfc822: v2, messageID: mid, folder: nil,
                                      username: IMAPFixture.username, auth: IMAPFixture.auth)

        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", "Drafts", mid), "1",
                       "re-save must replace the previous draft, not duplicate it")
        let body = try IMAPFixture.imapctl("body", "Drafts", mid)
        XCTAssertTrue(body.contains("SECOND-VERSION-BODY"), "server must hold the NEW draft body")
        XCTAssertFalse(body.contains("FIRST-VERSION-BODY"))
    }

    func test_deleteDraft_removesServerCopy() async throws {
        let mid = "\(IMAPFixture.uniqueID("it-discard"))@vireo.test"
        let client = IMAPFixture.client()
        let rfc = IMAPFixture.rfc822(messageID: mid, subject: "Doomed draft", body: "discard me")
        try await client.saveToDrafts(rfc822: rfc, messageID: mid, folder: nil,
                                      username: IMAPFixture.username, auth: IMAPFixture.auth)
        try await client.deleteDraft(messageID: mid, folder: nil,
                                     username: IMAPFixture.username, auth: IMAPFixture.auth)
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", "Drafts", mid), "0")
    }

    // MARK: - UID MOVE

    func test_move_relocatesMessageToMailbox() async throws {
        let mid = "\(IMAPFixture.uniqueID("it-move"))@vireo.test"
        let dest = IMAPFixture.uniqueID("it-move-dest")
        try IMAPFixture.imapctl("append", "INBOX", mid, "Move me")
        try IMAPFixture.imapctl("create", dest)
        try await IMAPFixture.client().move(locations: [(folder: "INBOX", messageID: mid)],
                                            toMailbox: dest,
                                            username: IMAPFixture.username, auth: IMAPFixture.auth)
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", "INBOX", mid), "0", "source copy must be gone")
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", dest, mid), "1")
        try IMAPFixture.imapctl("delete", dest)
    }

    /// Moving into a folder the server doesn't have yet must CREATE it on the fly
    /// (the `[TRYCREATE]` idiom) rather than fail — the workflow "move to folder"
    /// bug where a missing destination silently stranded the mail in the Inbox.
    func test_move_autoCreatesMissingDestination() async throws {
        let mid = "\(IMAPFixture.uniqueID("it-move-create"))@vireo.test"
        let dest = IMAPFixture.uniqueID("it-move-create-dest")   // deliberately NOT created
        try IMAPFixture.imapctl("append", "INBOX", mid, "Move me to a new folder")
        try await IMAPFixture.client().move(locations: [(folder: "INBOX", messageID: mid)],
                                            toMailbox: dest,
                                            username: IMAPFixture.username, auth: IMAPFixture.auth)
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", "INBOX", mid), "0", "source copy must be gone")
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", dest, mid), "1", "destination was auto-created")
        try IMAPFixture.imapctl("delete", dest)
    }

    func test_moveToTrash_autoDetectsTrashFolder() async throws {
        let mid = "\(IMAPFixture.uniqueID("it-trash"))@vireo.test"
        try IMAPFixture.imapctl("append", "INBOX", mid, "Trash me")
        let landed = try await IMAPFixture.client().moveToTrash(
            locations: [(folder: "INBOX", messageID: mid)], trashFolder: nil,
            username: IMAPFixture.username, auth: IMAPFixture.auth)
        XCTAssertEqual(landed, "Trash", "fixture has an exact-name Trash — detection must pick it")
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", "INBOX", mid), "0")
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", "Trash", mid), "1")
    }

    // MARK: - Folder verbs

    func test_folderVerbs_renameEmptyDelete() async throws {
        let name = IMAPFixture.uniqueID("it-verbs")
        let renamed = "\(name)-renamed"
        let mid = "\(IMAPFixture.uniqueID("it-verbs-msg"))@vireo.test"
        try IMAPFixture.imapctl("append", name, mid, "Folder cargo")   // append auto-creates
        let client = IMAPFixture.client()

        try await client.renameMailbox(name, to: renamed,
                                       username: IMAPFixture.username, auth: IMAPFixture.auth)
        var boxes = try IMAPFixture.imapctl("list").components(separatedBy: "\n")
        XCTAssertTrue(boxes.contains(renamed))
        XCTAssertFalse(boxes.contains(name))
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", renamed, mid), "1",
                       "rename must carry the folder's mail along")

        try await client.emptyMailbox(renamed, username: IMAPFixture.username, auth: IMAPFixture.auth)
        XCTAssertEqual(try IMAPFixture.imapctl("count", renamed), "0", "empty = flag all deleted + EXPUNGE")

        try await client.deleteMailbox(renamed, username: IMAPFixture.username, auth: IMAPFixture.auth)
        boxes = try IMAPFixture.imapctl("list").components(separatedBy: "\n")
        XCTAssertFalse(boxes.contains(renamed))
    }

    // MARK: - Subscriptions (LSUB reconcile)

    /// A newly created folder must be SUBSCRIBED, not just created — an
    /// unsubscribed folder is hidden by reconcileSubscriptions until a later sync.
    func test_createMailbox_createsAndSubscribes() async throws {
        let name = IMAPFixture.uniqueID("it-create-sub")
        let client = IMAPFixture.client()
        try await client.createMailbox(name, username: IMAPFixture.username, auth: IMAPFixture.auth)
        XCTAssertTrue(try IMAPFixture.imapctl("list").components(separatedBy: "\n").contains(name),
                      "mailbox must exist")
        let subscribed = try await client.subscribedMailboxes(username: IMAPFixture.username,
                                                              auth: IMAPFixture.auth)
        XCTAssertTrue(subscribed.contains(name), "new folder must be subscribed so it isn't hidden")
        try IMAPFixture.imapctl("delete", name)
    }

    func test_setSubscribed_roundTripsThroughLSUB() async throws {
        let name = IMAPFixture.uniqueID("it-sub")
        try IMAPFixture.imapctl("create", name)
        let client = IMAPFixture.client()

        try await client.setSubscribed(name, true,
                                       username: IMAPFixture.username, auth: IMAPFixture.auth)
        var subscribed = try await client.subscribedMailboxes(username: IMAPFixture.username,
                                                              auth: IMAPFixture.auth)
        XCTAssertTrue(subscribed.contains(name))

        try await client.setSubscribed(name, false,
                                       username: IMAPFixture.username, auth: IMAPFixture.auth)
        subscribed = try await client.subscribedMailboxes(username: IMAPFixture.username,
                                                          auth: IMAPFixture.auth)
        XCTAssertFalse(subscribed.contains(name))
        XCTAssertTrue(subscribed.contains("INBOX"), "seeded subscriptions still present")
        try IMAPFixture.imapctl("delete", name)
    }
}
