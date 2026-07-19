import XCTest
@testable import Vireo

/// A draft message seen in the reader / Drafts folder must map back into an
/// editable ComposeDraft: recipients/subject/threading headers prefilled, the
/// From account resolved to the Drafts folder that holds it, Vireo-authored
/// drafts keeping their embedded UUID (so re-save/send/discard supersede the
/// SAME server copy), and foreign drafts carrying an `origin` to supersede.
final class DraftOpenerTests: XCTestCase {

    // MARK: - Fixtures

    private func account(_ address: String, maildir: String) -> Account {
        Account(displayName: address, address: address, username: address,
                server: "srv", maildir: maildir, keychainService: "test.\(address)")
    }

    private func message(id: String,
                         from: String = "matt@example.com",
                         to: [String] = ["kess@example.com"],
                         cc: [String] = [],
                         subject: String = "Re: plans",
                         body: String = "Half-written thought",
                         isHTML: Bool = false) -> ParsedMessage {
        ParsedMessage(id: id,
                      from: EmailAddress(name: nil, address: from),
                      to: to.map { EmailAddress(name: nil, address: $0) },
                      cc: cc.map { EmailAddress(name: nil, address: $0) },
                      subject: subject,
                      date: Date(timeIntervalSince1970: 1_700_000_000),
                      tags: ["draft"],
                      body: body,
                      isHTML: isHTML)
    }

    // MARK: - Vireo Message-ID round-trip

    @MainActor
    func testDraftUUIDRoundTripsVireoMessageID() {
        let draft = ComposeDraft()
        let mid = AppState.draftMessageID(for: draft)
        XCTAssertEqual(DraftOpener.draftUUID(fromMessageID: mid), draft.id)
    }

    func testDraftUUIDRejectsForeignMessageIDs() {
        XCTAssertNil(DraftOpener.draftUUID(fromMessageID: "abc123@mail.example.com"))
        XCTAssertNil(DraftOpener.draftUUID(fromMessageID: "draft-not-a-uuid@vireo.local"))
        XCTAssertNil(DraftOpener.draftUUID(
            fromMessageID: "draft-\(UUID().uuidString)@elsewhere.local"))
        XCTAssertNil(DraftOpener.draftUUID(fromMessageID: ""))
    }

    // MARK: - In-Reply-To / References parsing

    func testMessageIDListParsesAngleBracketedIDs() {
        XCTAssertEqual(DraftOpener.messageIDList("<a@x> <b@y>"), ["a@x", "b@y"])
        XCTAssertEqual(DraftOpener.messageIDList("<a@x>"), ["a@x"])
        XCTAssertEqual(DraftOpener.messageIDList(nil), [])
        XCTAssertEqual(DraftOpener.messageIDList(""), [])
        // Unterminated bracket → parse stops, no garbage id.
        XCTAssertEqual(DraftOpener.messageIDList("<a@x> <broken"), ["a@x"])
        // Whitespace inside an id (folded header) strips, matching notmuch's
        // id normalization.
        XCTAssertEqual(DraftOpener.messageIDList("<a b@x>"), ["ab@x"])
    }

    // MARK: - Prefill mapping

    func testComposePrefillsRecipientsSubjectAndThreadingHeaders() {
        let m = message(id: "foreign@client", to: ["kess@example.com"],
                        cc: ["simon@example.com"], subject: "Re: plans")
        let headers = ["bcc": "secret@example.com",
                       "in-reply-to": "<root@x>",
                       "references": "<grandparent@x> <root@x>"]
        let draft = DraftOpener.compose(from: m, headers: headers, accounts: [],
                                        accountMaildir: nil, defaultAccount: nil)
        XCTAssertEqual(draft.to.map(\.address), ["kess@example.com"])
        XCTAssertEqual(draft.cc.map(\.address), ["simon@example.com"])
        XCTAssertEqual(draft.bcc.map(\.address), ["secret@example.com"])
        XCTAssertEqual(draft.subject, "Re: plans")
        XCTAssertEqual(draft.inReplyTo, "root@x")
        XCTAssertEqual(draft.references, ["grandparent@x", "root@x"])
    }

    @MainActor
    func testComposeKeepsVireoIdentitySoSupersedeHitsTheSameServerCopy() {
        let uuid = UUID()
        let m = message(id: "draft-\(uuid.uuidString)@vireo.local")
        let draft = DraftOpener.compose(from: m, headers: [:], accounts: [],
                                        accountMaildir: nil, defaultAccount: nil)
        XCTAssertEqual(draft.id, uuid)
        // Same UUID → the stable Message-ID regenerates identically, so the
        // existing save/delete paths replace the original. No origin needed.
        XCTAssertEqual(AppState.draftMessageID(for: draft), m.id)
        XCTAssertNil(draft.origin)
    }

