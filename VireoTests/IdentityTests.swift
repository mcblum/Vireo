import XCTest
@testable import Vireo

/// Send-as identities on `Account` (Account.Identity): decode tolerance for
/// configs and drafts written before the feature, the settings-form
/// validation, the outgoing From resolution, and the From-header golden
/// through the Mailer assembly.
final class IdentityTests: XCTestCase {

    private func account(identities: [Account.Identity] = []) -> Account {
        Account(displayName: "Personal", address: "matt@mattblum.com",
                username: "matt@mattblum.com", server: "Gmail", maildir: "personal",
                keychainService: "Vireo", fromName: "Matt Blum", identities: identities)
    }

    private let ops = Account.Identity(address: "ops@mattblum.com", displayName: "Ops Desk")
    private let plus = Account.Identity(address: "matt+news@mattblum.com", displayName: "")

    // MARK: - Decode tolerance (old configs load unchanged)

    func test_accountWithoutIdentitiesKey_decodesEmpty() throws {
        let old = """
        {"displayName":"Personal","address":"matt@mattblum.com","username":"matt@mattblum.com",
         "server":"Gmail","maildir":"personal","keychainService":"Vireo"}
        """
        let decoded = try JSONDecoder().decode(Account.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.identities, [])
    }

    func test_identitiesRoundTrip_andEmptyListIsNotEncoded() throws {
        let with = account(identities: [ops, plus])
        let data = try JSONEncoder().encode(with)
        let back = try JSONDecoder().decode(Account.self, from: data)
        XCTAssertEqual(back.identities, [ops, plus])

        // No identities → the key is absent, so an untouched config's account
        // encodes exactly as before the feature.
        let bare = try JSONEncoder().encode(account())
        XCTAssertFalse(String(decoding: bare, as: UTF8.self).contains("identities"))
    }

