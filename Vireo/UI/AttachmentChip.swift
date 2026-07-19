import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// SF Symbol for a MIME type — shared by the reader and compose attachment chips.
func attachmentSymbol(for mimeType: String) -> String {
    let ct = mimeType.lowercased()
    switch true {
    case ct.hasPrefix("image/"):                              return "photo"
    case ct.contains("pdf"):                                  return "doc.richtext"
    case ct.hasPrefix("video/"):                              return "film"
    case ct.hasPrefix("audio/"):                              return "music.note"
    case ct.contains("zip"), ct.contains("compressed"):       return "doc.zipper"
    case ct.contains("word"), ct.hasSuffix("document"):       return "doc.text"
    case ct.contains("sheet"), ct.contains("excel"), ct.contains("csv"): return "tablecells"
    case ct.contains("calendar"):                             return "calendar"
    default:                                                  return "doc"
    }
}

/// Open/preview attachment bytes in a temp file — shared by reader & compose chips.
enum AttachmentOpener {
    private static func tempURL(_ filename: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VireoAttachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // MIME-header filenames are untrusted — never let one become a path.
        return dir.appendingPathComponent(AttachmentSanitizer.safeFilename(filename))
    }

    /// Write to temp and open in the default app.
    static func open(data: Data, filename: String) {
        let url = tempURL(filename)
        try? data.write(to: url)
        NSWorkspace.shared.open(url)
    }

    /// Write to temp, let the user pick an app, and open it with that app.
    static func openWith(data: Data, filename: String) {
        let url = tempURL(filename)
        try? data.write(to: url)
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.message = "Choose an application to open “\(filename)”"
        guard panel.runModal() == .OK, let app = panel.url else { return }
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// A received-attachment chip (icon + filename + size). Click = open; the ⋯ menu
/// offers Open, Open With…, and Save As…; drag the chip onto the Desktop, a
/// folder, or another app to save/open a copy (see STYLEGUIDE.md). The drag is
/// an AppKit file promise via `AttachmentDragSource` — the dropped file keeps
/// the attachment's exact filename, which SwiftUI's `.draggable` loses.
struct AttachmentChip: View {
    let attachment: Attachment
    let dragItem: AttachmentDragItem
    let onOpen: () -> Void
    let onOpenWith: () -> Void
    let onSave: () -> Void

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onOpen) {
                HStack(spacing: 7) {
                    Image(systemName: attachmentSymbol(for: attachment.mimeType))
                        .font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(attachment.filename).font(.caption).lineLimit(1)
                        if let sizeText { Text(sizeText).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open \(attachment.filename)")
            // Takes over mouse handling for the click target: click still
            // opens (forwarded to onOpen); press-and-move starts the
            // file-promise drag. The ⋯ menu below stays outside the overlay.
            .overlay(AttachmentDragSource(item: dragItem, onClick: onOpen))

            Menu {
                Button("Open") { onOpen() }
                Button("Open With…") { onOpenWith() }
                Divider()
                Button("Save As…") { onSave() }
            } label: { Image(systemName: "ellipsis").font(.caption) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
            .fill(hovering ? Color.secondary.opacity(0.18) : Color.secondary.opacity(0.08)))
        .onHover { inside in
            withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
            if inside {
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor { NSCursor.pop(); pushedCursor = false }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }

    private var sizeText: String? {
        guard let bytes = attachment.byteSize else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
