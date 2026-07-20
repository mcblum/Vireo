import Foundation
import Network

/// In-place STARTTLS upgrade for `NWConnection` (RFC 3207 SMTP submission,
/// RFC 2595 IMAP), shared by `SMTPClient` and `IMAPClient`.
///
/// Network.framework only allows `prependApplicationProtocol` while a framer
/// is still becoming ready, so the upgrade can't be driven by the application
/// after the connection is up. Instead the framer itself conducts the entire
/// plaintext prelude while the connection is establishing (`start` returns
/// `.willMarkReady`): it reads the server greeting, negotiates STARTTLS,
/// prepends TLS above itself on the same socket, switches to pass-through,
/// and only then marks ready. This is the pattern Apple designed framers for
/// (see the nw_framer STARTTLS discussion, developer.apple.com/forums/thread/129962).
///
/// Security invariants (SECURITY.md §1):
/// - The `NWConnection` reports `.ready` ONLY after TLS is established, so
///   the application cannot send a single byte — let alone credentials — on
///   the plaintext channel, by construction. There is no plaintext-auth
///   fallback: a server that doesn't offer STARTTLS, refuses it, or violates
///   the prelude fails the connection (`markFailed`).
/// - The TLS options are stock `NWProtocolTLS.Options()` — default certificate
///   chain + hostname validation against the system trust store. No verify
///   block is installed, ever. `sec_protocol_options_set_tls_server_name`
///   pins the hostname the certificate must match (published by the
///   establishing client — see `beginEstablishment`; the framer's own
///   `remote` endpoint is the RESOLVED IP, which broke iCloud live), and
///   provides SNI.
/// - Bytes an attacker injects after the server's "go ahead" (the classic
///   STARTTLS-injection attack) are never interpreted as protected data: the
///   framer consumes exactly through the final prelude CRLF, so leftovers are
///   fed to the TLS handshake, which fails on them.
enum StartTLS {
    /// Connection parameters for an SMTP submission server that greets in
    /// plaintext and upgrades via STARTTLS (RFC 3207).
    static func smtpParameters() -> NWParameters { parameters(SMTPStartTLSFramer.definition) }

    /// Connection parameters for an IMAP server that upgrades via STARTTLS
    /// (RFC 2595).
    static func imapParameters() -> NWParameters { parameters(IMAPStartTLSFramer.definition) }

    private static func parameters(_ definition: NWProtocolFramer.Definition) -> NWParameters {
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols
            .insert(NWProtocolFramer.Options(definition: definition), at: 0)
        return params
    }

    /// Did a connection failure come from the framer refusing the negotiation
    /// (server lacks/refuses STARTTLS or broke the prelude)? Lets the clients
    /// surface a "no credentials were sent" message instead of a bare errno.
    static func isNegotiationFailure(_ error: Error) -> Bool {
        guard let nwError = error as? NWError, case .posix(let code) = nwError else { return false }
        return code == .EPROTONOSUPPORT || code == .EPROTO
    }

    /// A deterministic TLS-layer failure (e.g. the trust store rejected the
    /// server's certificate — errSSLBadCert −9808). NWConnection parks these
    /// in `.waiting` and retries forever; a rejected cert won't get better,
    /// so the clients fail fast with the real cause instead of burning the
    /// connect deadline into a generic "couldn't reach" (the exact symptom
    /// of the 2026-07 iCloud field failure).
    static func isTLSFailure(_ error: Error) -> Bool {
        guard let nwError = error as? NWError, case .tls = nwError else { return false }
        return true
    }

    // MARK: - Server-name handoff (the establishment slot)

    /// Why a slot instead of per-connection context: Network.framework gives
    /// a framer instance no channel to per-connection data — `framer.options`
    /// and `framer.parameters` return fresh wrapper objects (identity-keyed
    /// maps can't work), app messages don't reach `handleOutput` before the
    /// connection is ready, and `framer.remote` reports the RESOLVED IP, not
    /// the configured hostname. That last one was a live bug (2026-07): the
    /// framer pinned SNI/validation to "17.56.9.36", Apple's certificate
    /// doesn't cover its IPs, the handshake died with errSSLBadCert (−9808),
    /// and NWConnection retried in `.waiting` until the client's deadline
    /// surfaced it as "connection timed out".
    ///
    /// So STARTTLS establishment is globally serialized: `beginEstablishment`
    /// takes an async gate and publishes the hostname; every framer instance
    /// created while it is held — including parallel Happy-Eyeballs attempts,
    /// which all belong to the one establishing connection — reads the same
    /// value; `endEstablishment` clears it and admits the next connection.
    /// The serialized window is one connection establishment (a few hundred
    /// ms; bounded by the client's connect deadline), and only STARTTLS-mode
    /// connections pay it. A framer that finds the slot empty fails closed
    /// (see `StartTLSFramer.upgrade`).
    static func beginEstablishment(serverName: String) async {
        await establishmentGate.acquire()
        slotLock.lock()
        currentServerName = serverName
        slotLock.unlock()
    }

