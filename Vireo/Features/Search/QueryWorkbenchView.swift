import SwiftUI

/// The Query Workbench — replaces the reader pane while raw-query mode is
/// entered deliberately (the `{}` button). A full-height, multi-line editor for
/// the search query with a live match count and a syntax cheatsheet; the message
/// list stays alongside, updating live as the query changes.
///
/// Exit paths: Done (or Esc), clicking a message row (reads it, query stays),
/// un-melting back to chips, or clearing the search.
struct QueryWorkbenchView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var searchField: SearchFieldModel
    @Environment(\.colorScheme) private var scheme

    @State private var matchCount: Int?
    @State private var queryError: String?   // notmuch's parse complaint, cleaned up
    @State private var nestName = ""
    @State private var namingNest = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            editor
            Divider()
            cheatsheet
        }
        .background(Theme.readerSurfaceColor(for: scheme))
        .alert("Save as Nest", isPresented: $namingNest) {
            TextField("Name", text: $nestName)
            Button("Save") { state.saveCurrentSearch(named: nestName); nestName = "" }
            Button("Cancel", role: .cancel) { nestName = "" }
        } message: {
            Text("Pins this search to the sidebar as a Nest. Nests always search all mail.")
        }
        // Recount + validate when the query changes (debounced — typing shouldn't
        // spawn a notmuch process per keystroke). One `notmuch count` does both
        // jobs: success = valid query + live total (scoped like the list beside
        // us); a parse failure comes back as stderr and becomes the error line.
        .task(id: state.effectiveQuery.string) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            do {
                let n = try await state.notmuch.count(state.effectiveQuery, includeSnoozed: state.isExplicitSearch)
                matchCount = n
                queryError = nil
            } catch let NotmuchClient.NotmuchError.nonZeroExit(_, _, stderr) {
                guard !Task.isCancelled else { return }
                matchCount = nil
                queryError = Self.friendlyParseError(stderr)
            } catch { /* cancelled / transient — keep the last verdict */ }
        }
    }

    /// notmuch's stderr → one readable line. Typical raw form:
    /// "notmuch count: A Xapian exception occurred parsing query: Syntax: …\n
    ///  Query string was: …". Keep the substance, drop the plumbing.
    static func friendlyParseError(_ stderr: String) -> String {
        let firstLine = stderr.split(separator: "\n").first.map(String.init) ?? stderr
        var msg = firstLine
        for prefix in ["notmuch count: ", "A Xapian exception occurred parsing query: "] {
            if let r = msg.range(of: prefix) { msg = String(msg[r.upperBound...]) }
        }
        let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "notmuch can’t parse this query" : trimmed
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "curlybraces")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.accent)
            Text("Query Workbench").font(Theme.subject)
            if let queryError {
                Label(queryError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .lineLimit(1).truncationMode(.tail)
                    .padding(.leading, 2)
                    .help(queryError)
            } else if let matchCount {
                Text("\(matchCount) matching message\(matchCount == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    .padding(.leading, 2)
            }
            Spacer()
            TextPillButton(title: "Save as Nest…", tint: Theme.accent) {
                nestName = ""; namingNest = true
            }
            // A query that doesn't parse would make a broken Nest.
            .disabled(queryError != nil)
            .opacity(queryError != nil ? 0.45 : 1)
            TextPillButton(title: "Done", tint: Theme.accent, filled: true) {
                state.queryWorkbenchActive = false
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, Theme.gutter)
        .frame(height: Theme.toolbarHeight)
    }

    private var editor: some View {
        TextEditor(text: $searchField.text)
            .font(.system(size: 13, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(.horizontal, Theme.gutter - 5)   // visually aligns with the header
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Cheatsheet

    private struct Hint: Identifiable {
        let example: String
        let meaning: String
        var id: String { example }
    }

    private static let hints: [Hint] = [
        Hint(example: "invoice", meaning: "bare word — matches as you type"),
        Hint(example: "from:*acme.com", meaning: "contains — * wildcards anywhere"),
        Hint(example: "-from:noreply@x.com", meaning: "minus excludes"),
        Hint(example: "from:(a@x.com OR b@y.com)", meaning: "either sender"),
        Hint(example: "is:unread · has:attachment", meaning: "state sugar"),
        Hint(example: "is:newsletter", meaning: "mailing-list mail, learned"),
        Hint(example: "is:human · is:automated", meaning: "person vs machinery"),
        Hint(example: "before:2026-06-01 · after:…", meaning: "date bounds"),
        Hint(example: "subject:… · tag:… · folder:…", meaning: "field prefixes"),
        Hint(example: "(a or b) and not c", meaning: "raw notmuch passes through"),
    ]

    private var cheatsheet: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("SYNTAX")
                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(Self.hints) { hint in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(hint.example)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.primary)
                        .frame(width: 210, alignment: .leading)
                    Text(hint.meaning)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, Theme.gutter)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
