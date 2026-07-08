import XCTest
@testable import Vireo

/// Signatures are first-class: named rich bodies (Settings ▸ Signatures) that
/// accounts reference by id. These pin the pieces a silent regression would
/// corrupt: the keyed-archive store round-trip (the editor's custom attributes
/// must survive — RTF drops them), the legacy-string migration, DraftBody's
/// ordering with an ATTRIBUTED signature (attributes preserved verbatim), the
/// visually-empty no-op cases, the tolerant Account decode, and that deleting
/// a signature clears every account reference.
final class SignatureTests: XCTestCase {

    // MARK: - Helpers

    private func quote() -> NSAttributedString {
        NSAttributedString(string: "On Jan 1, X wrote:\nquoted line", attributes: [
            .pmBlock: BlockStyle.quote.rawValue, .font: EditorFont.body,
        ])
    }

    /// A rich signature exercising the custom attribute set: a body line, a
    /// code-styled line (pmBlock + pmCode), and a list line (pmBlock + level).
    private func richSignature() -> NSAttributedString {
        let s = NSMutableAttributedString()
        s.append(NSAttributedString(string: "— Matt\n", attributes: [
            .pmBlock: BlockStyle.body.rawValue, .font: EditorFont.body,
        ]))
        s.append(NSAttributedString(string: "matt@example.com\n", attributes: [
            .pmBlock: BlockStyle.codeBlock.rawValue, .pmCode: true, .font: EditorFont.mono,
        ]))
        s.append(NSAttributedString(string: "•\tVireo", attributes: [
            .pmBlock: BlockStyle.bulletList.rawValue, .pmListLevel: 1, .font: EditorFont.body,
        ]))
        return s
    }

