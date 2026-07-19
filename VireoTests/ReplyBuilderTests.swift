import XCTest
@testable import Vireo

/// The pure reply arithmetic (`ReplyBuilder`, extracted from `AppState.reply`
/// 2026-07-19): which account + send-as identity a reply comes FROM, and the
/// To/Cc lines. The recipient pins mirror the pre-extraction behavior exactly;
/// the From matrix adds the identity matching.
final class ReplyBuilderTests: XCTestCase {

    private typealias AA = ReplyBuilder.AccountAddresses

    private let personal = AA(primary: "matt@mattblum.com",
                              identities: ["ops@mattblum.com", "matt+news@mattblum.com"])
    private let work = AA(primary: "matt@work.com")

    private func addr(_ a: String) -> EmailAddress { EmailAddress(name: nil, address: a) }

    // MARK: - resolveFrom: the identity-matching matrix

    func test_senderIsMyPrimary_repliesFromThatAccount() {
        let r = ReplyBuilder.resolveFrom(accounts: [personal, work],
                                         sender: "matt@work.com", recipients: [])
        XCTAssertEqual(r, .init(primary: "matt@work.com", identity: nil))
    }

    func test_senderIsMyAlias_staysTheAlias() {
        // Replying in a thread I started AS the alias keeps the alias.
        let r = ReplyBuilder.resolveFrom(accounts: [personal, work],
                                         sender: "OPS@MattBlum.com", recipients: [])
        XCTAssertEqual(r, .init(primary: "matt@mattblum.com", identity: "ops@mattblum.com"))
    }

    func test_recipientMatchesPrimary_noIdentity() {
        let r = ReplyBuilder.resolveFrom(accounts: [personal, work],
                                         sender: "jane@example.com",
                                         recipients: ["jane2@example.com", "MATT@mattblum.com"])
        XCTAssertEqual(r, .init(primary: "matt@mattblum.com", identity: nil))
    }

    func test_recipientMatchesIdentity_repliesAsThatIdentity() {
        // Mail addressed to the plus-address → reply From = the plus-address.
        let r = ReplyBuilder.resolveFrom(accounts: [personal, work],
                                         sender: "jane@example.com",
                                         recipients: ["Matt+News@mattblum.com"])
        XCTAssertEqual(r, .init(primary: "matt@mattblum.com", identity: "matt+news@mattblum.com"))
    }

    func test_primaryBeatsIdentity_withinOneAccount() {
        // Addressed to both my address and my alias → the primary wins.
        let r = ReplyBuilder.resolveFrom(accounts: [personal],
                                         sender: "jane@example.com",
                                         recipients: ["ops@mattblum.com", "matt@mattblum.com"])
        XCTAssertEqual(r, .init(primary: "matt@mattblum.com", identity: nil))
    }

    func test_accountOrderIsThePrecedence_acrossAccounts() {
        // First account's identity match beats a later account's primary match
        // (account order is the user's preference order, same tiebreak as the
        // pre-identity behavior for two primary matches).
        let r = ReplyBuilder.resolveFrom(accounts: [personal, work],
                                         sender: "jane@example.com",
                                         recipients: ["matt@work.com", "ops@mattblum.com"])
        XCTAssertEqual(r, .init(primary: "matt@mattblum.com", identity: "ops@mattblum.com"))
    }

    func test_deliveredToOnlyMatch_resolvesTheIdentity() {
        // A Bcc/forwarding-rule delivery: the alias appears ONLY in
        // Delivered-To — the call site folds it into `recipients`.
        let r = ReplyBuilder.resolveFrom(accounts: [personal],
                                         sender: "jane@example.com",
                                         recipients: ["matt+news@mattblum.com"])
        XCTAssertEqual(r, .init(primary: "matt@mattblum.com", identity: "matt+news@mattblum.com"))
    }

    func test_noMatch_returnsNil_forDefaultFallback() {
        XCTAssertNil(ReplyBuilder.resolveFrom(accounts: [personal, work],
                                              sender: "jane@example.com",
                                              recipients: ["list@example.com"]))
        XCTAssertNil(ReplyBuilder.resolveFrom(accounts: [], sender: "jane@example.com",
                                              recipients: ["matt@mattblum.com"]))
    }