    /// Balance every `beginEstablishment` on ALL exit paths. The clients'
    /// `establish` helpers guarantee this — establishment always resolves
    /// (ready, failed, or the connect deadline).
    static func endEstablishment() async {
        slotLock.lock()
        currentServerName = nil
        slotLock.unlock()
        await establishmentGate.release()
    }

    /// Read by framer instances (synchronous callbacks — hence a lock, not an
    /// actor). nil = no establishment in flight → the framer fails closed.
    static func establishingServerName() -> String? {
        slotLock.lock()
        defer { slotLock.unlock() }
        return currentServerName
    }

    private static let slotLock = NSLock()
    nonisolated(unsafe) private static var currentServerName: String?
    private static let establishmentGate = EstablishmentGate()
}

/// Async mutex serializing STARTTLS connection establishments (FIFO).
private actor EstablishmentGate {
    private var isHeld = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !isHeld { isHeld = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { isHeld = false } else { waiters.removeFirst().resume() }
    }
}

/// Base framer: line-based prelude plumbing (read reply lines, write command
/// lines, upgrade, fail). Subclasses implement one protocol's state machine
/// in `step(line:framer:)`. Never instantiated directly.
class StartTLSFramer: NWProtocolFramerImplementation {
    class var label: String { "Vireo.StartTLS" }

    /// Prelude reply lines are short; anything longer with no CRLF is hostile.
    private static let maxLineLength = 4096
    /// An EHLO capability list is a dozen lines; hundreds is an attack.
    private static let maxLines = 64

    private var linesSeen = 0
    private var upgraded = false
    private var didFail = false
    private var finished: Bool { upgraded || didFail }

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while !finished {
            let parsed = nextLine(framer)
            if let line = parsed.line {
                linesSeen += 1
                guard linesSeen <= Self.maxLines else { fail(framer); break }
                step(line: line, framer: framer)
                continue
            }
            if parsed.buffered == 0 {
                // parseInput couldn't meet the floor — everything received so
                // far is short of a full line. Yield; new input re-invokes us.
                return finished ? 0 : minimumParse
            }
            // The floor was met but still no CRLF. More bytes may ALREADY be
            // buffered beyond the delivered window — parseInput hands over
            // exactly the floor, and a plain return here is NOT re-invoked
            // for already-buffered bytes (observed live via the probe
            // harness) — so retry immediately with the floor `nextLine` just
            // raised, until the line completes or delivery falls short.
        }
        return 0
    }

    /// Advance the protocol's state machine by one server reply line —
    /// subclass point. The base implementation fails closed.
    func step(line: String, framer: NWProtocolFramer.Instance) { fail(framer) }

    /// Application data can't legally arrive before the connection is ready,
    /// and after the upgrade the framer is fully passed-through (this handler
    /// no longer runs). TLS's own records between prepend and pass-through
    /// are relayed; anything else is dropped — nothing application-level may
    /// travel the plaintext channel.
    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message,
                      messageLength: Int, isComplete: Bool) {
        if upgraded { try? framer.writeOutputNoCopy(length: messageLength) }
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}

    // MARK: - Helpers for subclasses

    /// Send one plaintext prelude command (CRLF appended).
    func writeLine(_ line: String, framer: NWProtocolFramer.Instance) {
        framer.writeOutput(data: Data((line + "\r\n").utf8))
    }

    /// The server agreed — insert TLS above this framer on the same socket,
    /// step out of the data path, and let the connection become ready (which
    /// happens only once the TLS handshake completes against a validated
    /// certificate). Consumed input stops at the final prelude CRLF, so any
    /// pipelined plaintext an attacker smuggled in flows into the handshake
    /// and breaks it — fail closed.
    func upgrade(framer: NWProtocolFramer.Instance) {
        guard !finished else { return }
        // The hostname comes from the establishment slot, NOT framer.remote —
        // remote is the resolved IP (live iCloud failure: SNI/validation
        // pinned to "17.56.9.36" → errSSLBadCert). Slot empty = the caller
        // didn't establish through beginEstablishment → fail closed.
        guard let serverName = StartTLS.establishingServerName() else { return fail(framer) }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, serverName)
        do {
            try framer.prependApplicationProtocol(options: tls)
        } catch {
            return fail(framer)
        }
        upgraded = true
        framer.passThroughInput()
        framer.passThroughOutput()
        framer.markReady()
    }

    /// FAIL CLOSED — the connection dies; it must never continue in plaintext.
    /// `.EPROTONOSUPPORT` = the server lacks/refuses STARTTLS (the clients map
    /// it to a friendly message); `.EPROTO` = prelude violation.
    func fail(_ framer: NWProtocolFramer.Instance, _ code: POSIXErrorCode = .EPROTO) {
        guard !finished else { return }
        didFail = true
        framer.markFailed(error: .posix(code))
    }

    /// Coalescing floor for the next parse. `parseInput` only merges the
    /// underlying receive buffers when `minimumIncompleteLength` forces it —
    /// with a floor of 1 it re-delivers the SAME first chunk forever, so a
    /// reply fragmented mid-line parked the prelude until the connect
    /// deadline (observed live via the probe harness; pinned by the
    /// fragmented-greeting regression test). After a fragment with no CRLF,
    /// the next parse demands at least one byte more than that fragment.
    private var minimumParse = 1

    /// Pull one CRLF-terminated line, consuming exactly through its CRLF.
    /// `line` nil = incomplete; `buffered` is the partial fragment's size so
    /// `handleInput` can request a re-invoke at `buffered + 1` bytes.
    private func nextLine(_ framer: NWProtocolFramer.Instance) -> (line: String?, buffered: Int) {
        var line: String?
        var buffered = 0
        var overlong = false
        _ = framer.parseInput(minimumIncompleteLength: min(minimumParse, Self.maxLineLength),
                              maximumLength: Self.maxLineLength) { buffer, _ in
            guard let buffer, !buffer.isEmpty, let base = buffer.baseAddress else { return 0 }
            let data = Data(bytes: base, count: buffer.count)
            guard let crlf = data.firstRange(of: Data("\r\n".utf8)) else {
                buffered = data.count
                overlong = data.count >= Self.maxLineLength
                return 0
            }
            line = String(decoding: data[..<crlf.lowerBound], as: UTF8.self)
            return crlf.upperBound
        }
        if line != nil { minimumParse = 1 }
        else if buffered > 0 { minimumParse = buffered + 1 }
        if overlong { fail(framer) }
        return (line, buffered)
    }

}