    func testComposeForeignDraftCarriesOriginForSupersede() {
        let acct = account("matt@example.com", maildir: "personal")
        let m = message(id: "1234@thunderbird.example")
        let draft = DraftOpener.compose(from: m, headers: [:], accounts: [acct],
                                        accountMaildir: "personal",
                                        defaultAccount: nil)
        XCTAssertNotNil(draft.origin)
        XCTAssertEqual(draft.origin?.messageID, "1234@thunderbird.example")
        XCTAssertEqual(draft.origin?.accountAddress, "matt@example.com")
    }

    // MARK: - From-account resolution

    func testFromAccountPrefersTheAccountWhoseDraftsFolderHoldsIt() {
        let personal = account("matt@example.com", maildir: "personal")
        let work = account("matt@work.example", maildir: "work")
        // From says personal, but the file lives under the work maildir.
        let m = message(id: "x@y", from: "matt@example.com")
        let resolved = DraftOpener.fromAccount(for: m, accounts: [personal, work],
                                               accountMaildir: "work",
                                               defaultAccount: personal)
        XCTAssertEqual(resolved?.address, "matt@work.example")
    }

    func testFromAccountFallsBackToFromHeaderThenDefault() {
        let personal = account("matt@example.com", maildir: "personal")
        let work = account("matt@work.example", maildir: "work")
        let m = message(id: "x@y", from: "matt@work.example")
        // No maildir match → the From header picks the account.
        XCTAssertEqual(DraftOpener.fromAccount(for: m, accounts: [personal, work],
                                               accountMaildir: "elsewhere",
                                               defaultAccount: personal)?.address,
                       "matt@work.example")
        // Nothing matches → the default sending account.
        let foreign = message(id: "x@y", from: "someone@else.example")
        XCTAssertEqual(DraftOpener.fromAccount(for: foreign, accounts: [work],
                                               accountMaildir: nil,
                                               defaultAccount: personal)?.address,
                       "matt@example.com")
    }

    func testDraftFromAnAliasResumesAsThatIdentity() {
        // A draft written from a send-as identity: the From header names the
        // alias — the resolved account owns it, and the resumed draft keeps it.
        var personal = account("matt@example.com", maildir: "personal")
        personal.identities = [Account.Identity(address: "ops@example.com", displayName: "Ops")]
        let m = message(id: "x@y", from: "OPS@example.com")
        XCTAssertEqual(DraftOpener.fromAccount(for: m, accounts: [personal],
                                               accountMaildir: nil,
                                               defaultAccount: nil)?.address,
                       "matt@example.com")
        let draft = DraftOpener.compose(from: m, headers: [:], accounts: [personal],
                                        accountMaildir: nil, defaultAccount: nil)
        XCTAssertEqual(draft.fromAddress, "matt@example.com")
        XCTAssertEqual(draft.fromIdentity, "ops@example.com")

        // From the account's own address → no identity on the draft.
        let own = DraftOpener.compose(from: message(id: "x@y", from: "matt@example.com"),
                                      headers: [:], accounts: [personal],
                                      accountMaildir: nil, defaultAccount: nil)
        XCTAssertNil(own.fromIdentity)
    }

    // MARK: - List action-surface decisioning

    private func thread(tags: [String], total: Int) -> ThreadSummary {
        ThreadSummary(threadID: "t", topMessageID: "m", authors: "Me", subject: "s",
                      date: Date(timeIntervalSince1970: 1_700_000_000),
                      dateRelative: "now", tags: tags, matched: 1, total: total)
    }

    func testDraftOnlyThreadsCollapseToDraftVerbs() {
        // A lone unsent draft → the list menu / Delete key use Edit/Discard.
        XCTAssertTrue(thread(tags: ["draft"], total: 1).isDraftOnly)
        // Mixed thread (draft + received mail) → normal thread actions stay;
        // only the draft-scoped entries change.
        XCTAssertFalse(thread(tags: ["draft", "inbox"], total: 3).isDraftOnly)
        XCTAssertTrue(thread(tags: ["draft", "inbox"], total: 3).hasDraft)
        // No draft at all → nothing draft-flavored.
        XCTAssertFalse(thread(tags: ["inbox"], total: 1).isDraftOnly)
        XCTAssertFalse(thread(tags: ["inbox"], total: 1).hasDraft)
    }

    // MARK: - Body fallback

    func testPlainBodyIsKeptVerbatimWithEditorAttributes() {
        let m = message(id: "x@y", body: "Line one\nLine two", isHTML: false)
        let body = DraftOpener.body(from: m)
        XCTAssertEqual(body.string, "Line one\nLine two")
        // Editor ink, not default-black (unreadable in dark mode).
        XCTAssertEqual(body.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
                       .labelColor)
    }

    func testHTMLBodyDegradesToPlainText() {
        let m = message(id: "x@y",
                        body: "<div>Hello <b>world</b></div><div>Second line</div>",
                        isHTML: true)
        let text = DraftOpener.body(from: m).string
        XCTAssertTrue(text.contains("Hello world"), "got: \(text)")
        XCTAssertFalse(text.contains("<"), "tags must not leak into the editor: \(text)")
    }
}
