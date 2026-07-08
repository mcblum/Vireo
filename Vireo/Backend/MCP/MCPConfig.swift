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
}
