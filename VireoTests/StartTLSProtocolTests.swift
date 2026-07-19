import XCTest
import Network
@testable import Vireo

/// STARTTLS protocol-sequence tests against a scripted in-process socket (the
/// same loopback pattern as FakeOllama). The scripted peer can't complete a
/// real TLS handshake — these tests pin the part that matters and that a live
/// server can't prove: the exact plaintext dialogue, that the upgrade engages
/// IN PLACE on the same socket (the first post-upgrade byte is a TLS handshake
/// record, 0x16), and that credentials NEVER appear on the plaintext channel —
/// including when the server omits or refuses STARTTLS (no fallback, ever).
final class StartTLSProtocolTests: XCTestCase {

    private static let password = "hunter2-secret"

    // MARK: - SMTP

    func test_smtpStartTLS_upgradesInPlace_beforeAnyCredential() async throws {
        try await runScript { server in
            let client = SMTPClient(host: "127.0.0.1", port: server.port, tlsMode: .starttls, connectTimeout: 2)
            async let verify: Void = client.verify(username: "user@example.com",
                                                   auth: .login(password: Self.password))
            await server.accept()
            try await server.writeLine("220 test.local ESMTP")
            let ehlo = try await server.readLine()
            XCTAssertEqual(ehlo, "EHLO Vireo")
            try await server.writeLine("250-test.local")
            try await server.writeLine("250 STARTTLS")
            let starttls = try await server.readLine()
            XCTAssertEqual(starttls, "STARTTLS", "STARTTLS must be the next command after EHLO — nothing else on the plaintext channel")
            try await server.writeLine("220 go ahead")
            // The very next byte on the same socket must open a TLS record:
            // 0x16 = handshake (ClientHello). The upgrade happened in place.
            let firstUpgradedByte = try await server.readByte()
            XCTAssertEqual(firstUpgradedByte, 0x16)
            server.close()
            do { try await verify; XCTFail("verify must fail against a peer that can't complete TLS") } catch {}
            Self.assertNoCredentials(in: server)
        }
    }

    func test_smtpWithoutSTARTTLSCapability_failsHard_neverAuths() async throws {
        try await runScript { server in
            let client = SMTPClient(host: "127.0.0.1", port: server.port, tlsMode: .starttls, connectTimeout: 2)
            async let verify: Void = client.verify(username: "user@example.com",
                                                   auth: .login(password: Self.password))
            await server.accept()
            try await server.writeLine("220 test.local ESMTP")
            _ = try await server.readLine()                       // EHLO Vireo
            try await server.writeLine("250 test.local")          // no STARTTLS capability
            do {
                try await verify
                XCTFail("a STARTTLS-mode server that doesn't offer it must fail")
            } catch let error as SMTPClient.SMTPError {
                guard case .starttlsUnavailable = error else {
                    return XCTFail("expected starttlsUnavailable, got \(error)")
                }
            }
            await server.drainUntilClosed()
            XCTAssertFalse(server.transcript.contains("STARTTLS"), "client must not STARTTLS blind")
            Self.assertNoCredentials(in: server)
        }
    }

    func test_smtpServerRefusingSTARTTLS_failsHard_neverAuths() async throws {
        try await runScript { server in
            let client = SMTPClient(host: "127.0.0.1", port: server.port, tlsMode: .starttls, connectTimeout: 2)
            async let verify: Void = client.verify(username: "user@example.com",
                                                   auth: .login(password: Self.password))
            await server.accept()
            try await server.writeLine("220 test.local ESMTP")
            _ = try await server.readLine()                       // EHLO Vireo
            try await server.writeLine("250-test.local")
            try await server.writeLine("250 STARTTLS")
            _ = try await server.readLine()                       // STARTTLS
            try await server.writeLine("454 TLS not available due to temporary reason")
            do { try await verify; XCTFail("a refused STARTTLS must fail the connection") } catch {}
            await server.drainUntilClosed()
            XCTAssertFalse(server.receivedBytes.contains(0x16), "no TLS attempt after a refusal")
            Self.assertNoCredentials(in: server)
        }
    }

