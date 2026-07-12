import Foundation

/// MCP server settings — persisted in config.json's `mcp` section (nil = off).
/// Local-only by design: the server binds 127.0.0.1 and is opt-in in Settings.
///
/// `requireAuth` is optional-with-nil-meaning-false (the DiagnosticsConfig
/// pattern) so config.json files written before the field existed still decode.
/// The bearer token itself lives in the Keychain (`mcp-token`), never here —
/// config.json carries no secrets.
struct MCPConfig: Codable, Equatable {
    var enabled: Bool = false
    var port: UInt16 = 8765
    var requireAuth: Bool? = nil

    var isAuthRequired: Bool { requireAuth ?? false }

    static let `default` = MCPConfig()

    /// Whether moving from `previous` to `self` requires rebinding the MCP
    /// listener's socket, vs. just updating in-memory state (the auth token)
    /// with the same listener left running. Only the port actually needs a
    /// rebind; `requireAuth` is checked fresh per request by `MCPServer`, so
    /// toggling auth never touches the socket. `isRunning` covers "nothing
    /// bound yet" (first launch, or recovering from a prior bind failure) —
    /// always rebind then, port diff or not.
    ///
    /// Pure — unit-tested directly (MCPServerTests). This is the fix for the
    /// "port already in use" bug a restart-on-every-config-change policy used
    /// to hit: an auth-only toggle no longer races a socket rebind at all.
    func needsRebind(from previous: MCPConfig?, isRunning: Bool) -> Bool {
        !isRunning || previous?.port != port
    }
}
