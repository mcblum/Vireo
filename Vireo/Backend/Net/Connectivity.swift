import Foundation
import Network

/// Lightweight TCP/TLS reachability — does a host:port complete a TLS handshake?
/// Used before saving a server (no credentials needed).
enum Connectivity {
    /// Outcome of a probe. `.blocked` (NWConnection `.waiting` or a timeout)
    /// means we couldn't even establish a path — typically the host is down, the
    /// route is missing, or macOS **Local Network** privacy is blocking us from a
    /// LAN address. `.refused` means we reached it but the connection/TLS failed.
    enum Result: Equatable { case reachable, refused, blocked }

    /// `tlsMode` matches the server's setting: implicit-TLS servers must
    /// complete a real TLS handshake to count as reachable; STARTTLS servers
    /// greet in plaintext (TLS only exists after an in-protocol upgrade this
    /// credential-free probe deliberately doesn't perform), so reachability
    /// there = the TCP connect. The full upgrade is exercised by account
    /// verification (`IMAPClient`/`SMTPClient.verify`).
    static func check(host: String, port: UInt16, tlsMode: TLSMode = .implicitTLS,
                      timeoutSeconds: Double = 6) async -> Result {
        guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else { return .blocked }
        return await withCheckedContinuation { (cont: CheckedContinuation<Result, Never>) in
            let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort,
                                    using: tlsMode == .starttls ? .tcp : .tls)
            let resumed = Locked(false)
            func finish(_ r: Result) {
                if resumed.swap(true) == false { conn.cancel(); cont.resume(returning: r) }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.reachable)
                case .failed: finish(.refused)
                // `.waiting` = no usable path (host down / no route / Local Network
                // privacy denial). Fail fast instead of hanging until the timeout.
                case .waiting: finish(.blocked)
                case .cancelled: finish(.refused)
                default: break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) { finish(.blocked) }
        }
    }

    /// Convenience: just "did it complete a handshake?"
    static func reachable(host: String, port: UInt16, timeoutSeconds: Double = 6) async -> Bool {
        await check(host: host, port: port, timeoutSeconds: timeoutSeconds) == .reachable
    }
}

/// Tiny thread-safe flag.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    /// Set and return the previous value.
    func swap(_ new: Value) -> Value { lock.lock(); defer { lock.unlock() }; let old = value; value = new; return old }
    /// Run a mutation under the lock.
    func mutate(_ body: (inout Value) -> Void) { lock.lock(); defer { lock.unlock() }; body(&value) }
}
