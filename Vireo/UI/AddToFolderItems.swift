import SwiftUI

/// The folder list for an "Add to Folder" menu (0.0.74). Embed it inside a `Menu` — a
/// context-menu submenu, or a toolbar menu — and it renders the labels that can
/// actually be applied to the message in hand, checking the ones it already
/// carries so one menu both applies and removes.
///
/// **Scoped to ONE account, always.** This is the difference from
/// `MoveToFolderItems`, which lists every account, and it is not cosmetic:
/// `TriageEngine.addToFolder` scopes its selector to the chosen folder's account,
/// so a label picked from a DIFFERENT account than the message lives in matches
/// no files and silently does nothing. On a machine with 18 accounts that made
/// 17 of the 18 submenus dead (field find 2026-09-11). A label belongs to the
/// mailbox the message is in, the way a Gmail label does.
///
/// `accountMaildir` is the message's own account wherever the surface can know
/// it (the reader resolves it from the message's files; a list scoped to one
/// account knows it from the sidebar). When it is genuinely unknown — a
/// multi-account selection in a unified view — the menu falls back to
/// per-account submenus, which at least name whose labels they are.
///
/// Other deliberate differences from the move menu:
///  - **Custom folders only.** A role folder (Inbox, Sent, Trash, Drafts,
///    Archive/All Mail) is where mail LIVES, not a label someone applied.
///  - **Nested folders nest.** A parent with subfolders becomes a submenu whose
///    first item is the parent itself, so "Work" and "Work/Clients" are both
///    reachable without either being spelled out as a path.
///  - **Every applied label can be removed.** Removing one that holds the
///    message's only copy does not delete the mail: `TriageEngine` carries it
///    out as a MOVE to the account's archive instead, and the toast says where
///    it went. So the menu needs no special case at all.
struct AddToFolderItems: View {
    // Passed explicitly (not via @EnvironmentObject): SwiftUI does not reliably
    // propagate the environment into `.contextMenu` content, which would leave
    // this submenu empty or crash when opened from the message-list right-click.
    let state: AppState
    /// The account(s) whose labels these are — the message's OWN, resolved by
    /// the surface. One (the overwhelmingly common case) renders flat; several
    /// — a thread genuinely spanning two of the user's addresses, or a
    /// multi-account selection — render as submenus for just those. Empty =
    /// unknown, which falls back to every account.
    var accountMaildirs: [String] = []
    /// relativePaths the message already carries.
    var current: Set<String> = []
    let onAdd: (MailFolder) -> Void
    let onRemove: (MailFolder) -> Void

    var body: some View {
        let scoped = resolvedAccounts
        if scoped.count == 1 {
            items(for: scoped[0])
        } else if !scoped.isEmpty {
            ForEach(scoped) { account in
                Menu(account.displayName) { items(for: account) }
            }
        } else if state.accounts.count <= 1, let only = state.accounts.first {
            items(for: only)
        } else {
            ForEach(state.accounts) { account in
                Menu(account.displayName) { items(for: account) }
            }
        }
    }

    private var resolvedAccounts: [Account] {
        guard !accountMaildirs.isEmpty else { return [] }
        let wanted = Set(accountMaildirs)
        return state.accounts.filter { wanted.contains($0.maildir) }
    }

    @ViewBuilder private func items(for account: Account) -> some View {
        let labels = state.folders(forAccountID: account.id).filter(\.isUserFolder)
        if !labels.isEmpty {
            nodes(FolderTree.build(labels))
            Divider()
        }
        // Always offered, even with no labels yet — otherwise a fresh account
        // opens onto a dead "No folders" item with no way forward.
        Button("New Folder…") {
            state.newFolderRequest = NewFolderRequest(accountDisplayName: account.displayName) { name in
                guard let path = FolderStore.validatedFolderPath(name) else { return }
                state.createFolder(in: account, named: path)
                // The folder cache warms ASYNC (never scan on a miss — the
                // 2026-07-08 launch crash), so construct the folder directly
                // rather than re-resolving through a cache that is still cold.
                onAdd(MailFolder.classify(accountMaildir: account.maildir, relativePath: path))
            }
        }
    }

    /// `AnyView` on purpose: a label tree is arbitrarily deep, and a recursive
    /// `some View` would define its opaque type in terms of itself (it does not
    /// compile). The erasure costs nothing here — menu content is built once
    /// when the menu opens, not on a render hot path.
    private func nodes(_ nodes: [FolderTreeNode]) -> AnyView {
        AnyView(ForEach(nodes) { node in
            if node.children.isEmpty {
                row(node)
            } else {
                Menu(node.title) {
                    // The parent is a real label too — list it first so it
                    // stays reachable now that it also opens a submenu.
                    row(node)
                    Divider()
                    self.nodes(node.children)
                }
            }
        })
    }

    @ViewBuilder private func row(_ node: FolderTreeNode) -> some View {
        if let folder = node.folder {
            let isOn = current.contains(folder.relativePath)
            Button {
                if isOn { onRemove(folder) } else { onAdd(folder) }
            } label: {
                Label(node.title, systemImage: isOn ? "checkmark" : folder.icon)
            }
        } else {
            // A synthetic container has no mailbox, so nothing to apply.
            Button(node.title) {}.disabled(true)
        }
    }
}

/// A pending "New Folder…" prompt — the `CustomSnoozeRequest` pattern: a menu
/// can't present its own text field, so it parks the intent on AppState and the
/// root view presents the alert.
struct NewFolderRequest: Identifiable {
    let id = UUID()
    let accountDisplayName: String
    /// Applies the typed name (create + label in one gesture).
    let apply: (String) -> Void
}
