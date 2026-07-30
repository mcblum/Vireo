import AppKit

/// A compose template (Settings ▸ Templates, 0.0.55): a named rich body in the
/// compose editor's constrained attribute set, inserted at the caret via the
/// composer's slash menu ("/" + the template's name). Static bodies in v1 —
/// NO {{variables}} yet (the double-brace grammar stays reserved for when they
/// come; see WORKFLOWS.md §2).
///
/// Persistence is the Signature split exactly: config.json carries only the
/// {id, name} metadata (this type's Codable form), while the rich body lives
/// as a keyed-archive file per template (`TemplateStore`) — RTF silently drops
/// the editor's custom attributes, so the keyed archive is mandatory (the
/// 0.0.15 draft-fidelity lesson).
struct Template: Identifiable, Hashable {
    let id: UUID
    var name: String
    /// Rich body — NOT part of the Codable form. Loaded from `TemplateStore`
    /// after the metadata decodes; empty until then (tolerant of a missing file).
    var body: NSAttributedString = NSAttributedString()

    /// The slash-menu keywords derived from the name: lowercase alphanumeric
    /// tokens ("Intro Call" → ["intro", "call"]). The slash query matcher is
    /// alphanumerics-only with a 24-char guard, so multi-word names match by
    /// any word (plus the title-substring fallback).
    var slashKeywords: [String] {
        name.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}

extension Template: Codable {
    // Only the metadata round-trips through config.json; the body is loaded
    // separately from its keyed-archive file.
    enum CodingKeys: String, CodingKey { case id, name }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        body = NSAttributedString()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
    }
}
