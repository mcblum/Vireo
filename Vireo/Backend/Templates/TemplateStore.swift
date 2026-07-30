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
    }

    /// nil when the file is missing or unreadable — callers fall back to an
    /// empty body rather than failing the whole config load.
    func loadBody(for id: UUID) -> NSAttributedString? {
        guard let data = try? Data(contentsOf: url(id)) else { return nil }
        return DraftStore.decodeBody(archive: data, rtf: nil)
    }

    func deleteBody(for id: UUID) {
        try? FileManager.default.removeItem(at: url(id))
    }
}
