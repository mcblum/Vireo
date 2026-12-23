import XCTest
@testable import Vireo

/// The stalled-sync bug (2026-12-22): the connect deadline covered only
/// establishment. Once a session was up, a server that went silent — the Mac
/// slept mid-dialogue and the peer's goodbye never arrived — left the read
/// parked forever. The post-sync spam reconcile awaited that read on the
/// serial sync chain, so every later sync queued behind it: 26 hours of no
/// mail, ended only by relaunching. These tests pin the fix: a silent server
/// must surface as a THROWN `responseTimeout`, never a hang.
///
/// Timing note (TESTING.md ▸ No test may depend on timing): each silent-server
/// script tolerates its own prelude failing (`try?`). On a host slow enough
/// that the client's short deadline fires before the prelude finishes, the
/// client still ends in the same `responseTimeout` — the outcome asserted is
/// identical at any speed. The only wait is the deadline itself.
final class IMAPResponseTimeoutTests: XCTestCase {

    private static func plaintextClient(port: UInt16, ioTimeout: TimeInterval) -> IMAPClient {
        IMAPClient(host: "127.0.0.1", port: port, security: .plaintext,
                   connectTimeout: 5, ioTimeout: ioTimeout)
    }

    private static func assertResponseTimeout(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case IMAPClient.IMAPError.responseTimeout = error else {
            XCTFail("expected responseTimeout, got \(error)", file: file, line: line)
            return
        }
    }

    /// The field case exactly: a move (what the spam reconcile runs) on a
    /// session that authenticated fine, after which the server never speaks
    /// again.
    func testMoveThrowsWhenServerGoesSilentAfterLogin() async throws {
        try await runScript { server in
            let client = Self.plaintextClient(port: server.port, ioTimeout: 1)
            async let move = client.move(locations: [(folder: "INBOX", messageID: "stuck@example.com")],
                                         toMailbox: "Junk", username: "user@example.com",
                                         auth: .login(password: "pw"))
            await server.accept()
            try? await server.writeLine("* OK ready")
            _ = try? await server.readLine()                 // t1 LOGIN
            try? await server.writeLine("t1 OK logged in")
            // …and then nothing. Every later command goes unanswered.
            do {
                _ = try await move
                XCTFail("a move against a silent server must throw, not succeed")
            } catch {
                Self.assertResponseTimeout(error)
            }
        }
    }

    /// Silence straight after the greeting: the very first reply never comes.
    func testVerifyThrowsWhenServerNeverAnswersLogin() async throws {
        try await runScript { server in
            let client = Self.plaintextClient(port: server.port, ioTimeout: 1)
            async let verify: Void = client.verify(username: "user@example.com",
                                                   auth: .login(password: "pw"))
            await server.accept()
            try? await server.writeLine("* OK ready")
            do {
                try await verify
                XCTFail("verify against a silent server must throw, not succeed")
            } catch {
                Self.assertResponseTimeout(error)
            }
        }
    }

    /// The deadline is armed on every exchange — a server that answers must
    /// be unaffected by it.
    func testVerifySucceedsAgainstAnAnsweringServer() async throws {
        try await runScript { server in
            let client = Self.plaintextClient(port: server.port, ioTimeout: 30)
            async let verify: Void = client.verify(username: "user@example.com",
                                                   auth: .login(password: "pw"))
            await server.accept()
            try await server.writeLine("* OK ready")
            let login = try await server.readLine()
            XCTAssertTrue(login.hasPrefix("a1 LOGIN "), "unexpected first command: \(login)")
            try await server.writeLine("a1 OK logged in")
            let logout = try await server.readLine()
            XCTAssertEqual(logout, "a2 LOGOUT")
            try await verify
        }
    }

    // MARK: - Pure pieces

    func testResponseTimeoutErrorDescribesHost() {
        let error = IMAPClient.IMAPError.responseTimeout("box.example.com")
        XCTAssertTrue(error.localizedDescription.contains("box.example.com"))
        XCTAssertTrue(error.localizedDescription.contains("stopped responding"))
    }
}
