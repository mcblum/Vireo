import SwiftUI

/// "Custom…" from a Snooze / Remind Me menu: pick any date + time. One sheet
/// serves every entry point — the request carries what to do with the picked
/// date, so the list and reader don't duplicate target plumbing.
struct CustomSnoozeRequest: Identifiable {
    let id = UUID()
    let kind: MailReminder.Kind
    /// Applies the chosen wake date to the requesting target(s).
    let apply: (Date) -> Void
}

struct CustomSnoozeSheet: View {
    let request: CustomSnoozeRequest
    let dismiss: () -> Void

    var body: some View {
        // The shared date+time form (UI/DateTimeForm — Send Later's Custom…
        // uses the same one, per the one-vocabulary rule).
        DateTimeForm(
            title: request.kind == .snooze ? "Snooze until" : "Remind me at",
            verb: request.kind == .snooze ? "Snooze" : "Remind Me",
            onCancel: { dismiss() },
            onPick: { picked in
                request.apply(picked)
                dismiss()
            })
    }
}
