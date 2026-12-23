import Foundation
import Network

/// Deadline-bounded I/O for `NWConnection`.
///
/// `receive` and `send` complete only when the transport has something to
/// report. A peer that vanishes without a FIN/RST reports nothing, ever — the
/// Mac slept mid-dialogue, a NAT entry aged out, the server dropped a session
/// whose goodbye never arrived — so an un-deadlined `await` on either parks
/// its caller forever. Field case 2026-12-22: the post-sync spam reconcile
/// opened an IMAP session during a dark wake, the machine went back to sleep,
/// and the read never returned. The sync chain is serial, so that one await
/// held every later sync for 26 hours, until the app was relaunched.
///
/// The connect deadline (`IMAPClient.start`) only covers establishment; these
/// cover every exchange after it.
///
/// The deadline counts awake time (`DispatchTime`), so a sleep in the middle
/// of an exchange doesn't expire it early — it fires once the machine has
/// been awake that long with still no answer.
enum IODeadline {
    /// The deadlines' own queue. Private and serial on purpose: the shared
    /// global queues stop running new work once enough of their threads are
    /// blocked, and a deadline that can't fire while the process is in
    /// trouble is no deadline. A private serial queue is not subject to that
    /// limit.
    private static let timerQueue = DispatchQueue(label: "vireo.io-deadline", qos: .utility)

    /// The slowest upload a write is still allowed to be. A message body
    /// (an IMAP APPEND literal, the SMTP DATA payload) is handed to the
    /// transport in one piece, so its deadline has to grow with its size —
    /// a fixed one would cut off a large attachment on a slow link.
    static let minimumUploadBytesPerSecond: Double = 16 * 1024

    /// Deadline for one write of `byteCount` bytes: the base I/O deadline plus
    /// the time the payload takes at the slowest tolerated upload rate. Pure,
    /// so tests can pin it.
    static func sendDeadline(byteCount: Int, base: TimeInterval) -> TimeInterval {
        base + Double(max(byteCount, 0)) / minimumUploadBytesPerSecond
    }

    /// Run one completion-based connection operation, failing with
    /// `timeoutError` if it hasn't completed within `seconds`.
    ///
    /// On timeout the connection is CANCELLED: a session that missed a reply
    /// is out of step with its peer and can't be reused, and cancelling makes
    /// every later operation on it fail immediately instead of waiting out a
    /// deadline each.
    static func run<T: Sendable>(on connection: NWConnection, within seconds: TimeInterval,
                                 timeoutError: Error,
                                 _ start: (@escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            // Completion and deadline race on different queues; whichever
            // flips the flag first owns the continuation.
            let settled = Locked(false)
            let expiry = DispatchWorkItem {
                guard settled.swap(true) == false else { return }
                connection.cancel()
                cont.resume(throwing: timeoutError)
            }
            timerQueue.asyncAfter(deadline: .now() + seconds, execute: expiry)
            start { result in
                guard settled.swap(true) == false else { return }
                expiry.cancel()
                cont.resume(with: result)
            }
        }
    }
}

extension NWConnection {
    /// The next chunk of bytes (possibly empty), or `timeoutError` if nothing
    /// arrives within `seconds`. `closedError` is thrown on a clean EOF.
    func receive(within seconds: TimeInterval, timeoutError: Error, closedError: Error) async throws -> Data {
        try await IODeadline.run(on: self, within: seconds, timeoutError: timeoutError) { finish in
            self.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let error { finish(.failure(error)); return }
                if let data, !data.isEmpty { finish(.success(data)); return }
                if isComplete { finish(.failure(closedError)); return }
                finish(.success(Data()))
            }
        }
    }

    /// Hand `data` to the transport, or throw `timeoutError` if it hasn't been
    /// accepted within `seconds`.
    func send(_ data: Data, within seconds: TimeInterval, timeoutError: Error) async throws {
        try await IODeadline.run(on: self, within: seconds, timeoutError: timeoutError) {
            (finish: @escaping (Result<Void, Error>) -> Void) in
            self.send(content: data, completion: .contentProcessed { error in
                if let error { finish(.failure(error)) } else { finish(.success(())) }
            })
        }
    }
}
