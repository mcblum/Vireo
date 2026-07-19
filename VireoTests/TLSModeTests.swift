import XCTest
@testable import Vireo

/// The STARTTLS model layer: tolerant decode (configs written before the
/// feature must load unchanged as implicit TLS), the typed mode accessors over
/// the persisted strings, the Settings forms' port-default swap helpers, and
/// the client-side mode derivations.
final class TLSModeTests: XCTestCase {

    // MARK: - Decode tolerance

    func test_legacyServerJSON_withoutTLSKeys_decodesAsImplicit() throws {
        let json = """
        {"name":"Fastmail","imapHost":"imap.fastmail.com","imapPort":993,
         "smtpHost":"smtp.fastmail.com","smtpPort":465}
        """
        let server = try JSONDecoder().decode(MailServer.self, from: Data(json.utf8))
        XCTAssertEqual(server.imapTLSMode, .implicitTLS)
        XCTAssertEqual(server.smtpTLSMode, .implicitTLS)
        XCTAssertNil(server.imapTLSType)
        XCTAssertNil(server.smtpTLSType)
    }

    func test_starttlsServerJSON_decodesBothModes() throws {
        let json = """
        {"name":"iCloud","imapHost":"imap.mail.me.com","imapPort":993,
         "smtpHost":"smtp.mail.me.com","smtpPort":587,"smtpTLSType":"STARTTLS"}
        """
        let server = try JSONDecoder().decode(MailServer.self, from: Data(json.utf8))
        XCTAssertEqual(server.imapTLSMode, .implicitTLS, "iCloud shape: IMAP implicit, SMTP STARTTLS")
        XCTAssertEqual(server.smtpTLSMode, .starttls)
    }

    func test_roundTrip_preservesSTARTTLS() throws {
        var server = MailServer(name: "S", imapHost: "imap.example.com", imapPort: 143,
                                smtpHost: "smtp.example.com", smtpPort: 587)
        server.imapTLSMode = .starttls
        server.smtpTLSMode = .starttls
        let data = try JSONEncoder().encode(server)
        let decoded = try JSONDecoder().decode(MailServer.self, from: data)
        XCTAssertEqual(decoded.imapTLSType, "STARTTLS")
        XCTAssertEqual(decoded.smtpTLSType, "STARTTLS")
        XCTAssertEqual(decoded.imapTLSMode, .starttls)
        XCTAssertEqual(decoded.smtpTLSMode, .starttls)
    }

    func test_implicitServer_encodesWithoutTLSKeys() throws {
        let server = MailServer(name: "S", imapHost: "i", imapPort: 993,
                                smtpHost: "s", smtpPort: 465)
        let json = String(decoding: try JSONEncoder().encode(server), as: UTF8.self)
        XCTAssertFalse(json.contains("imapTLSType"), "nil keys must stay absent — config.json stays clean")
        XCTAssertFalse(json.contains("smtpTLSType"))
    }

    // MARK: - Mode accessors

    func test_settingImplicitOnFixtureNoneServer_keepsNone() {
        var server = MailServer(name: "Fixture", imapHost: "127.0.0.1", imapPort: 10143,
                                smtpHost: "127.0.0.1", smtpPort: 1025, imapTLSType: "None")
        XCTAssertEqual(server.imapTLSMode, .implicitTLS, "\"None\" reads as implicit for the UI")
        server.imapTLSMode = .implicitTLS   // a no-op picker write
        XCTAssertEqual(server.imapTLSType, "None", "no-op mode write must not clobber the fixture's None")
    }

    func test_caseInsensitiveSTARTTLSString_readsAsStarttls() {
        let server = MailServer(name: "S", imapHost: "i", imapPort: 143,
                                smtpHost: "s", smtpPort: 587,
                                imapTLSType: "starttls", smtpTLSType: "StartTLS")
        XCTAssertEqual(server.imapTLSMode, .starttls)
        XCTAssertEqual(server.smtpTLSMode, .starttls)
    }

