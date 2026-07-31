import XCTest
@testable import Vireo

/// The Proton Mail Bridge prefill (0.0.56): Proton has no public IMAP — mail
/// flows through the local Bridge app, so the preset is localhost STARTTLS on
/// Bridge's factory ports plus the self-signed-cert plumbing (mbsync
/// `CertificateFile`). Unlike Gmail/iCloud it is NOT an implicit built-in:
/// Bridge's ports are user-variable, so the saved server must persist and
/// stay editable like any user-managed server.
final class ProtonServerTests: XCTestCase {

    // MARK: - Prefill shape

    func test_prefill_localhostSTARTTLS_factoryPorts() {
        let s = MailServer.protonBridgeDefaults(certificateFile: "/tmp/cert.pem")
        XCTAssertEqual(s.name, "Proton Bridge")
        XCTAssertEqual(s.imapHost, "127.0.0.1")
        XCTAssertEqual(s.imapPort, 1143)
        XCTAssertEqual(s.smtpHost, "127.0.0.1")
        XCTAssertEqual(s.smtpPort, 1025)
        XCTAssertEqual(s.imapTLSMode, .starttls, "Bridge greets in plaintext and requires the upgrade")
        XCTAssertEqual(s.smtpTLSMode, .starttls)
        XCTAssertEqual(s.patterns, ["*", "!All Mail"],
                       "All Mail mirrors every message already synced — the Gmail Important/Starred rationale")
        XCTAssertEqual(s.certificateFile, "/tmp/cert.pem")
    }

    func test_protonBridge_isNotABuiltin_staysUserEditable() {
        XCTAssertNil(MailServer.builtin(named: MailServer.protonBridgeName))
        XCTAssertFalse(MailServer.isBuiltinName(MailServer.protonBridgeName),
                       "the saved server must persist and stay editable (custom Bridge ports)")
    }

    // MARK: - Bridge certificate detection

    func test_certificateDetection_prefersV3_thenV2_elseV3Default() {
        let v3 = "/home/Library/Application Support/protonmail/bridge-v3/cert.pem"
        let v2 = "/home/Library/Application Support/protonmail/bridge/cert.pem"
        XCTAssertEqual(MailServer.protonBridgeCertificate(home: "/home", exists: { _ in true }), v3)
        XCTAssertEqual(MailServer.protonBridgeCertificate(home: "/home", exists: { $0 == v2 }), v2)
        XCTAssertEqual(MailServer.protonBridgeCertificate(home: "/home", exists: { _ in false }), v3,
                       "no Bridge yet → emit the v3 path it will create, so install-after-save self-heals")
    }

    // MARK: - certificateFile codability

    func test_certificateFile_absentDecodesNil_andRoundTrips() throws {
        let legacy = #"{"name":"MiaB","imapHost":"box.example.com","imapPort":993,"smtpHost":"box.example.com","smtpPort":465}"#
        let decoded = try JSONDecoder().decode(MailServer.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.certificateFile, "pre-0.0.56 configs decode unchanged")
        var server = decoded
        server.certificateFile = "/tmp/cert.pem"
        let redecoded = try JSONDecoder().decode(MailServer.self, from: JSONEncoder().encode(server))
        XCTAssertEqual(redecoded.certificateFile, "/tmp/cert.pem")
    }

    // MARK: - Account form wiring (pure statics)

    func test_derivedType_protonBridgeServer_selectsProtonSegment() {
        XCTAssertEqual(AccountForm.derivedType(isNew: false, server: "Proton Bridge"), .proton)
        XCTAssertEqual(AccountForm.derivedType(isNew: false, server: "Gmail"), .gmail)
        XCTAssertEqual(AccountForm.derivedType(isNew: false, server: "iCloud"), .icloud)
        XCTAssertEqual(AccountForm.derivedType(isNew: false, server: "MiaB"), .imap)
        XCTAssertEqual(AccountForm.derivedType(isNew: true, server: "Proton Bridge"), .gmail,
                       "a new form always starts on Gmail")
    }

    func test_normalizedCredential_trimsBridgePasswordEdges() {
        XCTAssertEqual(AccountForm.normalizedCredential("  abc123==\n", type: .proton), "abc123==",
                       "Bridge passwords ride the clipboard with stray surrounding whitespace")
        XCTAssertEqual(AccountForm.normalizedCredential(" a b ", type: .proton), "a b",
                       "interior characters are never touched")
    }
}
