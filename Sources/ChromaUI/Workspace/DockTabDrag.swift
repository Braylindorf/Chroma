// Dragging a panel's tab: where it would land, what shows it, and the same moves without a mouse.
import AppKit
import ChromaCore
import Observation
import SwiftUI

/// Where a dragged tab would land, and the bar that shows it: upright between tabs, or across the dock between groups.
struct DockSlot: Equatable {
    var place: DockPlace
    var mark: CGRect
}

/// Where the dock puts its groups and tabs, so one calculation serves them all.
struct DockDropLayout {
    struct Tab { var panel: PanelKind; var x: ClosedRange<CGFloat> }
    struct Group { var id: String; var tabs: [Tab]; var bodyHeight: CGFloat }

    static let mark: CGFloat = 2
    /// How far from the line between two groups a drop starts a new one. A tab strip keeps most of its height.
    static let reachIntoTabs: CGFloat = 6, reachIntoBody: CGFloat = 16

    var groups: [Group]
    var size: CGSize

    func slot(at point: CGPoint) -> DockSlot? {
        var top: CGFloat = 0
        for (i, group) in groups.enumerated() {
            let tabsEnd = top + PanelDock.headerHeight, end = tabsEnd + group.bodyHeight
            if point.y < top + Self.reachIntoTabs { return newGroup(above: group.id, at: top) }
            let last = i == groups.count - 1
            let reach = group.bodyHeight > 0 ? min(Self.reachIntoBody, group.bodyHeight / 3) : last ? Self.reachIntoTabs : 0
            if point.y >= end - reach, point.y < end || last {
                return newGroup(above: last ? nil : groups[i + 1].id, at: end)
            }
            if point.y < tabsEnd { return tab(in: group, at: point.x, top: top) }
            if point.y < end { return nil }
            top = end + PanelDock.splitHeight
        }
        return nil
    }

    private func newGroup(above id: String?, at y: CGFloat) -> DockSlot {
        let mark = CGRect(x: 0, y: clamp(y - Self.mark / 2, 0, max(0, size.height - Self.mark)), width: size.width, height: Self.mark)
        return DockSlot(place: .newGroup(above: id), mark: mark)
    }

    private func tab(in group: Group, at x: CGFloat, top: CGFloat) -> DockSlot {
        let next = group.tabs.first { x < ($0.x.lowerBound + $0.x.upperBound) / 2 }
        let edge = next?.x.lowerBound ?? group.tabs.last?.x.upperBound ?? 0
        let mark = CGRect(x: clamp(edge - Self.mark / 2, 0, max(0, size.width - Self.mark)), y: top + Theme.space1,
                          width: Self.mark, height: PanelDock.headerHeight - 2 * Theme.space1)
        return DockSlot(place: .tab(group: group.id, before: next?.panel), mark: mark)
    }
}

/// A dock's tab drag. Only `DockDragOverlay` observes it, so a drag redraws what follows the pointer and no panel.
@Observable
final class DockTabDrag {
    nonisolated static let space = "dock"
    /// How far a press moves before it lifts the tab. Less is a click.
    static let threshold: CGFloat = 4

    private(set) var panel: PanelKind?
    private(set) var pointer: CGPoint = .zero
    /// Nil where letting go would change nothing.
    private(set) var slot: DockSlot?

    @ObservationIgnored var size: CGSize = .zero
    /// Where each tab on screen is across the dock.
    @ObservationIgnored var tabs: [PanelKind: ClosedRange<CGFloat>] = [:]
    /// The panel whose tab was pulled, until the button comes up. After Escape it is set and `panel` isn't.
    @ObservationIgnored private(set) var source: PanelKind?
    @ObservationIgnored private var escapeMonitor: Any?
    /// A tab is being dragged, so Escape is for it and not for the canvas, whose key monitor runs first.
    private(set) static var takesEscape = false

    func move(_ panel: PanelKind, to point: CGPoint, in dock: DockArrangement) {
        if source == nil {
            source = panel
            self.panel = panel
            Self.takesEscape = true
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.keyCode == KeyCode.escape else { return event }
                giveUp()
                return nil
            }
        }
        guard self.panel != nil else { return }
        pointer = point
        let new = slot(for: panel, at: point, in: dock)
        if new != slot { slot = new }
    }

    /// Ends the drag however it went, and returns where the tab was let go.
    @discardableResult func end() -> DockPlace? {
        let place = slot?.place
        giveUp()
        source = nil
        return place
    }

    private func giveUp() {
        if panel != nil { panel = nil }
        if slot != nil { slot = nil }
        guard let escapeMonitor else { return }
        NSEvent.removeMonitor(escapeMonitor)
        self.escapeMonitor = nil
        Self.takesEscape = false
    }

    private func slot(for panel: PanelKind, at point: CGPoint, in dock: DockArrangement) -> DockSlot? {
        guard CGRect(origin: .zero, size: size).contains(point) else { return nil }
        let groups = dock.visibleGroups
        let drawn = zip(groups, PanelDock.bodyHeights(groups, total: size.height)).map { group, height in
            DockDropLayout.Group(id: group.id, tabs: group.tabs(hiding: dock.hidden).compactMap { p in
                tabs[p].map { DockDropLayout.Tab(panel: p, x: $0) }
            }, bodyHeight: height)
        }
        guard let slot = DockDropLayout(groups: drawn, size: size).slot(at: point),
              dock.moving(panel, to: slot.place) != nil else { return nil }
        return slot
    }
}

/// The tab under the pointer and the mark where it will land.
struct DockDragOverlay: View {
    let drag: DockTabDrag
    var body: some View {
        if let panel = drag.panel {
            let p = drag.pointer
            // Beside the pointer, where it covers no mark, and on the side away from the window's edge.
            let onLeft = p.x > drag.size.width / 2
            let above = p.y + Theme.space3 + PanelDock.headerHeight > drag.size.height
            ZStack(alignment: .topLeading) {
                if let mark = drag.slot?.mark {
                    Rectangle()
                        .fill(Theme.accent)
                        .frame(width: mark.width, height: mark.height)
                        .offset(x: mark.minX, y: mark.minY)
                }
                Color.clear.frame(width: 0, height: 0)
                    .overlay(alignment: Alignment(horizontal: onLeft ? .trailing : .leading, vertical: above ? .bottom : .top)) { label(panel) }
                    .offset(x: p.x + (onLeft ? -Theme.space2 : Theme.space2), y: p.y + (above ? -Theme.space3 : Theme.space3))
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func label(_ panel: PanelKind) -> some View {
        Text(panel.title)
            .font(Theme.textTabSelected)
            .foregroundStyle(Theme.fg)
            .fixedSize()
            .padding(.horizontal, Theme.space2)
            .frame(height: PanelDock.headerHeight)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.lineStrong))
    }
}

struct DockTabMenu: View {
    let panel: PanelKind
    /// The ones that can be made.
    let moves: [DockMove]
    let layout: WorkspaceLayout

    var body: some View {
        ForEach(DockMove.allCases) { move in
            Button(move.title) { layout.move(panel, move) }
                .disabledMenuItem(because: moves.contains(move) ? nil : move.unavailableReason)
        }
    }
}