    // MARK: - Port default swap (the Settings forms' behavior)

    func test_imapPortSwap_followsDefaults_bothDirections() {
        let base = MailServer(name: "S", imapHost: "i", imapPort: 993,
                              smtpHost: "s", smtpPort: 465)
        let starttls = base.changingIMAPTLSMode(to: .starttls)
        XCTAssertEqual(starttls.imapPort, 143)
        XCTAssertEqual(starttls.imapTLSType, "STARTTLS")
        let back = starttls.changingIMAPTLSMode(to: .implicitTLS)
        XCTAssertEqual(back.imapPort, 993)
        XCTAssertNil(back.imapTLSType)
    }

    func test_smtpPortSwap_followsDefaults_bothDirections() {
        let base = MailServer(name: "S", imapHost: "i", imapPort: 993,
                              smtpHost: "s", smtpPort: 465)
        let starttls = base.changingSMTPTLSMode(to: .starttls)
        XCTAssertEqual(starttls.smtpPort, 587)
        XCTAssertEqual(starttls.smtpTLSType, "STARTTLS")
        let back = starttls.changingSMTPTLSMode(to: .implicitTLS)
        XCTAssertEqual(back.smtpPort, 465)
        XCTAssertNil(back.smtpTLSType)
    }

    func test_portSwap_leavesCustomPortsAlone() {
        let base = MailServer(name: "S", imapHost: "i", imapPort: 10143,
                              smtpHost: "s", smtpPort: 2525)
        let switched = base.changingIMAPTLSMode(to: .starttls).changingSMTPTLSMode(to: .starttls)
        XCTAssertEqual(switched.imapPort, 10143, "a custom port never gets clobbered by the default swap")
        XCTAssertEqual(switched.smtpPort, 2525)
    }

    func test_portSwap_sameMode_isIdentity() {
        let base = MailServer(name: "S", imapHost: "i", imapPort: 993,
                              smtpHost: "s", smtpPort: 465)
        XCTAssertEqual(base.changingIMAPTLSMode(to: .implicitTLS), base)
        XCTAssertEqual(base.changingSMTPTLSMode(to: .implicitTLS), base)
    }

    // MARK: - Client derivations

    func test_imapClientSecurity_mapsAllThreeTLSTypes() {
        func server(_ tlsType: String?) -> MailServer {
            MailServer(name: "S", imapHost: "i", imapPort: 143,
                       smtpHost: "s", smtpPort: 587, imapTLSType: tlsType)
        }
        XCTAssertEqual(IMAPClient.security(for: server(nil)), .implicitTLS)
        XCTAssertEqual(IMAPClient.security(for: server("STARTTLS")), .starttls)
        XCTAssertEqual(IMAPClient.security(for: server("starttls")), .starttls)
        XCTAssertEqual(IMAPClient.security(for: server("None")), .plaintext)
    }

    func test_smtpAdvertisesSTARTTLS_parsesEHLOReplies() {
        XCTAssertTrue(SMTPStartTLSFramer.advertisesSTARTTLS(
            ["250-mail.example.com", "250-SIZE 52428800", "250-STARTTLS", "250 HELP"]))
        XCTAssertTrue(SMTPStartTLSFramer.advertisesSTARTTLS(
            ["250-mail.example.com", "250 STARTTLS"]))
        XCTAssertTrue(SMTPStartTLSFramer.advertisesSTARTTLS(
            ["250-mail.example.com", "250-starttls", "250 OK"]))
        XCTAssertFalse(SMTPStartTLSFramer.advertisesSTARTTLS(
            ["250-mail.example.com", "250 HELP"]))
        XCTAssertFalse(SMTPStartTLSFramer.advertisesSTARTTLS(
            ["250 mail.example.com"]))
        XCTAssertFalse(SMTPStartTLSFramer.advertisesSTARTTLS(
            ["250-STARTTLSNOPE", "250 OK"]),
            "capability match is exact, not a prefix")
    }
}
