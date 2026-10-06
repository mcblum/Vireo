import SwiftUI

/// Shown in place of the Reader-mode web view when sanitization leaves nothing
/// visible — image-only marketing mail with remote images blocked is the
/// canonical case. Plain factual copy + the one action that helps; centered
/// and box-free (the settings empty-state standard). Deliberately NOT a bird
/// moment: the reader pane's bird is the no-selection state, and this surface
/// carries an action button (DESIGN.md bird rules / empty-state carve-out).
struct ReaderNoContentView: View {
    let showOriginal: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text("No content for Reader view")
                .font(Theme.body)
                .foregroundStyle(.secondary)
            TextPillButton(title: "Show Original", filled: true) { showOriginal() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
