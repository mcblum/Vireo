import XCTest
@testable import Vireo

/// The Yahoo and AOL implicit built-ins (0.0.56): real IMAP behind an app
/// password — the iCloud model exactly, one preset per brand (AOL is Yahoo's
/// infrastructure under its own hostnames). Implicit-TLS on the standard
/// ports, reserved names, password-only.
final class YahooAolServerTests: XCTestCase {

    // MARK: - Preset shapes

    func test_yahooPreset_implicitTLS_standardPorts() {
        let s = MailServer.yahoo
        XCTAssertEqual(s.name, "Yahoo")
        XCTAssertEqual(s.imapHost, "imap.mail.yahoo.com")
        XCTAssertEqual(s.imapPort, 993)
        XCTAssertEqual(s.imapTLSMode, .implicitTLS)
        XCTAssertEqual(s.smtpHost, "smtp.mail.yahoo.com")
        XCTAssertEqual(s.smtpPort, 465)
        XCTAssertEqual(s.smtpTLSMode, .implicitTLS)
    }

    func test_aolPreset_implicitTLS_standardPorts() {
        let s = MailServer.aol
        XCTAssertEqual(s.name, "AOL")
        XCTAssertEqual(s.imapHost, "imap.aol.com")
        XCTAssertEqual(s.imapPort, 993)
        XCTAssertEqual(s.imapTLSMode, .implicitTLS)
        XCTAssertEqual(s.smtpHost, "smtp.aol.com")
        XCTAssertEqual(s.smtpPort, 465)
        XCTAssertEqual(s.smtpTLSMode, .implicitTLS)
    }

    // MARK: - Reserved built-in names (the Gmail/iCloud mechanics)

    func test_yahooAndAol_areBuiltins() {
        XCTAssertEqual(MailServer.builtin(named: "Yahoo")?.imapHost, "imap.mail.yahoo.com")
        XCTAssertEqual(MailServer.builtin(named: "AOL")?.imapHost, "imap.aol.com")
        XCTAssertTrue(MailServer.isBuiltinName("Yahoo"))
        XCTAssertTrue(MailServer.isBuiltinName("AOL"))
        XCTAssertFalse(MailServer.isBuiltinName("yahoo"),
                       "reserved names are exact — accounts cite them verbatim")
    }

    // MARK: - Account form wiring (pure statics)

    func test_derivedType_yahooAndAolServers_selectTheirSegments() {
        XCTAssertEqual(AccountForm.derivedType(isNew: false, server: "Yahoo"), .yahoo)
        XCTAssertEqual(AccountForm.derivedType(isNew: false, server: "AOL"), .aol)
        XCTAssertEqual(AccountForm.derivedType(isNew: true, server: "Yahoo"), .gmail,
                       "a new form always starts on Gmail")
    }

    func test_normalizedCredential_trimsAppPasswordEdges() {
        XCTAssertEqual(AccountForm.normalizedCredential(" abcdefghijklmnop \n", type: .yahoo),
                       "abcdefghijklmnop")
        XCTAssertEqual(AccountForm.normalizedCredential("\tabcdefghijklmnop", type: .aol),
                       "abcdefghijklmnop")
    }
}
