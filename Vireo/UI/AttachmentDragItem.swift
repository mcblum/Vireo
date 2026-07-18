import SwiftUI
import UniformTypeIdentifiers

/// Drag-out payload for a received attachment: drop it on the Desktop, a Finder
/// folder, or another app to save/open a copy. The bytes are fetched only when
/// the drop lands (the destination redeems the file promise), then staged into
/// a unique temp directory so the dropped file keeps its exact name.
struct AttachmentDragItem: Transferable {
    let filename: String
    let mimeType: String
    let fetch: @Sendable () async throws -> Data

    /// Best-guess concrete type: the filename extension wins (the most reliable
    /// signal in email — senders routinely declare application/octet-stream),
    /// then the declared MIME type, then generic data.
    var contentType: UTType {
        let ext = (filename as NSString).pathExtension
        if !ext.isEmpty, let t = UTType(filenameExtension: ext), t.isDeclared { return t }
        let bareMime = mimeType.split(separator: ";").first.map(String.init) ?? mimeType
        if let t = UTType(mimeType: bareMime.trimmingCharacters(in: .whitespaces)), t.isDeclared { return t }
        return .data
    }

    /// Transferable content types are static, so type-aware drops (an image
    /// well, Preview's dock icon) work via one representation per common email
    /// attachment type; anything else falls through to generic data. Order
    /// matters twice: first matching condition wins, so keep CSV above plain
    /// text (CSV conforms to it).
    static var transferRepresentation: some TransferRepresentation {
        typed(.pdf)
        typed(.png)
        typed(.jpeg)
        typed(.gif)
        typed(.tiff)
        typed(.heic)
        typed(.zip)
        typed(.commaSeparatedText)
        typed(.plainText)
        FileRepresentation(exportedContentType: .data) { item in
            SentTransferredFile(try await item.staged())
        }
    }

    private static func typed(_ type: UTType) -> some TransferRepresentation<AttachmentDragItem> {
        FileRepresentation(exportedContentType: type) { (item: AttachmentDragItem) in
            SentTransferredFile(try await item.staged())
        }
        .exportingCondition { $0.contentType.conforms(to: type) }
    }

    private func staged() async throws -> URL {
        try AttachmentStaging.stage(data: await fetch(), filename: filename)
    }
}

/// Stages attachment bytes into a per-drag temp subdirectory: repeated drags of
/// same-named files never collide, and the visible filename is preserved.
enum AttachmentStaging {
    static func stage(data: Data, filename: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VireoAttachments", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(safeFilename(filename))
        try data.write(to: url)
        return url
    }

    /// Attachment filenames come straight from untrusted MIME headers — strip
    /// path separators and control characters, and refuse dot-only names.
    static func safeFilename(_ raw: String) -> String {
        let cleaned = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isDotsOnly = cleaned.allSatisfy { $0 == "." }
        return (cleaned.isEmpty || isDotsOnly) ? "attachment" : cleaned
    }
}
