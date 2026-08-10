import SwiftUI

/// The "IMAP security" / "SMTP security" form row — a `LabeledPicker` over
/// `TLSMode`, shared by the Servers pane's ServerForm and the AccountForm's
/// inline "New Server…" section so both offer identical wording and behavior.
/// `onChange` receives the picked mode; callers route it through the model's
/// `changing…TLSMode(to:)` helpers so the port default swaps in the same
/// commit (993↔143 for IMAP, 465↔587 for SMTP).
struct TLSModePicker: View {
    let label: String
    let help: String
    let mode: TLSMode
    let onChange: (TLSMode) -> Void

    var body: some View {
        LabeledCapsulePicker(label: label,
                             help: help.isEmpty ? nil : help,
                             selection: Binding(get: { mode }, set: { onChange($0) }),
                             options: TLSMode.allCases) { Text($0.label) }
    }
}
