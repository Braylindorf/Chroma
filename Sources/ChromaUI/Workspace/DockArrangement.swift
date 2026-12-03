// How panels are grouped in the dock, and the moves that rearrange them. Every move keeps each panel exactly once.

/// Where a panel's tab can go. Hidden panels have no tab, so places are named by the visible ones.
enum DockPlace: Hashable {
    /// In a group, before one of its tabs. Nil is after the last.
    case tab(group: String, before: PanelKind?)
    /// In a new group above another. Nil is at the bottom of the dock.
    case newGroup(above: String?)
}

/// The moves a tab's context menu and accessibility actions offer.
enum DockMove: CaseIterable, Identifiable {
    case left, right, groupAbove, groupBelow, newGroup
    var id: Self { self }

    var title: String {
        switch self {
        case .left: "Move Left"
        case .right: "Move Right"
        case .groupAbove: "Move to Group Above"
        case .groupBelow: "Move to Group Below"
        case .newGroup: "Move to New Group"
        }
    }

    /// Why the move can't be made when `DockArrangement.place(for:moving:)` finds no place.
    var unavailableReason: String {
        switch self {
        case .left: "This is the first tab in its group."
        case .right: "This is the last tab in its group."
        case .groupAbove: "There is no group above this one."
        case .groupBelow: "There is no group below this one."
        case .newGroup: "This panel is already alone in its group."
        }
    }
}

extension DockGroup {
    /// The group's tabs, in order.
    func tabs(hiding hidden: Set<String>) -> [PanelKind] {
        panels.compactMap { hidden.contains($0) ? nil : PanelKind(rawValue: $0) }
    }
}

struct DockArrangement: Equatable {
    var groups: [DockGroup]
    var hidden: Set<String> = []

    /// The groups that show at least one tab.
    var visibleGroups: [DockGroup] { groups.filter { !$0.tabs(hiding: hidden).isEmpty } }

    private var visibleTabs: [[PanelKind]] { visibleGroups.map { $0.tabs(hiding: hidden) } }

    /// The dock with a visible panel's tab at `place`, selected and in an open group. Nil when the dock would look the
    /// same or the place is gone.
    func moving(_ panel: PanelKind, to place: DockPlace) -> DockArrangement? {
        guard let from = groups.firstIndex(where: { $0.tabs(hiding: hidden).contains(panel) }) else { return nil }
        var dock = self
        switch place {
        case .tab(let id, let next):
            guard next != panel, let to = groups.firstIndex(where: { $0.id == id }) else { return nil }
            if let next, !groups[to].tabs(hiding: hidden).contains(next) { return nil }
            dock.groups[from].remove(panel, hiding: hidden)
            dock.groups[to].insert(panel, before: next)
            if dock.groups[from].panels.isEmpty { dock.groups.remove(at: from) }
        case .newGroup(let next):
            if let next, !groups.contains(where: { $0.id == next }) { return nil }
            // Alone in its group, it can't go above itself.
            if next == groups[from].id, groups[from].panels == [panel.rawValue] { return nil }
            dock.groups[from].remove(panel, hiding: hidden)
            let new = dock.groups[from].panels.isEmpty ? dock.groups.remove(at: from)
                : DockGroup(id: unusedID(for: panel), panels: [], selected: "", collapsed: false, weight: dock.evenShare)
            let index = next.flatMap { id in dock.groups.firstIndex { $0.id == id } } ?? dock.groups.endIndex
            dock.groups.insert(new, at: index)
            dock.groups[index].insert(panel, before: nil)
        }
        // Passing only hidden panels isn't a move.
        return dock.visibleTabs == visibleTabs ? nil : dock
    }

    /// Where `move` takes a panel, or nil when it can't.
    func place(for move: DockMove, moving panel: PanelKind) -> DockPlace? {
        let shown = visibleGroups
        guard let at = shown.firstIndex(where: { $0.tabs(hiding: hidden).contains(panel) }) else { return nil }
        let group = shown[at], tabs = group.tabs(hiding: hidden)
        guard let i = tabs.firstIndex(of: panel) else { return nil }
        switch move {
        case .left: return i > 0 ? .tab(group: group.id, before: tabs[i - 1]) : nil
        case .right: return i + 1 < tabs.count ? .tab(group: group.id, before: i + 2 < tabs.count ? tabs[i + 2] : nil) : nil
        case .groupAbove: return at > 0 ? .tab(group: shown[at - 1].id, before: nil) : nil
        case .groupBelow: return at + 1 < shown.count ? .tab(group: shown[at + 1].id, before: nil) : nil
        case .newGroup: return tabs.count > 1 ? .newGroup(above: visibleGroup(after: group.id)) : nil
        }
    }

    /// The moves that can be made with a group's tabs.
    func moves(in group: DockGroup) -> [PanelKind: [DockMove]] {
        Dictionary(uniqueKeysWithValues: group.tabs(hiding: hidden).map { p in (p, DockMove.allCases.filter { place(for: $0, moving: p) != nil }) })
    }

    private func visibleGroup(after id: String) -> String? {
        visibleGroups.drop { $0.id != id }.dropFirst().first?.id
    }

    /// The weight that gives a new group as much height as the open ones have on average.
    private var evenShare: Double {
        let open = visibleGroups.filter { !$0.collapsed }
        return open.isEmpty ? 1 : open.reduce(0) { $0 + $1.weight } / Double(open.count)
    }

    /// The panel's own name when no group has it, as the default groups are named for theirs.
    private func unusedID(for panel: PanelKind) -> String {
        let taken = Set(groups.map(\.id))
        var id = panel.rawValue, n = 2
        while taken.contains(id) { id = "\(panel.rawValue)-\(n)"; n += 1 }
        return id
    }
}

private extension DockGroup {
    /// Takes a panel out. When it was the one showing, the next tab shows, or the one before if it was the last.
    mutating func remove(_ panel: PanelKind, hiding hidden: Set<String>) {
        let tabs = tabs(hiding: hidden)
        let showing = tabs.first { $0.rawValue == selected } ?? tabs.first
        panels.removeAll { $0 == panel.rawValue }
        guard showing == panel, let i = tabs.firstIndex(of: panel) else { return }
        let neighbor = i + 1 < tabs.count ? tabs[i + 1] : i > 0 ? tabs[i - 1] : nil
        selected = neighbor?.rawValue ?? panels.first ?? ""
    }

    /// Adds a panel before another, or at the end, and shows it.
    mutating func insert(_ panel: PanelKind, before next: PanelKind?) {
        panels.insert(panel.rawValue, at: next.flatMap { panels.firstIndex(of: $0.rawValue) } ?? panels.endIndex)
        selected = panel.rawValue
        collapsed = false
    }
}
