import SwiftUI
import AppKit

/// A month-grid date picker that fills whatever width it's given — replaces the
/// AppKit graphical `DatePicker`, whose fixed ~140pt intrinsic size sat tiny and
/// unclickable-looking inside the 360pt search dropdown. Day cells follow the
/// design rules (full-cell hit target, hover background, hand cursor); today is
/// outlined, the picked day fills in the accent.
struct CalendarMonthView: View {
    var selected: Date? = nil
    let onPick: (Date) -> Void

    @State private var displayedMonth: Date
    private let calendar = Calendar.current

    init(selected: Date? = nil, onPick: @escaping (Date) -> Void) {
        self.selected = selected
        self.onPick = onPick
        let anchor = selected ?? Date()
        _displayedMonth = State(initialValue:
            Calendar.current.dateInterval(of: .month, for: anchor)?.start ?? anchor)
    }

    var body: some View {
        VStack(spacing: 4) {
            header
            weekdayRow
            dayGrid
        }
    }

    // MARK: - Header (month label + paging chevrons)

    private var header: some View {
        HStack(spacing: 2) {
            Text(Self.monthFormat.string(from: displayedMonth))
                .font(.caption.weight(.semibold))
            Spacer()
            HoverIconButton(size: CGSize(width: 22, height: 22), action: { page(by: -1) }) {
                Image(systemName: "chevron.left").font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .help("Previous month")
            HoverIconButton(size: CGSize(width: 22, height: 22), action: { page(by: 1) }) {
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .help("Next month")
        }
        .padding(.horizontal, 4)
    }

    private func page(by months: Int) {
        displayedMonth = calendar.date(byAdding: .month, value: months, to: displayedMonth)
            ?? displayedMonth
    }

    private static let monthFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMMM yyyy"; return f
    }()

    // MARK: - Grid

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 2), count: 7)
    }

    /// Localized weekday initials, rotated to the calendar's first weekday.
    private var weekdaySymbols: [String] {
        let symbols = calendar.veryShortWeekdaySymbols
        let shift = calendar.firstWeekday - 1
        return Array(symbols[shift...] + symbols[..<shift])
    }

    private var weekdayRow: some View {
        LazyVGrid(columns: columns, spacing: 0) {
            ForEach(weekdaySymbols, id: \.self) { symbol in
                Text(symbol).font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    /// The displayed month's days plus the leading/trailing spill from adjacent
    /// months (dimmed but pickable), so the grid is always full weeks.
    private var gridDays: [Date] {
        guard let month = calendar.dateInterval(of: .month, for: displayedMonth),
              let firstWeek = calendar.dateInterval(of: .weekOfYear, for: month.start)
        else { return [] }
        // Up to 6 visible weeks; trim trailing all-outside weeks below.
        let all = (0..<42).compactMap {
            calendar.date(byAdding: .day, value: $0, to: firstWeek.start)
        }
        let needed = all.prefix { $0 < month.end }.count
        let weeks = Int((Double(needed) / 7).rounded(.up))
        return Array(all.prefix(weeks * 7))
    }

    private var dayGrid: some View {
        LazyVGrid(columns: columns, spacing: 2) {
            ForEach(gridDays, id: \.self) { day in
                DayCell(day: day,
                        label: "\(calendar.component(.day, from: day))",
                        inMonth: calendar.isDate(day, equalTo: displayedMonth, toGranularity: .month),
                        isToday: calendar.isDateInToday(day),
                        isSelected: selected.map { calendar.isDate(day, inSameDayAs: $0) } ?? false,
                        onPick: onPick)
            }
        }
    }

    /// One pickable day. Selected fills accent; today keeps a thin accent ring.
    private struct DayCell: View {
        let day: Date
        let label: String
        let inMonth: Bool
        let isToday: Bool
        let isSelected: Bool
        let onPick: (Date) -> Void

        @State private var hovering = false
        @State private var pushedCursor = false

        var body: some View {
            Button { onPick(day) } label: {
                Text(label)
                    .font(.caption).monospacedDigit()
                    .foregroundStyle(foreground)
                    .frame(maxWidth: .infinity, minHeight: 24)
                    .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(fill))
                    .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius)
                        .strokeBorder(isToday && !isSelected ? Theme.accent : .clear, lineWidth: 1))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { inside in
                hovering = inside
                if inside { if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true } }
                else if pushedCursor { NSCursor.pop(); pushedCursor = false }
            }
            .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
        }

        private var foreground: Color {
            if isSelected { return .white }
            return inMonth ? .primary : Color.secondary.opacity(0.6)
        }

        private var fill: Color {
            if isSelected { return Theme.accent }
            return hovering ? Color.secondary.opacity(0.16) : .clear
        }
    }
}