    func test_identityWithoutDisplayName_decodesEmpty_andEmptyNameNotEncoded() throws {
        let decoded = try JSONDecoder().decode(Account.Identity.self,
                                               from: Data(#"{"address":"a@b.com"}"#.utf8))
        XCTAssertEqual(decoded.displayName, "")

        let encoded = String(decoding: try JSONEncoder().encode(plus), as: UTF8.self)
        XCTAssertFalse(encoded.contains("displayName"))
    }

    func test_oldMailConfig_decodesWithIdentitylessAccounts() throws {
        let old = """
        {"servers":[],"accounts":[{"displayName":"P","address":"a@b.com","username":"a@b.com",
         "server":"Gmail","maildir":"m","keychainService":"Vireo"}]}
        """
        let cfg = try JSONDecoder().decode(MailConfig.self, from: Data(old.utf8))
        XCTAssertEqual(cfg.accounts.first?.identities, [])
    }

    // MARK: - Lookup + outgoing From resolution

    func test_identityLookup_isCaseInsensitive() {
        let a = account(identities: [ops])
        XCTAssertEqual(a.identity(for: "OPS@MattBlum.COM")?.address, "ops@mattblum.com")
        XCTAssertNil(a.identity(for: "matt@mattblum.com"))   // the primary is not an identity
        XCTAssertTrue(a.sends(as: "Ops@mattblum.com"))
        XCTAssertTrue(a.sends(as: "MATT@mattblum.com"))
        XCTAssertFalse(a.sends(as: "other@mattblum.com"))
    }

    func test_outgoingFrom_resolution() {
        let a = account(identities: [ops, plus])
        // nil / own address / unknown (stale draft) → the primary identity.
        XCTAssertEqual(a.outgoingFrom(as: nil), EmailAddress(name: "Matt Blum", address: "matt@mattblum.com"))
        XCTAssertEqual(a.outgoingFrom(as: "matt@mattblum.com"),
                       EmailAddress(name: "Matt Blum", address: "matt@mattblum.com"))
        XCTAssertEqual(a.outgoingFrom(as: "deleted@mattblum.com"),
                       EmailAddress(name: "Matt Blum", address: "matt@mattblum.com"))
        // An identity → its display name + address.
        XCTAssertEqual(a.outgoingFrom(as: "ops@mattblum.com"),
                       EmailAddress(name: "Ops Desk", address: "ops@mattblum.com"))
        // A nameless identity falls back to the account's outgoing name.
        XCTAssertEqual(a.outgoingFrom(as: "matt+news@mattblum.com"),
                       EmailAddress(name: "Matt Blum", address: "matt+news@mattblum.com"))
    }

    // MARK: - Settings-form validation

    func test_addError_matrix() {
        let existing = [ops]
        XCTAssertNil(Account.Identity.addError(address: "new@mattblum.com",
                                               ownAddress: "matt@mattblum.com", existing: existing))
        // Shape: no @, empty local, empty domain, two @s.
        for bad in ["not-an-address", "@b.com", "a@", "a@b@c"] {
            XCTAssertNotNil(Account.Identity.addError(address: bad,
                                                      ownAddress: "matt@mattblum.com", existing: []),
                            "expected \(bad) to be rejected")
        }
        // The account's own address, case-insensitively.
        XCTAssertNotNil(Account.Identity.addError(address: "MATT@MattBlum.com",
                                                  ownAddress: "matt@mattblum.com", existing: []))
        // Already listed, case-insensitively.
        XCTAssertNotNil(Account.Identity.addError(address: "OPS@mattblum.com",
                                                  ownAddress: "matt@mattblum.com", existing: existing))
    }

    func test_sanitized_dropsInvalidOwnAndDuplicates() {
        let list = [
            ops,
            Account.Identity(address: "matt@mattblum.com"),        // own address
            Account.Identity(address: "junk"),                     // malformed
            Account.Identity(address: "OPS@mattblum.com", displayName: "Dup"),   // dup (first wins)
            plus,
        ]
        XCTAssertEqual(Account.Identity.sanitized(list, ownAddress: "matt@mattblum.com"),
                       [ops, plus])
    }

    // MARK: - Save with text in the add row (owner ruling 2026-07-19)

    func test_pendingIdentityDecision_matrix() {
        typealias D = AccountForm.PendingIdentityDecision
        let existing = [ops]
        // Nothing typed (or whitespace) → save proceeds untouched.
        XCTAssertEqual(AccountForm.pendingIdentityDecision(
            pendingAddress: "", ownAddress: "matt@mattblum.com", existing: existing), D.proceed)
        XCTAssertEqual(AccountForm.pendingIdentityDecision(
            pendingAddress: "   ", ownAddress: "matt@mattblum.com", existing: existing), D.proceed)
        // Valid pending text → prompt (add-and-save / save-without-adding),
        // trimmed.
        XCTAssertEqual(AccountForm.pendingIdentityDecision(
            pendingAddress: "  new@mattblum.com ", ownAddress: "matt@mattblum.com",
            existing: existing), D.prompt(address: "new@mattblum.com"))
        // Invalid pending text → the save blocks with the inline error.
        for bad in ["not-an-address",        // shape
                    "MATT@mattblum.com",     // the account's own address
                    "OPS@mattblum.com"] {    // already listed
            guard case .block = AccountForm.pendingIdentityDecision(
                pendingAddress: bad, ownAddress: "matt@mattblum.com", existing: existing) else {
                return XCTFail("expected .block for \(bad)")
            }
        }
        // The block reason is the same message the inline row renders.
        XCTAssertEqual(AccountForm.pendingIdentityDecision(
            pendingAddress: "junk", ownAddress: "matt@mattblum.com", existing: []),
            D.block(error: Account.Identity.addError(address: "junk",
                                                     ownAddress: "matt@mattblum.com",
                                                     existing: []) ?? ""))
    }

    // MARK: - From-header golden through the outgoing assembly

    func test_mailerFromHeader_carriesIdentityNameAndAddress() async {
        let a = account(identities: [ops])
        let outgoing = Mailer.Outgoing(
            from: a.outgoingFrom(as: "ops@mattblum.com"),
            to: [EmailAddress(name: nil, address: "jane@example.com")],
            cc: [], subject: "Hello", html: "<p>hi</p>", plain: "hi",
            inReplyTo: nil, references: [])
        let raw = await Mailer().rfc822(outgoing)
        XCTAssertTrue(raw.hasPrefix("From: Ops Desk <ops@mattblum.com>\r\n"),
                      "From header must carry the identity, got: \(raw.prefix(80))")
        // The Message-ID domain follows the identity's domain, like any sender.
        XCTAssertTrue(raw.contains("@mattblum.com>"))
        // Mailer.send hands `outgoing.from.address` to SMTPClient.submit as the
        // MAIL FROM envelope — the identity address IS the envelope sender.
        XCTAssertEqual(outgoing.from.address, "ops@mattblum.com")
    }
}
