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

    // MARK: - Live-failure regressions (2026-07 iCloud)

    /// The exact wire shape smtp.mail.me.com:587 produced in the live capture:
    /// single-line greeting, the WHOLE multiline EHLO reply in ONE TCP
    /// segment, then "220 2.0.0 Ready to start TLS". Beyond the dialogue it
    /// pins THE fix: the ClientHello must carry the CONFIGURED hostname (SNI)
    /// — the framer once pinned validation to the resolved IP
    /// (`framer.remote`), which Apple's certificate can't match, so every
    /// iCloud send died in `.waiting(errSSLBadCert)` until the connect
    /// deadline surfaced it as a generic timeout.
    func test_smtpStartTLS_iCloudShapedDialogue_pinsConfiguredHostnameIntoClientHello() async throws {
        try await runScript { server in
            // "localhost" — a NAME resolving to loopback — so the SNI the
            // framer pins is observable in the ClientHello bytes.
            let client = SMTPClient(host: "localhost", port: server.port, tlsMode: .starttls, connectTimeout: 2)
            async let verify: Void = client.verify(username: "user@example.com",
                                                   auth: .login(password: Self.password))
            await server.accept()
            try await server.writeLine("220 iCloud SMTP - outbound.pv.icloud.com 3.10.5 (2628B95)")
            let ehlo = try await server.readLine()
            XCTAssertEqual(ehlo, "EHLO Vireo")
            try await server.writeRaw("250-outbound.pv.icloud.com\r\n250-PIPELINING\r\n250-SIZE 28319744\r\n250-ETRN\r\n250-STARTTLS\r\n250-ENHANCEDSTATUSCODES\r\n250-8BITMIME\r\n250-DSN\r\n250-SMTPUTF8\r\n250 CHUNKING\r\n")
            let starttls = try await server.readLine()
            XCTAssertEqual(starttls, "STARTTLS")
            try await server.writeLine("220 2.0.0 Ready to start TLS")
            // TLS record header: content type 0x16 (handshake) + version +
            // 2-byte length, then the ClientHello itself.
            let header = try await server.read(count: 5)
            XCTAssertEqual(header.first, 0x16)
            // While the handshake is in flight the establishment slot must
            // hold the client's configured host (what the framer validated).
            XCTAssertEqual(StartTLS.establishingServerName(), "localhost")
            let recordLength = Int(header[3]) << 8 | Int(header[4])
            let clientHello = try await server.read(count: recordLength)
            XCTAssertNotNil(clientHello.firstRange(of: Data("localhost".utf8)),
                            "ClientHello SNI must carry the configured hostname, not the resolved IP")
            server.close()
            do { try await verify; XCTFail("verify must fail against a peer that can't complete TLS") } catch {}
            XCTAssertNil(StartTLS.establishingServerName(), "slot must clear when establishment ends")
            Self.assertNoCredentials(in: server)
        }
    }

    /// Mid-line TCP fragmentation: the greeting split across segments — the
    /// framer must accumulate until CRLF, never assume one receive = one line.
    func test_smtpStartTLS_fragmentedGreeting_accumulatesAcrossSegments() async throws {
        try await runScript { server in
            let client = SMTPClient(host: "127.0.0.1", port: server.port, tlsMode: .starttls, connectTimeout: 2)
            async let verify: Void = client.verify(username: "user@example.com",
                                                   auth: .login(password: Self.password))
            await server.accept()
            try await server.writeRaw("220 iCl")
            try await Task.sleep(nanoseconds: 120_000_000)
            try await server.writeRaw("oud SMTP - outbound.pv.icloud.com ready\r\n")
            let ehlo = try await server.readLine()
            XCTAssertEqual(ehlo, "EHLO Vireo")
            try await server.writeRaw("250-outbound.pv.icloud.com\r\n250-STARTTLS\r\n250 CHUNK")
            try await Task.sleep(nanoseconds: 120_000_000)
            try await server.writeRaw("ING\r\n")
            let starttls = try await server.readLine()
            XCTAssertEqual(starttls, "STARTTLS")
            try await server.writeLine("220 2.0.0 Ready to start TLS")
            let firstUpgradedByte = try await server.readByte()
            XCTAssertEqual(firstUpgradedByte, 0x16)
            server.close()
            do { try await verify; XCTFail("verify must fail against a peer that can't complete TLS") } catch {}
            Self.assertNoCredentials(in: server)
        }
    }

    /// The establishment slot's contract: exclusive, serialized, cleared.
    func test_establishmentSlot_serializesAndPublishesServerName() async throws {
        await StartTLS.beginEstablishment(serverName: "first.example.com")
        XCTAssertEqual(StartTLS.establishingServerName(), "first.example.com")
        let secondFinished = expectation(description: "second holder ran")
        Task {
            await StartTLS.beginEstablishment(serverName: "second.example.com")   // parks until first ends
            XCTAssertEqual(StartTLS.establishingServerName(), "second.example.com")
            await StartTLS.endEstablishment()
            secondFinished.fulfill()
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(StartTLS.establishingServerName(), "first.example.com",
                       "a queued establishment must not overwrite the holder's name")
        await StartTLS.endEstablishment()
        await fulfillment(of: [secondFinished], timeout: 5)
        XCTAssertNil(StartTLS.establishingServerName())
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
