import XCTest
import Network
@testable import Vireo

/// IMAP IDLE protocol-sequence tests against the same scripted in-process
/// socket the STARTTLS suite uses (ScriptedServer). They pin the exact
/// dialogue an IdleEngine session speaks — handshake through IDLE, untagged
/// server pushes ringing the doorbell callback, the DONE/re-IDLE cycle, and
/// the capability-absent fallback that keeps polling-only servers on the
/// timer. `.plaintext` security exists exactly for this scripted-localhost
/// harness (the STARTTLS suite already pins the upgrade path byte-for-byte).
final class IdleProtocolTests: XCTestCase {

    /// Thread-safe doorbell counter — `onMailboxChange` fires on the
    /// connection's queue.
    private final class Bell: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func ring() { lock.lock(); count += 1; lock.unlock() }
        var rings: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    private static func session(port: UInt16, reIdleInterval: TimeInterval = 25 * 60) -> IMAPIdleSession {
        IMAPIdleSession(host: "127.0.0.1", port: port, security: .plaintext,
                        username: "vireo", auth: .login(password: "vireopass"),
                        label: "test@example.com",
                        reIdleInterval: reIdleInterval, connectTimeout: 2)
    }

    /// Drive the shared handshake: greeting → LOGIN → CAPABILITY (with IDLE
    /// unless withheld) → EXAMINE INBOX. Returns nothing; the caller continues
    /// the script from the IDLE command.
    private static func handshake(_ server: ScriptedServer, advertiseIDLE: Bool = true) async throws {
        await server.accept()
        try await server.writeLine("* OK IMAP4rev1 Service Ready")
        let login = try await server.readLine()
        XCTAssertTrue(login.hasSuffix("LOGIN \"vireo\" \"vireopass\""), "unexpected: \(login)")
        try await server.writeLine("\(tag(of: login)) OK logged in")
        let capability = try await server.readLine()
        XCTAssertTrue(capability.hasSuffix("CAPABILITY"), "unexpected: \(capability)")
        try await server.writeLine("* CAPABILITY IMAP4rev1\(advertiseIDLE ? " IDLE" : "") NAMESPACE")
        try await server.writeLine("\(tag(of: capability)) OK done")
        guard advertiseIDLE else { return }
        let examine = try await server.readLine()
        XCTAssertTrue(examine.hasSuffix("EXAMINE INBOX"), "read-only EXAMINE, never SELECT: \(examine)")
        try await server.writeLine("* 3 EXISTS")     // baseline — must NOT ring the bell
        try await server.writeLine("* 0 RECENT")
        try await server.writeLine("\(tag(of: examine)) OK [READ-ONLY] EXAMINE completed")
    }

    private static func tag(of line: String) -> String {
        String(line.split(separator: " ").first ?? "")
    }

    private static func poll(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition not met within \(timeout)s")
    }

    // MARK: - Tests

    func test_idleHandshake_untaggedChangesMidIdle_ringTheBell() async throws {
        try await runScript { server in
            let bell = Bell()
            let session = Self.session(port: server.port)
            let runner = Task { try await session.run(onMailboxChange: { bell.ring() }) }
            try await Self.handshake(server)
            let idle = try await server.readLine()
            XCTAssertTrue(idle.hasSuffix("IDLE"), "unexpected: \(idle)")
            try await server.writeLine("+ idling")
            // The EXAMINE baseline (3 EXISTS) was consumed before IDLE was
            // even issued — it is current state, not new mail.
            XCTAssertEqual(bell.rings, 0, "the EXAMINE baseline must not ring the bell")
            try await server.writeLine("* 4 EXISTS")               // new mail pushed mid-IDLE
            try await Self.poll { bell.rings == 1 }
            try await server.writeLine("* 2 EXPUNGE")              // a removal also rings
            try await server.writeLine("* 1 FETCH (FLAGS (\\Seen))") // …and a flag change
            try await Self.poll { bell.rings == 3 }
            server.close()
            runner.cancel()
            do { _ = try await runner.value } catch {}   // connection torn down by the script
        }
    }

