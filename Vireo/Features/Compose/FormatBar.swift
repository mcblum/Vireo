import SwiftUI

/// The constrained formatting toolbar — exactly the allowed vocabulary, nothing
/// more. Reflects the active format at the caret.
struct FormatBar: View {
    @ObservedObject var controller: RichTextController
    @State private var showLink = false
    @State private var linkURL = ""

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                Button("Body")        { controller.setBlock(.body) }
                Button("Heading 1")   { controller.setBlock(.heading1) }
                Button("Heading 2")   { controller.setBlock(.heading2) }
                Button("Block quote")   { controller.setBlock(.quote) }
                Button("Bullet List")   { controller.setBlock(.bulletList) }
                Button("Numbered List") { controller.setBlock(.numberedList) }
                Button("Code Block")    { controller.setBlock(.codeBlock) }
                Button("Small")         { controller.setBlock(.small) }
            } label: {
                Text(blockLabel)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Divider().frame(height: 16)

            inline(.bold, "bold")
            inline(.italic, "italic")
            inline(.underline, "underline")
            inline(.strikethrough, "strikethrough")
            inline(.code, "chevron.left.forwardslash.chevron.right")

            Button { showLink.toggle() } label: { Image(systemName: "link") }
                .buttonStyle(.borderless)
                .frame(width: 26, height: 24)
                .background(highlight(controller.activeInline.contains(.link)))
                .popover(isPresented: $showLink) {
                    HStack {
                        TextField("https://…", text: $linkURL).frame(width: 220)
                            .textFieldStyle(.roundedBorder)
                        Button("Add") {
                            controller.applyLink(linkURL); linkURL = ""; showLink = false
                        }.disabled(linkURL.isEmpty)
                    }.padding(10)
                }

            Spacer()
        }
        .padding(.horizontal, 20).padding(.vertical, 8)
    }

    private var blockLabel: String {
        switch controller.activeBlock {
        case .body:       return "Body"
        case .heading1:   return "Heading 1"
        case .heading2:   return "Heading 2"
        case .quote:        return "Block quote"
        case .bulletList:   return "Bullet List"
        case .numberedList: return "Numbered List"
        case .codeBlock:    return "Code Block"
        case .small:        return "Small"
        }
    }

    private func inline(_ style: InlineStyle, _ icon: String) -> some View {
        Button { controller.toggle(style) } label: { Image(systemName: icon) }
            .buttonStyle(.borderless)
            .frame(width: 26, height: 24)
            .background(highlight(controller.activeInline.contains(style)))
    }

    private func highlight(_ on: Bool) -> some View {
        RoundedRectangle(cornerRadius: Theme.controlRadius)
            .fill(on ? Theme.accent.opacity(0.22) : .clear)
    }
}
