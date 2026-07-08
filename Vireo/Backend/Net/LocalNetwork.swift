import Foundation
import AppKit

/// macOS Local Network privacy helpers. On macOS 15+ an app must be granted
/// "Local Network" access before it can reach LAN (`192.168.x.x` etc.) hosts —
/// otherwise connections silently stall. When a reachability check fails on a
/// host that resolves to a private address, that gate is almost always the
/// cause, so we detect it and send the user straight to the setting.
enum LocalNetwork {
    /// Open the Local Network privacy pane — once per launch, so retries don't
    /// keep re-summoning System Settings.
    private static var didOpenSettings = false
    @MainActor static func openPrivacySettings() {
        guard !didOpenSettings else { return }
        didOpenSettings = true
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
            NSWorkspace.shared.open(url)
        }
    }

    /// True if ANY host resolves to a private / link-local / loopback address.
    /// Runs the (blocking) DNS lookup off the main thread.
    static func anyPrivate(_ hosts: [String]) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async {
                cont.resume(returning: hosts.contains { resolvesToPrivateAddress($0) })
            }
        }
    }

    private static func resolvesToPrivateAddress(_ host: String) -> Bool {
        let h = host.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty else { return false }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(h, nil, &hints, &info) == 0 else { return false }
        defer { freeaddrinfo(info) }
        var node = info
        while let n = node {
            if let sa = n.pointee.ai_addr, isPrivate(sa) { return true }
            node = n.pointee.ai_next
        }
        return false
    }

    private static func isPrivate(_ sa: UnsafeMutablePointer<sockaddr>) -> Bool {
        switch Int32(sa.pointee.sa_family) {
        case AF_INET:
            let raw = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let addr = UInt32(bigEndian: raw)          // network → host order
            let o1 = (addr >> 24) & 0xff, o2 = (addr >> 16) & 0xff
            if o1 == 10 { return true }                              // 10.0.0.0/8
            if o1 == 172, (16...31).contains(o2) { return true }     // 172.16.0.0/12
            if o1 == 192, o2 == 168 { return true }                  // 192.168.0.0/16
            if o1 == 127 { return true }                             // 127.0.0.0/8 loopback
            if o1 == 169, o2 == 254 { return true }                  // 169.254.0.0/16 link-local
            return false
        case AF_INET6:
            var a6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            let b = withUnsafeBytes(of: &a6) { Array($0) }
            guard b.count == 16 else { return false }
            if b[0] == 0xfe, (b[1] & 0xc0) == 0x80 { return true }    // fe80::/10 link-local
            if (b[0] & 0xfe) == 0xfc { return true }                 // fc00::/7 unique-local
            if b[0...14].allSatisfy({ $0 == 0 }), b[15] == 1 { return true } // ::1 loopback
            return false
        default:
            return false
        }
    }
}
