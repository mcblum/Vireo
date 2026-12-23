import Network
import XCTest
@testable import Vireo

/// The shared read/write deadline under `IMAPClient` and `SMTPClient`
/// (`NWConnection+Deadline.swift`), pinned at the primitive. The clients'
/// own dialogues are in `IMAPResponseTimeoutTests` and `SMTPDialogueTests`.
///
/// Timing note (TESTING.md ▸ No test may depend on timing): the silent-peer
/// test asserts only WHICH error ends the wait, which is the same at any host
/// speed; the answering-peer tests use a deadline four times the script
/// watchdog (`runScript`, 15s), so it can never be what ends a passing run.
final class IODeadlineTests: XCTestCase {

    private struct Silent: Error {}
    private struct Closed: Error {}

    private static func connect(to server: ScriptedServer) -> NWConnection {
        let connection = NWConnection(host: "127.0.0.1",
                                      port: NWEndpoint.Port(rawValue: server.port)!, using: .tcp)
        connection.start(queue: .global())
        return connection
    }

    func testReceiveThrowsTheTimeoutErrorWhenThePeerStaysSilent() async throws {
        try await runScript { server in
            let connection = Self.connect(to: server)
            defer { connection.cancel() }
            await server.accept()
            do {
                _ = try await connection.receive(within: 1, timeoutError: Silent(), closedError: Closed())
                XCTFail("a read from a silent peer must throw, not return")
            } catch {
                XCTAssertTrue(error is Silent, "expected the timeout error, got \(error)")
            }
        }
    }

    func testReceiveReturnsWhatArrivesInTime() async throws {
        try await runScript { server in
            let connection = Self.connect(to: server)
            defer { connection.cancel() }
            await server.accept()
            try await server.writeRaw("hello")
            let data = try await connection.receive(within: 60, timeoutError: Silent(), closedError: Closed())
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "hello")
        }
    }

    func testReceiveReportsACleanCloseAsClosed_notAsATimeout() async throws {
        try await runScript { server in
            let connection = Self.connect(to: server)
            defer { connection.cancel() }
            await server.accept()
            server.close()
            do {
                _ = try await connection.receive(within: 60, timeoutError: Silent(), closedError: Closed())
                XCTFail("a read from a closed peer must throw")
            } catch {
                XCTAssertFalse(error is Silent, "a peer that hung up is not a peer that went silent")
            }
        }
    }

    func testSendDeliversToAReadingPeer() async throws {
        try await runScript { server in
            let connection = Self.connect(to: server)
            defer { connection.cancel() }
            await server.accept()
            try await connection.send(Data("ping\r\n".utf8), within: 60, timeoutError: Silent())
            let line = try await server.readLine()
            XCTAssertEqual(line, "ping")
        }
    }

    // MARK: - Write deadline scaling (pure)

    func testSendDeadlineGrowsWithPayloadSize() {
        let base: TimeInterval = 60
        XCTAssertEqual(IODeadline.sendDeadline(byteCount: 0, base: base), base)
        // One minute's worth of bytes at the slowest tolerated upload rate
        // buys exactly one more minute.
        let oneMinuteOfBytes = Int(IODeadline.minimumUploadBytesPerSecond * 60)
        XCTAssertEqual(IODeadline.sendDeadline(byteCount: oneMinuteOfBytes, base: base), base + 60,
                       accuracy: 0.001)
        XCTAssertEqual(IODeadline.sendDeadline(byteCount: -5, base: base), base,
                       "a nonsensical size must never shorten the deadline")
    }
}
