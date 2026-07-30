import SwiftUI

/// The app's ONE pick-a-date-and-time form (STYLEGUIDE: shared component, not
/// per-surface one-offs): CalendarMonthView for the day + a stepper time
/// field + past-time validation + Cancel/verb footer. Extracted 0.0.55 from
/// CustomSnoozeSheet so Send Later's Custom… speaks the same vocabulary as
/// Snooze/Remind Me's (the review flagged the divergence).
struct DateTimeForm: View {
    let title: String
    let verb: String
    /// A caption under the picker (Send Later states its local-only promise
    /// here); nil for none.
    var footnote: String? = nil
    let onCancel: () -> Void
    let onPick: (Date) -> Void

    // Default: tomorrow 08:00 — the most common "custom" is really
    // "a specific morning".
    @State private var day: Date = Calendar.current.date(
        bySettingHour: 8, minute: 0, second: 0,
        of: Calendar.current.date(byAdding: .day, value: 1, to: Date())!)!
    @State private var time: Date = Calendar.current.date(
        bySettingHour: 8, minute: 0, second: 0, of: Date())!

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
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
            if let footnote {
                Text(footnote).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(verb) {
                    if let resolved { onPick(resolved) }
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
