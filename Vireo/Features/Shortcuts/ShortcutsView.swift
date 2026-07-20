import SwiftUI

/// Edit ▸ Keyboard Shortcuts… — a static reference sheet rendered from
/// `ShortcutCatalog` (the source of truth; keep entries in step with the code
/// each one cites). Informational only: rows aren't interactive (Rule #0 n/a),
/// the window closes normally. Sectioned VStack in a ScrollView on purpose —
/// this is a fixed reference card, not a data table at scale (the NSTableView
/// rule in DESIGN.md is for scrollable data lists).
struct ShortcutsView: View {

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    ForEach(ShortcutCatalog.sections) { section in
                        sectionBlock(section)
                    }
                }
                .padding(.horizontal, 30)
                .padding(.top, 24)
                // Extra bottom room so the last row never sits sliced on the
                // window edge when the content folds under the scroll.
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        // Resizable, not a rigid card: a fixed height clipped mid-row at the
        // window edge and read as text overflow. Default tall enough for most
        // of the catalog; the user can stretch it to see everything at once.
        .frame(minWidth: 440, idealWidth: 490, maxWidth: 640,
               minHeight: 480, idealHeight: 700, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        VStack(spacing: 6) {
            Image(systemName: "keyboard")
                .font(.system(size: 28))
                .foregroundStyle(Theme.accent)
            Text("Keyboard Shortcuts")
                .font(.system(size: 22, weight: .semibold))
        }
        .padding(.horizontal, 30).padding(.top, 26).padding(.bottom, 18)
        .frame(maxWidth: .infinity)
    }

    private func sectionBlock(_ section: ShortcutSection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(section.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            if let footnote = section.footnote {
                Text(footnote)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 7) {
                ForEach(section.entries) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(entry.action)
                            .font(Theme.body)
                        Spacer(minLength: 16)
                        // Plain styled text, the standard macOS menu treatment —
                        // deliberately no keycap chrome (DESIGN.md: sparse).
                        Text(entry.keys)
                            .font(Theme.body.weight(.medium))
                            .foregroundStyle(.secondary)
                            .layoutPriority(1)
                    }
                }
            }
            .padding(.top, 2)
        }
    }
}
