import Foundation

/// A verbatim JSON value — just enough to hold something we don't understand
/// and hand it back unchanged.
///
/// Exists for `WorkflowAction.unknown` (0.0.74). Vireo's workflow config is
/// forward-compatible by design: an action type an older build doesn't
/// recognise decodes as `.unknown` rather than failing the whole config. But
/// `.unknown` only carried the `type` string, so re-encoding dropped every
/// other key — `{"type":"addToFolder","label":"Work"}` came back as
/// `{"type":"addToFolder"}`. The preservation mechanism was quietly destroying
/// the thing it was meant to preserve, once per round-trip through an older
/// build. Keeping the raw value makes that lossless.
///
/// Deliberately minimal: this is a pass-through, not a JSON library.
indirect enum JSONValue: Codable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        // Containers are tried most-specific first; `Double` accepts integers,
        // so numbers round-trip through one case.
        if let keyed = try? decoder.container(keyedBy: AnyKey.self) {
            var out: [String: JSONValue] = [:]
            for key in keyed.allKeys {
                out[key.stringValue] = try keyed.decode(JSONValue.self, forKey: key)
            }
            self = .object(out)
            return
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            var out: [JSONValue] = []
            while !unkeyed.isAtEnd { out.append(try unkeyed.decode(JSONValue.self)) }
            self = .array(out)
            return
        }
        let single = try decoder.singleValueContainer()
        if single.decodeNil() { self = .null }
        else if let b = try? single.decode(Bool.self) { self = .bool(b) }
        else if let d = try? single.decode(Double.self) { self = .number(d) }
        else if let s = try? single.decode(String.self) { self = .string(s) }
        else {
            throw DecodingError.dataCorruptedError(in: single,
                                                   debugDescription: "unrepresentable JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var c = encoder.singleValueContainer(); try c.encodeNil()
        case .bool(let v):
            var c = encoder.singleValueContainer(); try c.encode(v)
        case .number(let v):
            var c = encoder.singleValueContainer()
            // Emit whole numbers as integers so a round-trip doesn't turn
            // `"limit": 5` into `"limit": 5.0`.
            if v == v.rounded(), abs(v) < 9e15 { try c.encode(Int(v)) } else { try c.encode(v) }
        case .string(let v):
            var c = encoder.singleValueContainer(); try c.encode(v)
        case .array(let items):
            var c = encoder.unkeyedContainer()
            for item in items { try c.encode(item) }
        case .object(let fields):
            var c = encoder.container(keyedBy: AnyKey.self)
            // Sorted so re-encoding is deterministic (JSON objects are
            // unordered — the same discipline `.llm`'s fields already follow).
            for key in fields.keys.sorted() {
                try c.encode(fields[key], forKey: AnyKey(key))
            }
        }
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue s: String) { stringValue = s }
        init?(intValue: Int) { return nil }
    }
}