/// RFC 3207: greeting → EHLO → capability check → STARTTLS → 220 → upgrade.
final class SMTPStartTLSFramer: StartTLSFramer {
    override class var label: String { "Vireo.StartTLS.SMTP" }
    static let definition = NWProtocolFramer.Definition(implementation: SMTPStartTLSFramer.self)

    private enum Phase { case greeting, ehlo, starttls }
    private var phase = Phase.greeting
    private var capabilities: [String] = []

    override func step(line: String, framer: NWProtocolFramer.Instance) {
        switch phase {
        case .greeting:
            guard line.hasPrefix("220") else { return fail(framer) }
            guard !line.hasPrefix("220-") else { return }         // multi-line greeting
            writeLine("EHLO Vireo", framer: framer)
            phase = .ehlo
        case .ehlo:
            guard line.hasPrefix("250") else { return fail(framer) }
            capabilities.append(line)
            guard !line.hasPrefix("250-") else { return }         // more capability lines
            // A server (or a MITM stripping the capability) that doesn't
            // offer STARTTLS gets a failed connection, not a plaintext AUTH.
            guard Self.advertisesSTARTTLS(capabilities) else { return fail(framer, .EPROTONOSUPPORT) }
            writeLine("STARTTLS", framer: framer)
            phase = .starttls
        case .starttls:
            guard line.hasPrefix("220") else { return fail(framer, .EPROTONOSUPPORT) }
            upgrade(framer: framer)
        }
    }

    /// Does an EHLO reply advertise STARTTLS ("250-STARTTLS" / "250 STARTTLS")?
    static func advertisesSTARTTLS(_ replyLines: [String]) -> Bool {
        replyLines.contains { line in
            guard line.count >= 4 else { return false }
            return line.dropFirst(4).trimmingCharacters(in: .whitespaces).uppercased() == "STARTTLS"
        }
    }
}

/// RFC 2595: greeting → STARTTLS → tagged OK → upgrade. The fixed `stls` tag
/// can't collide with the `a…`/`t…` tags the clients use after the upgrade.
final class IMAPStartTLSFramer: StartTLSFramer {
    override class var label: String { "Vireo.StartTLS.IMAP" }
    static let definition = NWProtocolFramer.Definition(implementation: IMAPStartTLSFramer.self)
    static let tag = "stls"

    private enum Phase { case greeting, starttls }
    private var phase = Phase.greeting

    override func step(line: String, framer: NWProtocolFramer.Instance) {
        switch phase {
        case .greeting:
            // Only an untagged OK may proceed. PREAUTH sessions are already
            // authenticated — STARTTLS is not permitted there (RFC 3501
            // §7.1.4) — and BYE is a rejection: fail closed.
            guard line.uppercased().hasPrefix("* OK") else { return fail(framer) }
            writeLine("\(Self.tag) STARTTLS", framer: framer)
            phase = .starttls
        case .starttls:
            guard !line.hasPrefix("* ") else { return }           // untagged chatter
            guard line.lowercased().hasPrefix("\(Self.tag) ok") else {
                return fail(framer, .EPROTONOSUPPORT)             // tagged NO/BAD
            }
            upgrade(framer: framer)
        }
    }
}