    // MARK: - ownAddresses

    func test_ownAddresses_includesIdentities_lowercased() {
        XCTAssertEqual(ReplyBuilder.ownAddresses([personal, work]),
                       ["matt@mattblum.com", "ops@mattblum.com",
                        "matt+news@mattblum.com", "matt@work.com"])
    }

    // MARK: - recipients: pins of the extracted To/Cc arithmetic

    private var own: Set<String> { ReplyBuilder.ownAddresses([personal, work]) }

    func test_plainReply_targetsTheSender() {
        let r = ReplyBuilder.recipients(replyingTo: addr("jane@example.com"),
                                        to: [addr("matt@mattblum.com")],
                                        cc: [addr("bob@example.com")],
                                        all: false, own: own)
        XCTAssertEqual(r.to.map(\.address), ["jane@example.com"])
        XCTAssertEqual(r.cc, [])
    }

    func test_replyAll_addsTheRest_minusAllMyAddresses_deduped() {
        let r = ReplyBuilder.recipients(
            replyingTo: addr("jane@example.com"),
            to: [addr("matt+news@mattblum.com"), addr("bob@example.com"), addr("JANE@example.com")],
            cc: [addr("bob@example.com"), addr("carol@example.com"), addr("")],
            all: true, own: own)
        XCTAssertEqual(r.to.map(\.address), ["jane@example.com"])
        // My alias never lands in Cc (that would mail myself); the sender and
        // dup Bob are deduped case-insensitively; empties drop.
        XCTAssertEqual(r.cc.map(\.address), ["bob@example.com", "carol@example.com"])
    }

    func test_iSentIt_addressesTheOriginalRecipients() {
        let r = ReplyBuilder.recipients(replyingTo: addr("matt@mattblum.com"),
                                        to: [addr("jane@example.com")],
                                        cc: [addr("bob@example.com")],
                                        all: false, own: own)
        XCTAssertEqual(r.to.map(\.address), ["jane@example.com"])
        XCTAssertEqual(r.cc, [])

        let all = ReplyBuilder.recipients(replyingTo: addr("matt@mattblum.com"),
                                          to: [addr("jane@example.com")],
                                          cc: [addr("bob@example.com")],
                                          all: true, own: own)
        XCTAssertEqual(all.cc.map(\.address), ["bob@example.com"])
    }

    func test_iSentItFromAnAlias_countsAsMine() {
        // The alias-sent original: "I sent this" must hold for identities too,
        // or the reply would target my own alias.
        let r = ReplyBuilder.recipients(replyingTo: addr("ops@mattblum.com"),
                                        to: [addr("jane@example.com")],
                                        cc: [], all: false, own: own)
        XCTAssertEqual(r.to.map(\.address), ["jane@example.com"])
    }

    func test_iSentIt_ccOnlyRecipients_promoteOneToAddressee() {
        // Plain reply: everyone was in Cc → pull the first into To.
        let r = ReplyBuilder.recipients(replyingTo: addr("matt@mattblum.com"),
                                        to: [],
                                        cc: [addr("bob@example.com"), addr("carol@example.com")],
                                        all: false, own: own)
        XCTAssertEqual(r.to.map(\.address), ["bob@example.com"])
        XCTAssertEqual(r.cc, [])

        // Reply-all: the promoted addressee leaves Cc.
        let all = ReplyBuilder.recipients(replyingTo: addr("matt@mattblum.com"),
                                          to: [],
                                          cc: [addr("bob@example.com"), addr("carol@example.com")],
                                          all: true, own: own)
        XCTAssertEqual(all.to.map(\.address), ["bob@example.com"])
        XCTAssertEqual(all.cc.map(\.address), ["carol@example.com"])
    }

    func test_iSentItToMyself_yieldsNoRecipients() {
        // Note-to-self edge: everything filters as mine — To ends up empty and
        // the composer's own "add a recipient" validation catches it.
        let r = ReplyBuilder.recipients(replyingTo: addr("matt@mattblum.com"),
                                        to: [addr("matt@mattblum.com")],
                                        cc: [], all: false, own: own)
        XCTAssertEqual(r.to, [])
    }
}
