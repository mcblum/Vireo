import XCTest
@testable import Vireo

/// What `SMTPClient.submit` reports at each way a send can end — the part of
/// the client where a mistake delivers a message twice. Driven over the
/// loopback-only plaintext test seam (`plaintextLoopbackForTesting`), because
/// the scripted server cannot speak TLS.
///
/// The rule under test: a message is SENT once the server answers 250 to the
/// end of the data, FAILED only when the server answers something else, and
/// UNCONFIRMED when no answer arrives at all. `OutboxEngine.sendMessage` files
/// the Sent copy only when `submit` returns, so "returns" here is also
/// "reaches Sent filing".
///
/// Timing note (TESTING.md ▸ No test may depend on timing): the only short
/// deadline in any test is the one whose expiry IS the outcome under test; a
/// slower host reaches the same result.
final class SMTPDialogueTests: XCTestCase {

    private static func client(port: UInt16, ioTimeout: TimeInterval = 60,
                               finalReplyTimeout: TimeInterval = 60) -> SMTPClient {
        SMTPClient(host: "127.0.0.1", port: port, connectTimeout: 5,
                   ioTimeout: ioTimeout, finalReplyTimeout: finalReplyTimeout,
                   plaintextLoopbackForTesting: true)
    }

    private static func submit(_ client: SMTPClient) async throws {
        try await client.submit(message: "Subject: hi\r\n\r\nbody\r\n",
                                from: "me@example.com", recipients: ["you@example.com"],
                                username: "me@example.com", auth: .login(password: "pw"))
    }

    /// Play the server's side up to and including the client's whole message
    /// (greeting, EHLO, AUTH LOGIN, MAIL, RCPT, DATA, body, lone dot).
    private static func acceptThroughEndOfData(_ server: ScriptedServer) async throws {
        await server.accept()
        try await server.writeLine("220 test ESMTP")
        _ = try await server.readLine();  try await server.writeLine("250 test")              // EHLO
        _ = try await server.readLine();  try await server.writeLine("334 VXNlcm5hbWU6")      // AUTH LOGIN
        _ = try await server.readLine();  try await server.writeLine("334 UGFzc3dvcmQ6")      // username
        _ = try await server.readLine();  try await server.writeLine("235 authenticated")     // password
        _ = try await server.readLine();  try await server.writeLine("250 sender ok")         // MAIL FROM
        _ = try await server.readLine();  try await server.writeLine("250 recipient ok")      // RCPT TO
        _ = try await server.readLine();  try await server.writeLine("354 go ahead")          // DATA
        while try await server.readLine() != "." {}                                            // the message
    }

    // MARK: - Sent

    func testAcceptedMessage_isSent() async throws {
        try await runScript { server in
            async let sent: Void = Self.submit(Self.client(port: server.port))
            try await Self.acceptThroughEndOfData(server)
            try await server.writeLine("250 queued")
            try await sent
            let quit = try await server.readLine()
            XCTAssertEqual(quit, "QUIT")
        }
    }

    /// The server accepted the message and hung up without waiting for QUIT.
    /// That is a sent message. Reporting it as failed is how it goes out twice.
    func testAcceptedMessage_isStillSent_whenTheServerHangsUpBeforeQUIT() async throws {
        try await runScript { server in
            async let sent: Void = Self.submit(Self.client(port: server.port))
            try await Self.acceptThroughEndOfData(server)
            try await server.writeLine("250 queued")
            server.close()
            try await sent
        }
    }

    // MARK: - Failed

    func testRefusedMessage_isAFailure_namingTheServersReply() async throws {
        try await runScript { server in
            async let sent: Void = Self.submit(Self.client(port: server.port))
            try await Self.acceptThroughEndOfData(server)
            try await server.writeLine("552 message too large")
            do {
                try await sent
                XCTFail("a refused message must not report as sent")
            } catch SMTPClient.SMTPError.unexpectedReply(_, let got) {
                XCTAssertTrue(got.contains("552"))
            } catch {
                XCTFail("expected the server's refusal, got \(error)")
            }
        }
    }

    // MARK: - Unconfirmed

    func testSilenceAfterTheMessage_isUnconfirmed() async throws {
        try await runScript { server in
            async let sent: Void = Self.submit(Self.client(port: server.port, finalReplyTimeout: 1))
            try await Self.acceptThroughEndOfData(server)
            // …and the verdict never comes.
            do {
                try await sent
                XCTFail("an unanswered message must not report as sent")
            } catch SMTPClient.SMTPError.deliveryUnconfirmed {
                // The point.
            } catch {
                XCTFail("expected deliveryUnconfirmed, got \(error)")
            }
        }
    }

    func testAHangUpAfterTheMessage_isUnconfirmed() async throws {
        try await runScript { server in
            async let sent: Void = Self.submit(Self.client(port: server.port))
            try await Self.acceptThroughEndOfData(server)
            server.close()
            do {
                try await sent
                XCTFail("a dropped connection must not report as sent")
            } catch SMTPClient.SMTPError.deliveryUnconfirmed {
                // The point: it is not known to have failed either.
            } catch {
                XCTFail("expected deliveryUnconfirmed, got \(error)")
            }
        }
    }

    // MARK: - Before the message is handed over

    /// Silence BEFORE the message is handed over is a plain failure: nothing
    /// was sent, so a retry is safe.
    func testSilenceBeforeTheMessage_isAPlainTimeout() async throws {
        try await runScript { server in
            async let sent: Void = Self.submit(Self.client(port: server.port, ioTimeout: 1))
            await server.accept()
            try? await server.writeLine("220 test ESMTP")
            // EHLO goes unanswered.
            do {
                try await sent
                XCTFail("a silent server must not report as sent")
            } catch SMTPClient.SMTPError.responseTimeout {
                // The point.
            } catch {
                XCTFail("expected responseTimeout, got \(error)")
            }
        }
    }

    // MARK: - The seam itself

    /// The plaintext seam must never reach a real server: asked to use it
    /// toward any non-loopback host, the client refuses before connecting.
    func testThePlaintextSeam_refusesAnyHostButLoopback() async {
        XCTAssertTrue(SMTPClient.isLoopbackHost("127.0.0.1"))
        XCTAssertTrue(SMTPClient.isLoopbackHost("localhost"))
        XCTAssertTrue(SMTPClient.isLoopbackHost("::1"))
        XCTAssertFalse(SMTPClient.isLoopbackHost("smtp.gmail.com"))
        XCTAssertFalse(SMTPClient.isLoopbackHost("192.168.50.51"))

        let client = SMTPClient(host: "smtp.example.com", port: 465, connectTimeout: 5,
                                plaintextLoopbackForTesting: true)
        do {
            try await client.verify(username: "me@example.com", auth: .login(password: "pw"))
            XCTFail("the plaintext seam must refuse a non-loopback host")
        } catch SMTPClient.SMTPError.connectionClosed {
            // Refused before any connection was opened.
        } catch {
            XCTFail("expected an immediate refusal, got \(error)")
        }
    }
}
