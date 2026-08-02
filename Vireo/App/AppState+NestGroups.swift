import Foundation

/// Nest-group intents (sidebar "Work things" groups over Nests) — purely
/// presentational state: a group is a name + icon/color + strip position
/// (`nestGroups` array order); membership is each nest's `group` field
/// (the Template.folder shape). Nothing here ever touches a nest's query,
/// identity, badge, or settings.
extension AppState {

    // MARK: - Reading

    /// Nests at the top level (no group), in `savedSearches` array order.
    var topLevelSavedSearches: [SavedSearch] {
        savedSearches.filter { $0.group == nil }
    }

    /// A group's members, in `savedSearches` array order.
    func savedSearches(inNestGroup name: String) -> [SavedSearch] {
        savedSearches.filter { $0.group == name }
    }

    // MARK: - Group CRUD

    /// Create an EMPTY group. No-op (false) on a blank or duplicate name
    /// (case-insensitive — the template-folder rule).
    @discardableResult
    func createNestGroup(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              !nestGroups.contains(where: {
                  $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
              }) else { return false }
        nestGroups.append(NestGroup(name: trimmed))
        saveConfig()
        return true
    }

    /// Rename a group: remaps member `group` fields, the strip entry, and a
    /// selected `nestgroup:` sidebar selection (groups are name-keyed — the
    /// pre-uuid renameSavedSearch shape). Case-insensitive dup guard refuses,
    /// except a pure case change of the same group.
    func renameNestGroup(_ oldName: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != oldName,
              let i = nestGroups.firstIndex(where: { $0.name == oldName }) else { return }
        if nestGroups.contains(where: {
            $0.name != oldName && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) { return }
        nestGroups[i].name = trimmed
        for j in savedSearches.indices where savedSearches[j].group == oldName {
            savedSearches[j].group = trimmed
        }
        if sidebarSelection == "nestgroup:\(oldName)" { sidebarSelection = "nestgroup:\(trimmed)" }
        saveConfig()
    }

    /// Delete a group: members return to the TOP LEVEL — nests are never
    /// deleted with their group (organization, not content).
    func deleteNestGroup(_ name: String) {
        for i in savedSearches.indices where savedSearches[i].group == name {
            savedSearches[i].group = nil
        }
        nestGroups.removeAll { $0.name == name }
        if sidebarSelection == "nestgroup:\(name)" { sidebarSelection = "inbox" }
        saveConfig()
    }

    /// Group-row "Change Icon…" — same nil semantics as the nest version
    /// (nil icon = the stock group symbol; nil color = the default grey).
    func setNestGroupStyle(_ name: String, icon: String?, color: String?) {
        guard let i = nestGroups.firstIndex(where: { $0.name == name }) else { return }
        nestGroups[i].icon = icon
        nestGroups[i].color = color
        saveConfig()
    }

    /// Drag-reorder a group to `index` within the strip (insertion semantics —
    /// the SidebarDnD slot model, same math as moveTemplateFolder).
    func moveNestGroup(named name: String, toIndex index: Int) {
        guard let from = nestGroups.firstIndex(where: { $0.name == name }) else { return }
        let moved = nestGroups.remove(at: from)
        nestGroups.insert(moved, at: min(max(from < index ? index - 1 : index, 0), nestGroups.count))
        saveConfig()
    }

    // MARK: - Membership + order

    /// Move a nest to a group (nil = top level), optionally to a precise slot
    /// within that section (nil = keep position / append on section change).
    /// The `savedSearches` ARRAY is the order truth within each section.
    /// Moving into an unknown group name creates the group (adopt + append).
    func moveSavedSearch(named name: String, toGroup group: String?, atIndex slot: Int? = nil) {
        // Canonicalize onto an existing group that differs only in case (MCP
        // agents type freely) — never mint a visually duplicate "work"/"Work".
        let canonical = group.flatMap { g in
            nestGroups.first(where: { $0.name.caseInsensitiveCompare(g) == .orderedSame })?.name ?? g
        }
        guard let reordered = Self.reorderedSavedSearches(savedSearches, moving: name,
                                                          toGroup: canonical, atIndex: slot)
        else { return }
        savedSearches = reordered
        if let value = reordered.first(where: { $0.name == name })?.group,
           !nestGroups.contains(where: { $0.name == value }) {
            nestGroups.append(NestGroup(name: value))   // adopt the newcomer
        }
        saveConfig()
    }

    /// The pure move arithmetic (test-pinned — "pure logic in nonisolated
    /// statics"; the reorderedTemplates twin). `slot` is an INSERTION index in
    /// the pre-removal section (SidebarDnD semantics). nil result = no change.
    nonisolated static func reorderedSavedSearches(_ nests: [SavedSearch], moving name: String,
                                                   toGroup group: String?,
                                                   atIndex slot: Int?) -> [SavedSearch]? {
        guard let from = nests.firstIndex(where: { $0.name == name }) else { return nil }
        let trimmed = group?.trimmingCharacters(in: .whitespaces)
        let value = (trimmed?.isEmpty ?? true) ? nil : trimmed
        guard nests[from].group != value || slot != nil else { return nil }
        var adjustedSlot = slot
        if let slot, nests[from].group == value,
           let preIdx = nests.filter({ $0.group == value })
               .firstIndex(where: { $0.name == name }),
           preIdx < slot {
            adjustedSlot = slot - 1
        }
        var out = nests
        var moved = out.remove(at: from)
        moved.group = value
        let section = out.enumerated().filter { $0.element.group == value }
        let target: Int
        if let adjustedSlot, adjustedSlot < section.count {
            target = section[adjustedSlot].offset
        } else if let last = section.last {
            target = last.offset + 1
        } else {
            target = out.count
        }
        out.insert(moved, at: min(target, out.count))
        return out
    }

    /// Pure adopt pass (loadConfig/applyJSON): any membership naming a group
    /// with no entry appends one, so a hand-edited config still renders every
    /// grouped nest. Order and existing entries are untouched.
    nonisolated static func adoptedNestGroups(_ groups: [NestGroup],
                                              members: [SavedSearch]) -> [NestGroup] {
        var out = groups
        for name in members.compactMap(\.group)
        where !out.contains(where: { $0.name == name }) {
            out.append(NestGroup(name: name))
        }
        return out
    }
}
