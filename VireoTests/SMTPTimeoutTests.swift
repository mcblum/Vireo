import XCTest
@testable import Vireo

/// `SMTPClient` had the same gap as `IMAPClient` (2026-12-22): a connect
/// deadline, then no deadline on any reply — a server that went silent left a
/// send on "Sending…" until the app was quit. The deadline itself is pinned in
/// `IODeadlineTests` and the wire behaviour in `SMTPDialogueTests`; these pin
/// the pure decisions around it.
final class SMTPTimeoutTests: XCTestCase {

    /// The one place a timeout must NOT read as "failed": after the whole
    /// message is handed over. Reporting it as a plain failure invites a
    /// retry that sends the message twice.
    func testATimeoutAfterTheMessageIsHandedOver_isReportedAsUnconfirmed() {
        let mapped = SMTPClient.endOfDataFailure(SMTPClient.SMTPError.responseTimeout("smtp.example.com"),
                                                 host: "smtp.example.com")
        guard case SMTPClient.SMTPError.deliveryUnconfirmed(let host) = mapped else {
            return XCTFail("expected deliveryUnconfirmed, got \(mapped)")
        }
        XCTAssertEqual(host, "smtp.example.com")
    }

    /// Only the server SAYING no is a failed send.
    func testAServerRefusalAfterTheMessage_staysARefusal() {
        let refusal = SMTPClient.SMTPError.unexpectedReply(expected: "250", got: "552 message too large")
        guard case SMTPClient.SMTPError.unexpectedReply(_, let got) =
                SMTPClient.endOfDataFailure(refusal, host: "smtp.example.com") else {
            return XCTFail("a server refusal must stay a refusal")
        }
        XCTAssertEqual(got, "552 message too large")
    }

    /// A hang-up or a socket error while waiting for the verdict leaves the
    /// outcome exactly as unknown as silence does.
    func testATransportFailureAfterTheMessage_isUnconfirmed_notFailed() {
        struct SocketError: Error {}
        for failure in [SMTPClient.SMTPError.connectionClosed, SocketError()] as [Error] {
            guard case SMTPClient.SMTPError.deliveryUnconfirmed =
                    SMTPClient.endOfDataFailure(failure, host: "smtp.example.com") else {
                return XCTFail("\(failure) after end-of-data must read as unconfirmed")
            }
        }
    }

    /// For most servers Vireo files the Sent copy itself, and only after a
    /// confirmed send — so the message must not send people to the Sent folder
    /// for proof, and must say what a retry risks.
    func testTheUnconfirmedMessage_doesNotTreatSentAsProof_andWarnsOfADuplicate() {
        let text = SMTPClient.SMTPError.deliveryUnconfirmed("smtp.example.com").localizedDescription
        XCTAssertTrue(text.contains("smtp.example.com"))
        XCTAssertTrue(text.contains("may already have been sent"))
        XCTAssertTrue(text.contains("empty Sent folder doesn't mean it failed"),
                      "an empty Sent folder is not evidence when Vireo is the one that files the copy")
        XCTAssertTrue(text.contains("twice"), "it must name what a retry risks")
        XCTAssertFalse(text.contains("Check your Sent folder"))
    }

    func testTheTimeoutMessage_namesTheHost() {
        let text = SMTPClient.SMTPError.responseTimeout("smtp.example.com").localizedDescription
        XCTAssertTrue(text.contains("smtp.example.com"))
        XCTAssertTrue(text.contains("stopped responding"))
    }

    /// The reply to end-of-data is when the server scans and queues the
    /// message; giving up on it sooner than on an ordinary command is how a
    /// slow-but-successful send becomes a duplicate.
    func testTheFinalReplyGetsLongerThanAnOrdinaryOne() {
        XCTAssertGreaterThan(SMTPClient.finalReplyTimeout, SMTPClient.ioTimeout)
    }
}
