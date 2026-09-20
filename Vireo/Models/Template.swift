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
    /// Optional subject line (may carry {{variables}}) — fills the draft's
    /// subject at insertion ONLY when the subject field is empty (Mimestream
    /// parity, ruled 2026-07-30).
    var subject: String?
    /// One-level folder for the Templates pane's list (nil = top level).
    /// Purely organizational — the slash menu searches across all folders.
    var folder: String?
    /// Optional slash-trigger alias ("intro" → /intro matches regardless of
    /// the template's display name). Ruled 2026-07-30.
    var trigger: String?
    /// Optional To/Cc prefill (comma-separated addresses) — fills the draft's
    /// recipient fields only where they're EMPTY at insertion (Mimestream
    /// parity, ruled 2026-07-30).
    var to: String?
    var cc: String?
    /// Rich body — NOT part of the Codable form. Loaded from `TemplateStore`
    /// after the metadata decodes; empty until then (tolerant of a missing file).
    /// Empty and unused on an HTML template (see `isHTML`).
    var body: NSAttributedString = NSAttributedString()
    /// HTML TEMPLATE (0.0.81): raw markup for a designed email the compose
    /// vocabulary can't express — a file exported from a mail designer, or
    /// hand-written. Metadata-only flag here; the markup itself rides beside
    /// the rich bodies in `TemplateStore` as a `.html` file.
    ///
    /// An HTML template REPLACES a draft's body rather than splicing at the
    /// caret: a designed email is a whole document, not a snippet.
    var isHTML: Bool = false
    /// The markup, loaded from `TemplateStore` like `body`. Nil on a rich
    /// template and until the store has read it.
    var htmlBody: String?

    /// The slash-menu keywords derived from the name: lowercase alphanumeric
    /// tokens ("Intro Call" → ["intro", "call"]). The slash query matcher is
    /// alphanumerics-only with a 24-char guard, so multi-word names match by
    /// any word (plus the title-substring fallback).
    var slashKeywords: [String] {
        let nameWords = name.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        // The trigger alias matches FIRST — it exists to beat name collisions.
        guard let alias = trigger?.lowercased()
            .trimmingCharacters(in: .whitespaces), !alias.isEmpty else { return nameWords }
        return [alias] + nameWords
    }
}

extension Template: Codable {
    // Only the metadata round-trips through config.json; the body is loaded
    // separately from its keyed-archive file. subject/folder decode
    // tolerantly — templates saved before they existed keep loading.
    enum CodingKeys: String, CodingKey { case id, name, subject, folder, trigger, to, cc, isHTML }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        subject = try c.decodeIfPresent(String.self, forKey: .subject)
        folder = try c.decodeIfPresent(String.self, forKey: .folder)
        trigger = try c.decodeIfPresent(String.self, forKey: .trigger)
        to = try c.decodeIfPresent(String.self, forKey: .to)
        cc = try c.decodeIfPresent(String.self, forKey: .cc)
        // Tolerant: every template saved before 0.0.81 is a rich one.
        isHTML = try c.decodeIfPresent(Bool.self, forKey: .isHTML) ?? false
        body = NSAttributedString()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(subject, forKey: .subject)
        try c.encodeIfPresent(folder, forKey: .folder)
        try c.encodeIfPresent(trigger, forKey: .trigger)
        try c.encodeIfPresent(to, forKey: .to)
        try c.encodeIfPresent(cc, forKey: .cc)
        if isHTML { try c.encode(true, forKey: .isHTML) }
    }
}