    private func plainSignature(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: DraftBody.bodyAttributes)
    }

    private func tempStore() throws -> SignatureStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SignatureTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return SignatureStore(directory: dir)
    }

    private func account(_ name: String = "Personal", address: String = "a@b.c") -> Account {
        Account(displayName: name, address: address, username: address,
                server: "S", maildir: "m", keychainService: "Vireo")
    }

    // MARK: - Store round-trip (full editor fidelity)

    func testStoreRoundTripKeepsCustomAttributes() throws {
        let store = try tempStore()
        let id = UUID()
        store.saveBody(richSignature(), for: id)
        let back = try XCTUnwrap(store.loadBody(for: id))
        XCTAssertEqual(back.string, richSignature().string)
        // The code line keeps pmBlock + pmCode — exactly what RTF would drop.
        let codeLoc = ("— Matt\n" as NSString).length
        XCTAssertEqual(back.attribute(.pmBlock, at: codeLoc, effectiveRange: nil) as? String,
                       BlockStyle.codeBlock.rawValue)
        XCTAssertNotNil(back.attribute(.pmCode, at: codeLoc, effectiveRange: nil))
        // The list line keeps its block + nesting level.
        let listLoc = ("— Matt\nmatt@example.com\n" as NSString).length
        XCTAssertEqual(back.attribute(.pmBlock, at: listLoc, effectiveRange: nil) as? String,
                       BlockStyle.bulletList.rawValue)
        XCTAssertEqual(back.attribute(.pmListLevel, at: listLoc, effectiveRange: nil) as? Int, 1)
    }

    func testStoreMissingBodyLoadsNilAndDeleteRemoves() throws {
        let store = try tempStore()
        let id = UUID()
        XCTAssertNil(store.loadBody(for: id))
        store.saveBody(plainSignature("x"), for: id)
        XCTAssertNotNil(store.loadBody(for: id))
        store.deleteBody(for: id)
        XCTAssertNil(store.loadBody(for: id))
    }

    // MARK: - Migration (legacy per-account string → library)

    func testMigrationCreatesNamedSignatureAndAssignsID() {
        var legacy = account("Work")
        legacy.legacySignature = "— Matt\nVireo"
        let result = SignatureMigration.migrate(accounts: [legacy], signatures: [])
        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.signatures.count, 1)
        XCTAssertEqual(result.created.count, 1)
        XCTAssertEqual(result.signatures[0].name, "Work")
        XCTAssertEqual(result.signatures[0].body.string, "— Matt\nVireo")
        XCTAssertEqual(result.accounts[0].signatureID, result.signatures[0].id)
        XCTAssertNil(result.accounts[0].legacySignature)
    }

    func testMigrationUniquifiesCollidingNames() {
        var a = account("Work", address: "a@b.c"); a.legacySignature = "sig a"
        var b = account("Work", address: "b@b.c"); b.legacySignature = "sig b"
        let existing = Signature(id: UUID(), name: "Work")
        let result = SignatureMigration.migrate(accounts: [a, b], signatures: [existing])
        XCTAssertEqual(result.signatures.map(\.name), ["Work", "Work 2", "Work 3"])
        XCTAssertNotEqual(result.accounts[0].signatureID, result.accounts[1].signatureID)
    }

    func testMigrationDropsBlankLegacyWithoutCreating() {
        var legacy = account()
        legacy.legacySignature = " \n  "
        let result = SignatureMigration.migrate(accounts: [legacy], signatures: [])
        XCTAssertTrue(result.changed)   // the key still needs dropping from disk
        XCTAssertTrue(result.signatures.isEmpty)
        XCTAssertNil(result.accounts[0].signatureID)
        XCTAssertNil(result.accounts[0].legacySignature)
    }

    func testMigrationIsIdempotent() {
        var legacy = account()
        legacy.legacySignature = "— Matt"
        let first = SignatureMigration.migrate(accounts: [legacy], signatures: [])
        let second = SignatureMigration.migrate(accounts: first.accounts, signatures: first.signatures)
        XCTAssertFalse(second.changed)
        XCTAssertEqual(second.signatures.count, 1)
        XCTAssertTrue(second.created.isEmpty)
        XCTAssertEqual(second.accounts[0].signatureID, first.accounts[0].signatureID)
    }

    func testMigrationKeepsAnAlreadyAssignedID() {
        let assigned = UUID()
        var legacy = account()
        legacy.signatureID = assigned
        legacy.legacySignature = "stale string"
        let result = SignatureMigration.migrate(accounts: [legacy], signatures: [])
        XCTAssertTrue(result.changed)                       // the string is still dropped
        XCTAssertEqual(result.accounts[0].signatureID, assigned)
        XCTAssertTrue(result.signatures.isEmpty)            // no duplicate created
    }

    // MARK: - DraftBody ordering (attributed signature)

    func testNewMessageAppendsSignatureBelowCaretParagraph() {
        let body = DraftBody.newMessage(signature: richSignature())
        XCTAssertEqual(body.string, "\n\n" + richSignature().string)
        // Caret paragraphs carry the editor's body attributes…
        XCTAssertEqual(body.attribute(.pmBlock, at: 0, effectiveRange: nil) as? String,
                       BlockStyle.body.rawValue)
        // …and the signature's own attributes ride in verbatim (not flattened).
        let codeLoc = 2 + ("— Matt\n" as NSString).length
        XCTAssertEqual(body.attribute(.pmBlock, at: codeLoc, effectiveRange: nil) as? String,
                       BlockStyle.codeBlock.rawValue)
        XCTAssertNotNil(body.attribute(.pmCode, at: codeLoc, effectiveRange: nil))
    }

    func testNewMessageWithoutSignatureStaysEmpty() {
        XCTAssertEqual(DraftBody.newMessage(signature: nil).string, "")
        XCTAssertEqual(DraftBody.newMessage(signature: NSAttributedString(string: "")).string, "")
        XCTAssertEqual(DraftBody.newMessage(signature: plainSignature(" \n  ")).string, "")
    }

    func testMailtoPrefillKeepsBodyThenSignature() {
        XCTAssertEqual(DraftBody.newMessage(signature: plainSignature("Sig"), prefill: "hello").string,
                       "hello\n\nSig")
        XCTAssertEqual(DraftBody.newMessage(signature: nil, prefill: "hello").string, "hello")
    }

    func testReplySignatureSitsAboveTheQuote() {
        let body = DraftBody.replyOrForward(signature: plainSignature("Sig"), quote: quote())
        XCTAssertEqual(body.string, "\n\nSig\n\n" + quote().string)
        // The quoted history keeps its block identity below the signature…
        let quoteLoc = ("\n\nSig\n\n" as NSString).length
        XCTAssertEqual(body.attribute(.pmBlock, at: quoteLoc, effectiveRange: nil) as? String,
                       BlockStyle.quote.rawValue)
        // …and the caret paragraphs are ordinary editable body text.
        XCTAssertEqual(body.attribute(.pmBlock, at: 0, effectiveRange: nil) as? String,
                       BlockStyle.body.rawValue)
    }

    func testReplyWithoutSignatureIsJustCaretAndQuote() {
        XCTAssertEqual(DraftBody.replyOrForward(signature: nil, quote: quote()).string,
                       "\n\n" + quote().string)
        XCTAssertEqual(DraftBody.replyOrForward(signature: plainSignature("  "), quote: quote()).string,
                       "\n\n" + quote().string)
    }

    func testTrimmingPreservesInnerAttributes() {
        let padded = NSMutableAttributedString(string: "\n\n", attributes: DraftBody.bodyAttributes)
        padded.append(richSignature())
        padded.append(NSAttributedString(string: "\n", attributes: DraftBody.bodyAttributes))
        let trimmed = DraftBody.trimmedSignature(padded)
        XCTAssertEqual(trimmed?.string, richSignature().string)
        XCTAssertEqual(trimmed?.attribute(.pmBlock, at: 0, effectiveRange: nil) as? String,
                       BlockStyle.body.rawValue)
    }

    // MARK: - Signature metadata Codable ({id, name} only)

    func testSignatureEncodesMetadataOnly() throws {
        let sig = Signature(id: UUID(), name: "Work", body: richSignature())
        let data = try JSONEncoder().encode(sig)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("body"))
        let back = try JSONDecoder().decode(Signature.self, from: data)
        XCTAssertEqual(back.id, sig.id)
        XCTAssertEqual(back.name, "Work")
        XCTAssertEqual(back.body.length, 0)   // bodies hydrate from SignatureStore
    }

    // MARK: - Account tolerant decode

    func testAccountWithoutSignatureFieldsDecodes() throws {
        let json = """
        {"displayName":"Personal","address":"a@b.c","username":"a@b.c",
         "server":"S","maildir":"m","keychainService":"Vireo"}
        """
        let a = try JSONDecoder().decode(Account.self, from: Data(json.utf8))
        XCTAssertNil(a.signatureID)
        XCTAssertNil(a.legacySignature)
    }

    func testAccountLegacySignatureStringDecodesButNeverReencodes() throws {
        let json = """
        {"displayName":"Personal","address":"a@b.c","username":"a@b.c",
         "server":"S","maildir":"m","keychainService":"Vireo","signature":"— Matt"}
        """
        let a = try JSONDecoder().decode(Account.self, from: Data(json.utf8))
        XCTAssertEqual(a.legacySignature, "— Matt")
        let reencoded = try XCTUnwrap(String(data: JSONEncoder().encode(a), encoding: .utf8))
        XCTAssertFalse(reencoded.contains("signature"))   // covers signatureID too: omitted when nil
    }

    func testAccountSignatureIDRoundTripsAndOmitsNil() throws {
        var a = account()
        a.signatureID = UUID()
        let back = try JSONDecoder().decode(Account.self, from: JSONEncoder().encode(a))
        XCTAssertEqual(back.signatureID, a.signatureID)

        let bare = try XCTUnwrap(String(data: JSONEncoder().encode(account()), encoding: .utf8))
        XCTAssertFalse(bare.contains("signatureID"))
    }

    // MARK: - Delete clears references

    func testDeletingASignatureClearsEveryAccountReference() {
        let id = UUID()
        var uses1 = account("A", address: "a@b.c"); uses1.signatureID = id
        var other = account("B", address: "b@b.c"); other.signatureID = UUID()
        var uses2 = account("C", address: "c@b.c"); uses2.signatureID = id
        let cleared = Signature.clearingReferences(to: id, in: [uses1, other, uses2])
        XCTAssertNil(cleared[0].signatureID)
        XCTAssertEqual(cleared[1].signatureID, other.signatureID)   // untouched
        XCTAssertNil(cleared[2].signatureID)
    }

    // MARK: - Unique names

    func testUniqueNameCounts() {
        XCTAssertEqual(Signature.uniqueName("Work", existing: []), "Work")
        XCTAssertEqual(Signature.uniqueName("Work", existing: ["Work"]), "Work 2")
        XCTAssertEqual(Signature.uniqueName("Work", existing: ["Work", "Work 2"]), "Work 3")
    }
}
