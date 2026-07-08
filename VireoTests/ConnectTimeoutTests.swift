import XCTest
@testable import Vireo

/// The stuck-spam bug (2026-07-06): an unreachable IMAP host parks NWConnection
/// in `.waiting` forever — the server move neither succeeded nor failed, so
/// spam-tagged mail silently stayed in INBOX on the server. These tests pin the
/// fix: a connect attempt against an unroutable host must THROW within the
/// deadline instead of hanging.
final class ConnectTimeoutTests: XCTestCase {

    /// RFC 5737 TEST-NET-1 — guaranteed never routable on the public internet.
    private let unroutableHost = "192.0.2.1"

    func testIMAPConnectToUnroutableHostThrowsWithinDeadline() async {
        let client = IMAPClient(host: unroutableHost, port: 993, connectTimeout: 2)
        let began = Date()
        do {
            try await client.verify(username: "x", auth: .login(password: "y"))
            XCTFail("connect to an unroutable host should not succeed")
        } catch {
            // Thrown is the point — timeout or a fast route failure both count.
        }
        // Generous ceiling: the old code hung forever; the fix must return in
        // roughly the 2s deadline (slack for slow CI).
        XCTAssertLessThan(Date().timeIntervalSince(began), 10,
                          "connect must fail within the deadline, not hang")
    }

    func testConnectTimeoutErrorDescribesHost() {
        let e = IMAPClient.IMAPError.connectTimeout("box.example.com")
        XCTAssertTrue(e.localizedDescription.contains("box.example.com"))
    }
}
