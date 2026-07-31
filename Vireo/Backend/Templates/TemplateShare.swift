import Foundation
import AppKit

/// Template import/export (0.0.55, Matt's ruling): a `.vireotemplate` file is
/// a small JSON envelope — the metadata plus the rich body's keyed archive,
/// base64'd. The archive is the ONE body codec (DraftStore's — RTF drops the
/// editor's custom attributes), so an imported template is byte-faithful.
/// Pure encode/decode; the pane owns the panels and AppState the insertion.
enum TemplateShare {

    /// Bumped only for breaking shape changes; decode tolerates ≤ current.
    static let version = 1

    private struct Envelope: Codable {
        var version: Int
        var name: String
        var subject: String?
        var folder: String?
        var trigger: String?
        var to: String?
        var cc: String?
        /// base64 of the body's keyed archive (DraftStore.encodeBody).
        var body: String
    }

    static func exportData(for template: Template, body: NSAttributedString) -> Data? {
        guard let archive = DraftStore.encodeBody(body) else { return nil }
        let envelope = Envelope(version: version, name: template.name,
                                subject: template.subject, folder: template.folder,
                                trigger: template.trigger, to: template.to, cc: template.cc,
                                body: archive.base64EncodedString())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(envelope)
    }

    /// nil = not a template file / newer version / corrupt archive. The
    /// returned template has a FRESH id — imports never collide.
    static func importTemplate(from data: Data) -> (template: Template, body: NSAttributedString)? {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.version <= version,
              let archive = Data(base64Encoded: envelope.body),
              let body = DraftStore.decodeBody(archive: archive, rtf: nil) else { return nil }
        var template = Template(id: UUID(), name: envelope.name)
        template.subject = envelope.subject
        template.folder = envelope.folder
        template.trigger = envelope.trigger
        template.to = envelope.to
        template.cc = envelope.cc
        return (template, body)
    }
}