    func test_smtpImplicitDefault_speaksTLSFromByteZero() async throws {
        try await runScript { server in
            let client = SMTPClient(host: "127.0.0.1", port: server.port, connectTimeout: 2)   // default (implicit) mode
            async let verify: Void = client.verify(username: "user@example.com",
                                                   auth: .login(password: Self.password))
            await server.accept()
            let firstByte = try await server.readByte()
            XCTAssertEqual(firstByte, 0x16, "implicit mode must open with a TLS handshake, never plaintext SMTP")
            // Garbage back → the handshake fails fast instead of waiting out
            // the connect deadline.
            try await server.writeLine("garbage that is not TLS")
            server.close()
            do { try await verify; XCTFail("verify must fail against a non-TLS peer") } catch {}
            XCTAssertFalse(server.transcript.contains("EHLO"), "no plaintext protocol in implicit mode")
            Self.assertNoCredentials(in: server)
        }
    }

    // MARK: - IMAP

    func test_imapStartTLS_upgradesInPlace_beforeLogin() async throws {
        try await runScript { server in
            let client = IMAPClient(host: "127.0.0.1", port: server.port,
                                    security: .starttls, connectTimeout: 2)
            async let verify: Void = client.verify(username: "user@example.com",
                                                   auth: .login(password: Self.password))
            await server.accept()
            try await server.writeLine("* OK IMAP4rev1 Service Ready")
            let command = try await server.readLine()
            XCTAssertEqual(command, "stls STARTTLS", "STARTTLS must be the FIRST command — before LOGIN")
            try await server.writeLine("stls OK Begin TLS negotiation now")
            let firstUpgradedByte = try await server.readByte()
            XCTAssertEqual(firstUpgradedByte, 0x16, "next byte on the same socket = TLS ClientHello")
            server.close()
            do { try await verify; XCTFail("verify must fail against a peer that can't complete TLS") } catch {}
            XCTAssertFalse(server.transcript.contains("LOGIN"))
            Self.assertNoCredentials(in: server)
        }
    }

    func test_imapServerRefusingSTARTTLS_failsHard_neverLogsIn() async throws {
        try await runScript { server in
            let client = IMAPClient(host: "127.0.0.1", port: server.port,
                                    security: .starttls, connectTimeout: 2)
            async let verify: Void = client.verify(username: "user@example.com",
                                                   auth: .login(password: Self.password))
            await server.accept()
            try await server.writeLine("* OK IMAP4rev1 Service Ready")
            _ = try await server.readLine()                       // stls STARTTLS
            try await server.writeLine("stls NO STARTTLS not supported")
            do { try await verify; XCTFail("a refused STARTTLS must fail the connection") } catch {}
            await server.drainUntilClosed()
            XCTAssertFalse(server.receivedBytes.contains(0x16), "no TLS attempt after a refusal")
            XCTAssertFalse(server.transcript.contains("LOGIN"))
            Self.assertNoCredentials(in: server)
        }
    }

    // MARK: - Helpers

    /// The username/password (raw and base64, the AUTH LOGIN / SASL encodings)
    /// must never traverse the socket in these tests — every scripted dialogue
    /// ends before, or without, a completed TLS channel.
    private static func assertNoCredentials(in server: ScriptedServer) {
        let transcript = server.transcript
        XCTAssertFalse(transcript.contains("AUTH"))
        XCTAssertFalse(transcript.contains(password))
        XCTAssertFalse(transcript.contains(Data(password.utf8).base64EncodedString()))
        XCTAssertFalse(transcript.contains(Data("user@example.com".utf8).base64EncodedString()))
    }
}

// The scripted loopback socket + runScript watchdog now live in
// ScriptedServer.swift, shared with IdleProtocolTests.
