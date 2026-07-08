import Foundation

/// MCP server settings — persisted in config.json's `mcp` section (nil = off).
/// Local-only by design: the server binds 127.0.0.1 and is opt-in in Settings.
struct MCPConfig: Codable, Equatable {
    var enabled: Bool = false
    var port: UInt16 = 8765

    static let `default` = MCPConfig()
}
