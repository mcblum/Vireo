import XCTest
@testable import Vireo

/// Review finding (2026-12-23, round 3): the post-sync reconcile resolves one
/// account's stranded messages with a server search PER MESSAGE, and finishes
/// no step until the whole account is done. A big batch on a slow server is
/// healthy for longer than the stall threshold, so the leaves report signs of
/// life themselves (`SyncLiveness`). These pin the leaf half: every server
/// reply inside a pass is a pulse, and outside a pass it is nothing.
///
/// No timing: the client's pulses are counted after `move` has returned, and
/// the scripted server only ever speaks in answer to a command.
final class SyncLivenessTests: XCTestCase {

    private static let messageCount = 5

    /// Answer every command the move sends, one `* SEARCH` hit per search,
    /// until the move itself is acknowledged. Returns the searches seen.
    private static func answerMove(on server: ScriptedServer) async throws -> Int {
        await server.accept()
        try await server.writeLine("* OK ready")
        var searches = 0
        while true {
            let line = try await server.readLine()
            let tag = String(line.prefix { $0 != " " })
            if line.contains("UID SEARCH") {
                searches += 1
                try await server.writeLine("* SEARCH \(searches)")
            }
            try await server.writeLine("\(tag) OK done")
            if line.contains("UID MOVE") { return searches }
        }
    }

    private static func locations() -> [(folder: String, messageID: String)] {
        (1...messageCount).map { (folder: "INBOX", messageID: "m\($0)@example.com") }
    }

    private static func client(port: UInt16) -> IMAPClient {
        IMAPClient(host: "127.0.0.1", port: port, security: .plaintext, connectTimeout: 5, ioTimeout: 30)
    }

    func testEveryServerReplyInsideAPassIsAPulse() async throws {
        try await runScript { server in
            let heartbeat = SyncHeartbeat()
            let client = Self.client(port: server.port)
            async let moved = SyncLiveness.$heartbeat.withValue(heartbeat) {
                try await client.move(locations: Self.locations(), toMailbox: "Junk",
                                      username: "user@example.com", auth: .login(password: "pw"))
            }
            let searches = try await Self.answerMove(on: server)
            let unresolved = try await moved
            XCTAssertTrue(unresolved.isEmpty, "every search was answered with a hit")
            XCTAssertEqual(searches, Self.messageCount, "one server search per message")
            // Two lines per search (the hit and the tagged OK): the batch
            // pulsed all the way through, not just at its edges.
            // (The other lines — greeting, LOGIN, SELECT, CAPABILITY, the
            // move — number five at most, so this cannot pass without them.)
            XCTAssertGreaterThanOrEqual(heartbeat.beats, searches * 2)
        }
    }

    /// Outside a pass — a user's own move, an account check — a pulse must
    /// feed nobody's watchdog.
    func testPulseCountsOnlyWhereAHeartbeatIsBound() {
        let heartbeat = SyncHeartbeat()
        SyncLiveness.pulse()
        XCTAssertEqual(heartbeat.beats, 0, "no pass, no pulse")
        SyncLiveness.$heartbeat.withValue(heartbeat) {
            SyncLiveness.pulse()
            SyncLiveness.pulse()
        }
        XCTAssertEqual(heartbeat.beats, 2)
        SyncLiveness.pulse()
        XCTAssertEqual(heartbeat.beats, 2, "the binding ends with the pass")
    }
}
