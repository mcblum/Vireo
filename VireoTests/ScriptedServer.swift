import Foundation
import Network
import XCTest
@testable import Vireo   // Locked (the tiny thread-safe flag in Connectivity.swift)

// The scripted loopback socket used by the protocol-sequence suites
// (StartTLSProtocolTests, IdleProtocolTests) — extracted so every protocol
// dialogue test shares one harness instead of growing private copies.

/// A deterministic, pull-based TCP peer for lockstep protocol dialogues: the
/// test writes each server line and reads each client command explicitly, and
/// every byte received is recorded for no-credentials-on-the-wire asserts.
final class ScriptedServer: @unchecked Sendable {
    enum ServerError: Error { case notConnected, peerClosed }

    private let listener: NWListener
    private let lock = NSLock()
    private var connection: NWConnection?
    private var acceptCont: CheckedContinuation<Void, Never>?
    private var pending = Data()
    private var received = Data()
    private(set) var port: UInt16 = 0

    /// Everything received so far, decoded lossily for substring asserts.
    var transcript: String {
        String(decoding: receivedBytes, as: UTF8.self)
    }

    var receivedBytes: Data {
        lock.lock(); defer { lock.unlock() }
        return received
    }

    private init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    static func start() async throws -> ScriptedServer {
        let server = try ScriptedServer()
        try await server.startListening()
        return server
    }

    private func startListening() async throws {
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            self.lock.lock()
            guard self.connection == nil else { self.lock.unlock(); conn.cancel(); return }
            self.connection = conn
            let cont = self.acceptCont
            self.acceptCont = nil
            self.lock.unlock()
            conn.start(queue: .global())
            cont?.resume()
        }
        let resumed = Locked(false)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let self { self.port = self.listener.port?.rawValue ?? 0 }
                    if resumed.swap(true) == false { cont.resume() }
                case .failed(let error):
                    if resumed.swap(true) == false { cont.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: .global())
        }
    }

    /// Wait for the client's TCP connect.
    func accept() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if connection != nil { lock.unlock(); cont.resume(); return }
            acceptCont = cont
            lock.unlock()
        }
    }

    func readLine() async throws -> String {
        while true {
            lock.lock()
            if let r = pending.firstRange(of: Data("\r\n".utf8)) {
                let line = String(decoding: pending[pending.startIndex..<r.lowerBound], as: UTF8.self)
                pending.removeSubrange(pending.startIndex..<r.upperBound)
                lock.unlock()
                return line
            }
            lock.unlock()
            try await receiveMore()
        }
    }

    func readByte() async throws -> UInt8 {
        while true {
            lock.lock()
            if let first = pending.first {
                pending.removeFirst()
                lock.unlock()
                return first
            }
            lock.unlock()
            try await receiveMore()
        }
    }

    func writeLine(_ line: String) async throws {
        try await writeRaw(line + "\r\n")
    }

    /// Send exact bytes with no CRLF added — for pinning single-segment
    /// multiline replies and mid-line fragmentation (real servers deliver
    /// both; iCloud sends its whole EHLO block in one segment).
    func writeRaw(_ raw: String) async throws {
        guard let connection = currentConnection() else { throw ServerError.notConnected }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(raw.utf8), completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    /// Send a reply the client is NOT obliged to read — the response to a
    /// command the peer fire-and-forgets (LOGOUT: the client may close the
    /// socket without waiting for BYE, and IdleEngine does exactly that).
    /// The peer winning that race manifests here as EPIPE/ECONNRESET on the
    /// send; that is the dialogue ending the LEGAL way, not a script failure
    /// (flaked on the CI runner 2026-07-31 — the runner's timing lets the
    /// close land first far more often than local). Every other error still
    /// throws; use writeLine everywhere the client reads the reply.
    func writeUnread(_ line: String) async throws {
        do { try await writeLine(line) }
        catch let error as NWError {
            guard case .posix(let code) = error,
                  code == .EPIPE || code == .ECONNRESET || code == .ECANCELED else { throw error }
        }
    }

    /// Read exactly `count` bytes, accumulating across TCP segments.
    func read(count: Int) async throws -> Data {
        while true {
            lock.lock()
            if pending.count >= count {
                let chunk = Data(pending.prefix(count))
                pending.removeFirst(count)
                lock.unlock()
                return chunk
            }
            lock.unlock()
            try await receiveMore()
        }
    }

    /// Record whatever else arrives until the peer closes (so post-failure
    /// asserts see the complete transcript).
    func drainUntilClosed() async {
        while true {
            do { try await receiveMore() } catch { return }
        }
    }

    func close() {
        lock.lock()
        let conn = connection
        let cont = acceptCont
        acceptCont = nil
        lock.unlock()
        cont?.resume()          // a wedged accept() unblocks (the body then fails fast)
        conn?.cancel()
        listener.cancel()
    }

    private func currentConnection() -> NWConnection? {
        lock.lock(); defer { lock.unlock() }
        return connection
    }

    private func receiveMore() async throws {
        guard let connection = currentConnection() else { throw ServerError.notConnected }
        let chunk: Data = try await withCheckedThrowingContinuation { cont in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let error { cont.resume(throwing: error); return }
                if let data, !data.isEmpty { cont.resume(returning: data); return }
                if isComplete { cont.resume(throwing: ServerError.peerClosed); return }
                cont.resume(returning: Data())
            }
        }
        lock.lock()
        pending.append(chunk)
        received.append(chunk)
        lock.unlock()
    }
}

// MARK: - Watchdog

struct ScriptTimedOut: Error {}

/// Run one scripted dialogue with a deadline. Task cancellation can't
/// interrupt an NWConnection continuation, so on timeout the server is closed
/// — that errors every wedged socket await (server- and client-side, since the
/// peer drops) and lets the body task finish instead of hanging the suite.
func runScript(_ seconds: Double = 15,
               _ body: @escaping @Sendable (ScriptedServer) async throws -> Void) async throws {
    let server = try await ScriptedServer.start()
    defer { server.close() }
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await body(server) }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            server.close()
            throw ScriptTimedOut()
        }
        defer { group.cancelAll() }
        try await group.next()
    }
}
