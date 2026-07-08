import SwiftUI

/// The Snooze ▸ / Remind Me ▸ submenu bodies — one component for the list
/// context menu and the reader toolbar (DESIGN.md: never inline a one-off).
/// Presets come from `SnoozePreset.available` (past ones drop out); each row
/// shows the resolved time so "This Evening" is never a mystery. Custom…
/// opens the date+time sheet (menus can't host pickers).
struct SnoozeMenuItems: View {
    /// Called with the chosen wake date.
    let choose: (Date) -> Void
    /// Called when the user wants to pick an exact date + time.
    var custom: (() -> Void)? = nil

    var body: some View {
        ForEach(SnoozePreset.available(), id: \.preset) { option in
            Button {
                choose(option.date)
            } label: {
                Text("\(option.preset.label)  —  \(Self.timeLabel(option.date))")
            }
        }
        if let custom {
            Divider()
            Button("Custom\u{2026}") { custom() }
        }
    }

    /// "6:00 PM" today/tomorrow, "Mon 8:00 AM" further out.
    static func timeLabel(_ date: Date) -> String {
        let cal = Calendar.current
        let f = DateFormatter()
        if cal.isDateInToday(date) || cal.isDateInTomorrow(date) {
            f.timeStyle = .short; f.dateStyle = .none
        } else {
            f.setLocalizedDateFormatFromTemplate("EEE jmm")
        }
        return f.string(from: date)
    }
}
