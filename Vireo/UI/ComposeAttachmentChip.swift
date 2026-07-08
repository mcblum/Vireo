import SwiftUI

/// A staged outgoing attachment in the compose drawer: icon + filename + size.
/// Click = open/preview; the ⋯ menu offers Open, Open With…, and Remove (so a
/// stray click never deletes it). See STYLEGUIDE.md.
struct ComposeAttachmentChip: View {
    let attachment: ComposeAttachment
    let onRemove: () -> Void

    @State private var hovering = false

    private func open() { AttachmentOpener.open(data: attachment.data, filename: attachment.filename) }
    private func openWith() { AttachmentOpener.openWith(data: attachment.data, filename: attachment.filename) }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: open) {
                HStack(spacing: 7) {
                    Image(systemName: attachmentSymbol(for: attachment.mimeType))
                        .font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(attachment.filename).font(.caption).lineLimit(1)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.data.count), countStyle: .file))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open \(attachment.filename)")

            Menu {
                Button("Open") { open() }
                Button("Open With…") { openWith() }
                Divider()
                Button("Remove", role: .destructive) { onRemove() }
            } label: { Image(systemName: "ellipsis").font(.caption) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
            .fill(hovering ? Color.secondary.opacity(0.16) : Color.secondary.opacity(0.08)))
        .onHover { hovering = $0 }
    }
}
