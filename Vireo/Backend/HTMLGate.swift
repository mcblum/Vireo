import Foundation

/// THE serialization gate for SwiftSoup — every touch of the library (the parse
/// AND any use of the resulting Document/Elements) happens inside
/// `HTMLGate.locked`.
///
/// Why: SwiftSoup 2.13 keeps process-global mutable state — tree-builder and
/// StringBuilder pools, the unknown-tag cache, the CSS query cache — and its
/// `CharacterReader` stores an array's `baseAddress` beyond the
/// `withUnsafeBufferPointer` scope. Vireo parses from several independent
/// threads (reader pre-build, workflow `{{body}}`, MCP, compose deserialize,
/// unsubscribe scan), and concurrent parses are the prime suspect in the
/// memory-corruption crash family on the one macOS 15 machine (GlitchTip
/// issue 40: 11+ DISTINCT `EXC_BAD_ACCESS` sites ~2s after launch — the
/// signature of heap corruption, several stacks bottoming out in SwiftSoup
/// internals). One process-wide lock removes every cross-thread path through
/// the library; critical sections are per-message parses, so contention is
/// short and bounded.
///
/// RULE: never call SwiftSoup outside the gate, and wrap the whole block that
/// holds SwiftSoup objects — Document/Element methods touch the same global
/// caches as the parse. Recursive so gated helpers can compose (e.g. a gated
/// caller using `HTMLSanitizer.plainText`).
enum HTMLGate {
    private static let lock = NSRecursiveLock()

    static func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
