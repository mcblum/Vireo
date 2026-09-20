import Foundation
import AppKit

/// Persists template BODIES to disk — one keyed-archive file per template id
/// under Application Support/Vireo/Templates. Same split as signatures/drafts
/// (`SignatureStore`/`DraftStore`): the archive is the only format that
/// round-trips the editor's custom attributes; RTF drops them silently.
/// Name/order metadata lives in config.json (`MailConfig.templates`).
struct TemplateStore {
    private let directory: URL

    /// `directory` is injectable for tests; the default is the real app-support
    /// location alongside Signatures/.
    init(directory: URL? = nil) {
        self.directory = directory
            ?? BundledTools.supportDirectory.appendingPathComponent("Templates", isDirectory: true)
    }

    private func url(_ id: UUID) -> URL {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(id.uuidString).body")
    }

    func saveBody(_ body: NSAttributedString, for id: UUID) {
        // DraftStore owns the shared body codec (keyed archive, non-secure so
        // custom attribute values ride) — one codec, one fidelity guarantee.
        guard let data = DraftStore.encodeBody(body) else { return }
        try? data.write(to: url(id), options: .atomic)
        try? FileManager.default.removeItem(at: htmlURL(id))
    }

    /// nil when the file is missing or unreadable — callers fall back to an
    /// empty body rather than failing the whole config load.
    func loadBody(for id: UUID) -> NSAttributedString? {
        guard let data = try? Data(contentsOf: url(id)) else { return nil }
        return DraftStore.decodeBody(archive: data, rtf: nil)
    }

    // MARK: - HTML templates (0.0.81)

    /// Markup lives beside the archives as plain UTF-8 — it IS text, and a
    /// keyed archive would make it unreadable for no gain. A template is
    /// exactly one of the two: `saveHTML` clears any archive left from a
    /// rich body, and vice versa, so the flag in config.json and the files on
    /// disk can never disagree.
    private func htmlURL(_ id: UUID) -> URL {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(id.uuidString).html")
    }

    func saveHTML(_ html: String, for id: UUID) {
        try? Data(html.utf8).write(to: htmlURL(id), options: .atomic)
        try? FileManager.default.removeItem(at: url(id))
    }

    func loadHTML(for id: UUID) -> String? {
        guard let data = try? Data(contentsOf: htmlURL(id)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func deleteBody(for id: UUID) {
        try? FileManager.default.removeItem(at: url(id))
        try? FileManager.default.removeItem(at: htmlURL(id))
    }
}
