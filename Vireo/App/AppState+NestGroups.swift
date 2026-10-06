import Foundation

/// Nest-group intents (sidebar "Work things" groups over Nests) — purely
/// presentational state: a group is a name + icon/color; its position lives
/// in `nestSidebarOrder`, the ONE unified top-level sequence where groups
/// interleave freely among loose nests. Membership is each nest's `group`
/// field (the Template.folder shape). Nothing here ever touches a nest's
/// query, identity, badge, or settings.
extension AppState {

    // MARK: - Reading

    /// A group's members, in `savedSearches` array order.
    func savedSearches(inNestGroup name: String) -> [SavedSearch] {
        savedSearches.filter { $0.group == name }
    }

    /// The NESTS section's unified top-level sequence — loose-nest and group
    /// ids interleaved, always reconciled against the live nests/groups. The
    /// sidebar renders exactly this; drops rewrite `nestSidebarOrder`.
    var nestSidebarDisplayOrder: [String] {
        Self.mergedNestSidebarOrder(nestSidebarOrder, nests: savedSearches, groups: nestGroups)
    }

    /// Reconcile a stored unified order against reality (pure — the
    /// adoptedNestGroups twin): drop ids that no longer exist (deleted nests
    /// or groups, nests that are now grouped, duplicates), then append what's
    /// missing — loose nests in `savedSearches` order, then groups in
    /// `nestGroups` order. An EMPTY stored order therefore yields the
    /// pre-unification layout exactly: loose nests first, groups after.
    nonisolated static func mergedNestSidebarOrder(_ order: [String], nests: [SavedSearch],
                                                   groups: [NestGroup]) -> [String] {
        let looseIDs = nests.filter { $0.group == nil }.map(\.id)
        let groupIDs = groups.map(\.id)
        let valid = Set(looseIDs).union(groupIDs)
        var out: [String] = []
        var seen: Set<String> = []
        for id in order where valid.contains(id) && seen.insert(id).inserted { out.append(id) }
        for id in looseIDs where seen.insert(id).inserted { out.append(id) }
        for id in groupIDs where seen.insert(id).inserted { out.append(id) }
        return out
    }

    /// Move `id` to insertion slot `index` within a unified order (pure — the
    /// SidebarDnD slot model, same own-removal adjustment as moveTemplateFolder).
    /// An id not yet in the order (a nest leaving its group for a top-level
    /// position) inserts at the slot directly.
    nonisolated static func reorderedNestSidebarOrder(_ order: [String], moving id: String,
                                                      toIndex index: Int) -> [String] {
        var out = order
        if let from = out.firstIndex(of: id) {
            out.remove(at: from)
            out.insert(id, at: min(max(from < index ? index - 1 : index, 0), out.count))
        } else {
            out.insert(id, at: min(max(index, 0), out.count))
        }
        return out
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
        // Rewrite the group's name-keyed id in the unified order FIRST (merge
        // against the pre-rename groups, where the old id is still valid).
        let merged = nestSidebarDisplayOrder
        nestGroups[i].name = trimmed
        let oldID = SidebarRoute.nestGroup(oldName).rawString
        let newID = SidebarRoute.nestGroup(trimmed).rawString
        nestSidebarOrder = merged.map { $0 == oldID ? newID : $0 }
        for j in savedSearches.indices where savedSearches[j].group == oldName {
            savedSearches[j].group = trimmed
        }
        if sidebarSelection == .nestGroup(oldName) { sidebarSelection = .nestGroup(trimmed) }
        saveConfig()
    }

    /// Delete a group: members return to the TOP LEVEL — nests are never
    /// deleted with their group (organization, not content). In the unified
    /// order the group's entry EXPANDS into its members' ids, so they land
    /// adjacent to where the group sat (locality, not an append at the end).
    func deleteNestGroup(_ name: String) {
        let merged = nestSidebarDisplayOrder
        let memberIDs = savedSearches.filter { $0.group == name }.map(\.id)
        for i in savedSearches.indices where savedSearches[i].group == name {
            savedSearches[i].group = nil
        }
        nestGroups.removeAll { $0.name == name }
        let groupID = SidebarRoute.nestGroup(name).rawString
        nestSidebarOrder = merged.flatMap { $0 == groupID ? memberIDs : [$0] }
        if sidebarSelection == .nestGroup(name) { sidebarSelection = .inbox }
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

    /// Drag-reorder a group to insertion slot `index` in the UNIFIED top-level
    /// sequence — groups interleave freely among loose nests. The `nestGroups`
    /// array itself is untouched (it no longer encodes display order).
    func moveNestGroup(named name: String, toIndex index: Int) {
        guard nestGroups.contains(where: { $0.name == name }) else { return }
        nestSidebarOrder = Self.reorderedNestSidebarOrder(nestSidebarDisplayOrder,
                                                          moving: SidebarRoute.nestGroup(name).rawString,
                                                          toIndex: index)
        saveConfig()
    }

    // MARK: - Membership + order

    /// Move a nest to a group (nil = top level). Into a group, `slot` is the
    /// insertion slot among its MEMBERS (the `savedSearches` array stays the
    /// member-order truth). To the top level, `slot` is a position in the
    /// UNIFIED sequence — a nest dragged out of its group lands exactly where
    /// it was dropped, interleaved among loose nests and group headers (nil =
    /// end of the section). Moving into an unknown group name creates the
    /// group (adopt + append).
    func moveSavedSearch(named name: String, toGroup group: String?, atIndex slot: Int? = nil) {
        // Canonicalize onto an existing group that differs only in case (MCP
        // agents type freely) — never mint a visually duplicate "work"/"Work".
        let canonical = group.flatMap { g in
            nestGroups.first(where: { $0.name.caseInsensitiveCompare(g) == .orderedSame })?.name ?? g
        }
        let trimmed = canonical?.trimmingCharacters(in: .whitespaces)
        let target: String? = (trimmed?.isEmpty ?? true) ? nil : trimmed   // "" = top level
        guard let nestID = savedSearches.first(where: { $0.name == name })?.id else { return }
        let merged = nestSidebarDisplayOrder   // pre-move snapshot
        if let target {
            guard let reordered = Self.reorderedSavedSearches(savedSearches, moving: name,
                                                              toGroup: target, atIndex: slot)
            else { return }
            savedSearches = reordered
            if !nestGroups.contains(where: { $0.name == target }) {
                nestGroups.append(NestGroup(name: target))   // adopt the newcomer
            }
            nestSidebarOrder = merged.filter { $0 != nestID }   // grouped: leaves the top level
        } else {
            let wasGrouped = savedSearches.first(where: { $0.name == name })?.group != nil
            if !wasGrouped && slot == nil { return }   // already loose, nowhere to go
            if let reordered = Self.reorderedSavedSearches(savedSearches, moving: name,
                                                           toGroup: nil, atIndex: nil) {
                savedSearches = reordered   // clears membership (nil = already loose)
            }
            if let slot {
                nestSidebarOrder = Self.reorderedNestSidebarOrder(merged, moving: nestID,
                                                                  toIndex: slot)
            } else {
                // No slot: the merge's append rule — end of the section.
                nestSidebarOrder = Self.mergedNestSidebarOrder(merged, nests: savedSearches,
                                                               groups: nestGroups)
            }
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
