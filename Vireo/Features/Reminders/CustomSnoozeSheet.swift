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

    // Default: tomorrow 08:00 — the most common "custom" is really
    // "a specific morning".
    @State private var day: Date = Calendar.current.date(
        bySettingHour: 8, minute: 0, second: 0,
        of: Calendar.current.date(byAdding: .day, value: 1, to: Date())!)!
    @State private var time: Date = Calendar.current.date(
        bySettingHour: 8, minute: 0, second: 0, of: Date())!

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.kind == .snooze ? "Snooze until" : "Remind me at")
                .font(.headline)
            CalendarMonthView(selected: day) { picked in day = picked }
            HStack {
                Text("Time").font(.callout).foregroundStyle(.secondary)
                Spacer()
                DatePicker("", selection: $time, displayedComponents: .hourAndMinute)
                    .datePickerStyle(.stepperField)
                    .labelsHidden()
            }
            if let resolved, resolved <= Date() {
                Text("That time has already passed.")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(request.kind == .snooze ? "Snooze" : "Remind Me") {
                    if let resolved { request.apply(resolved) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(resolved == nil || resolved! <= Date())
            }
        }
        .padding(18)
        .frame(width: 340)
    }

    /// The picked day at the picked time.
    private var resolved: Date? {
        let cal = Calendar.current
        let t = cal.dateComponents([.hour, .minute], from: time)
        return cal.date(bySettingHour: t.hour ?? 8, minute: t.minute ?? 0, second: 0, of: day)
    }
}
