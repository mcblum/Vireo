import SwiftUI
import AppKit

/// A recipient as a chip card that reveals a contact card on click. Hover gives a
/// background + pointer; clicking opens a popover with details and actions.
/// Reusable anywhere we show a person (reader metadata, and later compose).
struct ContactChip: View {
    let person: EmailAddress
    @EnvironmentObject var state: AppState
    @State private var hovering = false
    @State private var pushedCursor = false
    @State private var showCard = false

    var body: some View {
        Text(person.display)
            .font(.caption)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(Color.secondary.opacity(hovering ? 0.22 : 0.12)))
            .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.10)))
            .contentShape(Capsule())
            .onTapGesture { showCard = true }
            .onHover { inside in
                withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
                if inside {
                    if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
                } else if pushedCursor {
                    NSCursor.pop(); pushedCursor = false
                }
            }
            .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
            .popover(isPresented: $showCard, arrowEdge: .bottom) {
                ContactCardView(person: person).environmentObject(state)
            }
    }
}

/// The popover body: avatar + name/org, emails & phones, and the four actions.
struct ContactCardView: View {
    let person: EmailAddress
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var details: ContactDetails?
    @State private var copied = false
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if let d = details {
                detailSection(d)
                Divider()
                actions(d)
            } else {
                HStack { Spacer(); ProgressView().controlSize(.small); Spacer() }
                    .padding(.vertical, 24)
            }
        }
        .frame(width: 300)
        .task { details = await state.contactDetails(for: person) }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            avatar
            VStack(alignment: .leading, spacing: 2) {
                Text(details?.displayName ?? person.display)
                    .font(.headline).lineLimit(1)
                if let org = details?.organization {
                    Text(org).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
    }

    private var avatar: some View {
        Group {
            if let data = details?.imageData, let img = NSImage(data: data) {
                Image(nsImage: img).resizable().scaledToFill()
            } else {
                ZStack {
                    Circle().fill(Theme.accent.opacity(0.22))
                    Text(details?.initials ?? "?")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
            }
        }
        .frame(width: 46, height: 46)
        .clipShape(Circle())
    }

    // MARK: - Details

    private func detailSection(_ d: ContactDetails) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(d.emails.enumerated()), id: \.offset) { _, email in
                // The address is a link: click it to start a new message to them.
                detailRow(icon: "envelope",
                          primary: email,
                          onPrimary: { startMessage(to: email, name: d.displayName) },
                          onCopy: { copyToPasteboard(email) })
            }
            ForEach(Array(d.phones.enumerated()), id: \.offset) { _, phone in
                detailRow(icon: "phone", primary: phone.number,
                          secondary: phone.label.isEmpty ? nil : phone.label)
            }
            if let count = d.messageCount {
                Label {
                    Text(correspondenceText(count: count, lastSeen: d.lastSeen))
                        .font(.caption).foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "tray.full").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
    }

    /// A detail line: icon, value, optional secondary label, optional copy button.
    /// When `onPrimary` is set the value renders as a link (e.g. an email that
    /// starts a new message on click).
    private func detailRow(icon: String, primary: String, secondary: String? = nil,
                           onPrimary: (() -> Void)? = nil,
                           onCopy: (() -> Void)? = nil) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.caption).foregroundStyle(.secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                if let onPrimary {
                    LinkText(text: primary, action: onPrimary)
                } else {
                    Text(primary).font(.callout).textSelection(.enabled).lineLimit(1)
                }
                if let secondary { Text(secondary).font(.caption2).foregroundStyle(.tertiary) }
            }
            Spacer(minLength: 4)
            if let onCopy {
                Button(action: onCopy) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.caption)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Copy address")
            }
        }
    }

    private func startMessage(to email: String, name: String) {
        state.composeNew(to: EmailAddress(name: name == email ? nil : name, address: email))
        dismiss()
    }

    // MARK: - Actions

    private func actions(_ d: ContactDetails) -> some View {
        VStack(spacing: 0) {
            actionRow("square.and.pencil", "New Message") {
                state.composeNew(to: EmailAddress(name: d.displayName == d.address ? nil : d.displayName,
                                                  address: d.address))
                dismiss()
            }
            actionRow("doc.on.doc", copied ? "Copied!" : "Copy Address") { copyToPasteboard(d.address) }
            if d.inSystemContacts {
                actionRow("person.crop.circle", "Open in Contacts") {
                    Self.openInContacts(identifier: d.systemIdentifier)
                    dismiss()
                }
            } else {
                actionRow("person.crop.circle.badge.plus", working ? "Adding…" : "Add to Contacts") {
                    addToContacts(d)
                }
            }
            actionRow("line.3.horizontal.decrease.circle", "Filter Mail from Them") {
                state.filterMail(involving: d.address)
                dismiss()
            }
        }
        .padding(.vertical, 4)
    }

    private func actionRow(_ icon: String, _ title: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 9) {
                Image(systemName: icon).frame(width: 18).foregroundStyle(.secondary)
                Text(title).font(.callout)
                Spacer()
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 14).padding(.vertical, 7)
        }
        .buttonStyle(HoverFillButtonStyle())
    }

    // MARK: - Helpers

    private func copyToPasteboard(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        withAnimation { copied = true }
    }

    private func addToContacts(_ d: ContactDetails) {
        working = true
        Task {
            let name = d.displayName == d.address ? nil : d.displayName
            _ = await state.systemContacts.add(name: name, email: d.address)
            details = await state.contactDetails(for: person)   // re-fetch to flip to "Open in Contacts"
            working = false
        }
    }

    private func correspondenceText(count: Int, lastSeen: Date?) -> String {
        let n = count == 1 ? "1 message" : "\(count) messages"
        guard let lastSeen else { return n }
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .abbreviated
        return "\(n) · last \(f.localizedString(for: lastSeen, relativeTo: Date()))"
    }

    /// Open the Contacts app to a specific person (best effort), else just launch it.
    static func openInContacts(identifier: String?) {
        if let id = identifier, let url = URL(string: "addressbook://\(id)"),
           NSWorkspace.shared.open(url) { return }
        if let contacts = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.AddressBook") {
            NSWorkspace.shared.open(contacts)
        }
    }
}

/// Accent-colored, clickable text that underlines and shows a pointer on hover.
private struct LinkText: View {
    let text: String
    let action: () -> Void
    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(Theme.accent)
            .underline(hovering)
            .lineLimit(1)
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .help("New message to \(text)")
            .onHover { inside in
                hovering = inside
                if inside {
                    if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
                } else if pushedCursor {
                    NSCursor.pop(); pushedCursor = false
                }
            }
            .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}

/// A menu-style row button: transparent normally, accent-tinted fill on hover.
private struct HoverFillButtonStyle: ButtonStyle {
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(hovering ? Theme.accent.opacity(0.14) : .clear)
            .onHover { hovering = $0 }
    }
}
