import SwiftUI

/// The contents of a "Change Flock" correction submenu — embed inside a `Menu`.
/// Renders the eight Flocks (`MailKind.flocks`): picking one re-files THIS message
/// (`remember == false`); a nested "Always File … Here" submenu writes a per-sender
/// rule so every future message from that sender files there without a model guess
/// (`remember == true`). The Flock the message is already in is disabled.
///
/// Takes no `@EnvironmentObject` (SwiftUI doesn't reliably propagate the environment
/// into `.contextMenu` content — the `MoveToFolderItems` lesson); everything it needs
/// is passed explicitly.
struct ChangeFlockItems: View {
    /// The message's current Flock (disabled in the list so you can't re-pick it).
    let current: MailKind?
    /// Title fragment for the "always" submenu — a sender address in the reader, or
    /// "This Sender" on list rows where the address is resolved lazily on click.
    let senderLabel: String
    /// (kind, rememberForSender)
    let onPick: (MailKind, Bool) -> Void

    var body: some View {
        ForEach(MailKind.flocks, id: \.self) { kind in
            Button { onPick(kind, false) } label: { Label(kind.title, systemImage: kind.icon) }
                .disabled(kind == current)
        }
        Divider()
        Menu {
            ForEach(MailKind.flocks, id: \.self) { kind in
                Button { onPick(kind, true) } label: { Label(kind.title, systemImage: kind.icon) }
            }
        } label: {
            Label("Always File \(senderLabel) Here", systemImage: "person.crop.circle.badge.checkmark")
        }
    }
}