    func test_doneReIdleCycle_reissuesInsideTheWindow() async throws {
        try await runScript { server in
            let bell = Bell()
            let session = Self.session(port: server.port, reIdleInterval: 0.4)
            let runner = Task { try await session.run(onMailboxChange: { bell.ring() }) }
            try await Self.handshake(server)
            let idle = try await server.readLine()
            XCTAssertTrue(idle.hasSuffix("IDLE"))
            try await server.writeLine("+ idling")
            // ~0.4s later the client must end the command per RFC 2177…
            let done = try await server.readLine()
            XCTAssertEqual(done, "DONE", "the re-IDLE window must end with a bare DONE")
            try await server.writeLine("\(Self.tag(of: idle)) OK IDLE terminated")
            // …and immediately re-issue a fresh IDLE on the same session.
            let idle2 = try await server.readLine()
            XCTAssertTrue(idle2.hasSuffix("IDLE"), "a fresh IDLE must follow the DONE: \(idle2)")
            XCTAssertNotEqual(Self.tag(of: idle2), Self.tag(of: idle), "each IDLE gets its own tag")
            try await server.writeLine("+ idling")
            try await server.writeLine("* 5 EXISTS")   // pushes still ring after the re-IDLE
            try await Self.poll { bell.rings == 1 }
            server.close()
            runner.cancel()
            do { _ = try await runner.value } catch {}
        }
    }

    func test_capabilityWithoutIDLE_logsOutAndStaysOnPolling() async throws {
        try await runScript { server in
            let session = Self.session(port: server.port)
            let runner = Task {
                try await session.run(onMailboxChange: { XCTFail("no pushes possible without IDLE") })
            }
            try await Self.handshake(server, advertiseIDLE: false)
            // The client must give up politely: LOGOUT, never a blind IDLE.
            let logout = try await server.readLine()
            XCTAssertTrue(logout.hasSuffix("LOGOUT"), "unexpected: \(logout)")
            // The client fire-and-forgets LOGOUT (send, then throw — it never
            // reads the reply), so it may close before these arrive. writeUnread
            // tolerates losing that race; writeLine here flaked CI with EPIPE.
            try await server.writeUnread("* BYE so long")
            try await server.writeUnread("\(Self.tag(of: logout)) OK bye")
            server.close()
            do {
                _ = try await runner.value
                XCTFail("a server without IDLE must surface .idleUnsupported")
            } catch let error as IMAPIdleSession.SessionError {
                guard case .idleUnsupported = error else {
                    return XCTFail("expected idleUnsupported, got \(error)")
                }
            }
            XCTAssertFalse(server.transcript.contains(" IDLE"),
                           "the client must never IDLE against a server that doesn't advertise it")
            XCTAssertFalse(server.transcript.contains("EXAMINE"),
                           "no mailbox is opened when IDLE is unavailable")
        }
    }

    func test_starttlsIdleSession_upgradesInPlace_beforeAnyCredential() async throws {
        try await runScript { server in
            let session = IMAPIdleSession(host: "127.0.0.1", port: server.port,
                                          security: .starttls,
                                          username: "vireo", auth: .login(password: "vireopass"),
                                          label: "test@example.com", connectTimeout: 2)
            let runner = Task { try await session.run(onMailboxChange: { XCTFail("session never establishes") }) }
            await server.accept()
            try await server.writeLine("* OK IMAP4rev1 Service Ready")
            let command = try await server.readLine()
            XCTAssertEqual(command, "stls STARTTLS", "STARTTLS must be the FIRST command — before LOGIN")
            try await server.writeLine("stls OK Begin TLS negotiation now")
            // The next byte on the same socket must open a TLS record (0x16 =
            // handshake, the ClientHello). This is also the proof that the
            // session populated the establishment slot: with the slot empty
            // the framer FAILS CLOSED and no TLS attempt ever happens.
            let firstUpgradedByte = try await server.readByte()
            XCTAssertEqual(firstUpgradedByte, 0x16, "the upgrade engages in place, on the same socket")
            server.close()
            do {
                _ = try await runner.value
                XCTFail("must fail against a scripted peer that can't complete TLS")
            } catch {}
            // The gate must be RELEASED on the failure path too — the STARTTLS
            // suite runs in this same process; a wedged FIFO gate would hang it.
            XCTAssertFalse(server.transcript.contains("LOGIN"), "no credentials on the plaintext channel")
            XCTAssertFalse(server.transcript.contains("vireopass"))
        }
    }

    func test_connectionDrop_surfacesAsThrow_forTheEnginesBackoff() async throws {
        try await runScript { server in
            let bell = Bell()
            let session = Self.session(port: server.port)
            let runner = Task { try await session.run(onMailboxChange: { bell.ring() }) }
            try await Self.handshake(server)
            let idle = try await server.readLine()
            XCTAssertTrue(idle.hasSuffix("IDLE"))
            try await server.writeLine("+ idling")
            try await server.writeLine("* 4 EXISTS")
            try await Self.poll { bell.rings == 1 }
            server.close()   // the server vanishes mid-IDLE
            do {
                _ = try await runner.value
                XCTFail("a dropped connection must throw — that's the engine's reconnect signal")
            } catch is IMAPIdleSession.SessionError {
                // connectionClosed (or notViable) — either is a reconnect signal
            } catch {
                // NWError from the torn-down socket is equally valid
            }
        }
    }
}
