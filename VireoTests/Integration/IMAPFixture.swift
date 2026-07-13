import Foundation
import XCTest
@testable import Vireo

/// Shared plumbing for the IMAP integration suite (VireoTests/Integration).
///
/// These tests need the dockerized Dovecot fixture from
/// `scripts/integration-test.sh` and are gated on VIREO_IMAP_FIXTURE=1 —
/// without it every test skips, so the default suite stays green offline.
/// Server-side seeding/assertions shell out to `scripts/imap-fixture/imapctl.py`
/// (stdlib python3), located from this source file's compile-time path — the
/// suite runs on the machine it was built on, which is what a local harness is.
enum IMAPFixture {
    static let host = "127.0.0.1"
    static let username = "vireo"
    static let password = "vireopass"

    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["VIREO_IMAP_FIXTURE"] == "1"
    }

    static var port: UInt16 {
        UInt16(ProcessInfo.processInfo.environment["VIREO_FIXTURE_PORT"] ?? "") ?? 10143
    }

    static let skipMessage =
        "IMAP fixture not running — run via scripts/integration-test.sh " +
        "(or start it with --server and set VIREO_IMAP_FIXTURE=1)"

    /// repo/VireoTests/Integration/IMAPFixture.swift → repo
    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Integration
            .deletingLastPathComponent()   // VireoTests
            .deletingLastPathComponent()   // repo
    }

    /// A fresh client aimed at the fixture (plaintext localhost).
    static func client() -> IMAPClient {
        IMAPClient(host: host, port: port, useTLS: false)
    }

    static var auth: SMTPClient.Auth { .login(password: password) }

    /// Unique Message-ID / mailbox suffix so each test owns its server state —
    /// the fixture server is shared across the suite, hermeticity comes from
    /// never touching another test's names.
    static func uniqueID(_ prefix: String) -> String {
        "\(prefix)-\(UUID().uuidString.lowercased().prefix(8))"
    }

    /// Run `imapctl.py <args>`, returning trimmed stdout. Throws (failing the
    /// test) on a non-zero exit, with stderr in the message.
    @discardableResult
    static func imapctl(_ args: String...) throws -> String { try imapctl(args) }

    /// Array-argument variant — for callers that build argument lists (E2EHarness).
    @discardableResult
    static func imapctl(_ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let script = repoRoot.appendingPathComponent("scripts/imap-fixture/imapctl.py").path
        process.arguments = ["python3", script] + args
        var env = ProcessInfo.processInfo.environment
        env["VIREO_FIXTURE_PORT"] = String(port)
        process.environment = env
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "IMAPFixture", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey:
                    "imapctl \(args.joined(separator: " ")) failed: \(String(decoding: stderr, as: UTF8.self))"
            ])
        }
        return String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A deterministic RFC822 message for APPEND round-trips.
    static func rfc822(messageID: String, subject: String, body: String) -> String {
        [
            "From: Vireo Tester <vireo@vireo.test>",
            "To: someone@vireo.test",
            "Subject: \(subject)",
            "Date: Tue, 03 Jun 2025 10:00:00 +0000",
            "Message-ID: <\(messageID)>",
            "MIME-Version: 1.0",
            "Content-Type: text/plain; charset=utf-8",
            "",
            body,
            ""
        ].joined(separator: "\r\n")
    }
}
