import XCTest
@testable import Vireo

/// The LAN-blip retry (recurring field find: at launch, a dozen simultaneous
/// connections to the home mail server sporadically get "No route to host"
/// while the server is UP — IDLE reconnects seconds later). Pins the pure
/// pieces: which failures count as connection-class, and which channels earn
/// the one delayed retry.
final class SyncRetryTests: XCTestCase {

    private func failure(_ channel: String, raw: String) -> MbsyncRunner.ChannelFailure {
        .init(channel: channel, address: "\(channel)@example.com",
              message: MbsyncRunner.translate(stderr: raw), raw: raw)
    }

    func test_connectionClassFailuresAreTransient() {
        XCTAssertTrue(MbsyncRunner.isTransientConnectionFailure(
            stderr: "Cannot connect to box.nationalmachine.net (192.168.50.51:993): No route to host"))
        XCTAssertTrue(MbsyncRunner.isTransientConnectionFailure(stderr: "socket: Connection timed out"))
        XCTAssertTrue(MbsyncRunner.isTransientConnectionFailure(stderr: "Could not resolve host imap.example.com"))
    }

    func test_deterministicFailuresAreNotRetried() {
        // Auth, TLS, and folder-state failures re-fail identically — retrying
        // them doubles the noise and delays the honest report.
        XCTAssertFalse(MbsyncRunner.isTransientConnectionFailure(stderr: "IMAP command 'LOGIN' returned an error: AUTHENTICATIONFAILED"))
        XCTAssertFalse(MbsyncRunner.isTransientConnectionFailure(stderr: "SSL certificate verify failed"))
        XCTAssertFalse(MbsyncRunner.isTransientConnectionFailure(stderr: "UIDVALIDITY changed"))
    }

    func test_retryOnlyConnectionFailures_andOnlyWhenSomethingSucceeded() {
        let failures = [
            failure("miab_a", raw: "Cannot connect to box (192.168.50.51:993): No route to host"),
            failure("miab_b", raw: "Cannot connect to box (192.168.50.51:993): No route to host"),
            failure("broken", raw: "AUTHENTICATIONFAILED"),
        ]
        XCTAssertEqual(MbsyncRunner.connectionRetryChannels(failures: failures, anySucceeded: true),
                       ["miab_a", "miab_b"])
        // All channels down = the network/server is genuinely unreachable —
        // report immediately, no 10s stall before the status line updates.
        XCTAssertEqual(MbsyncRunner.connectionRetryChannels(failures: failures, anySucceeded: false), [])
    }
}
