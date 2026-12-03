// The right-hand panel dock's layout, shared by every window and persisted.
import Foundation
import Observation
import SwiftUI

/// One tab group in the dock: its panels in tab order, the visible tab and whether it's collapsed.
public struct DockGroup: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var panels: [String]
    public var selected: String
    public var collapsed: Bool
    /// Share of the dock's spare height while expanded.
    public var weight: Double
}

@Observable
@MainActor
public final class WorkspaceLayout {
    public static let shared = WorkspaceLayout()

    public var groups: [DockGroup] { didSet { save() } }
    public var hiddenPanels: Set<String> { didSet { save() } }
    public var dockWidth: Double { didSet { save() } }

    public static let minDockWidth = 253.0
    public static let maxDockWidth = 552.0

    static let defaultGroups: [DockGroup] = [
        DockGroup(
            id: "color",
            panels: [
                PanelKind.color.rawValue,
                PanelKind.swatches.rawValue,
                PanelKind.gradients.rawValue,
                PanelKind.patterns.rawValue,
            ],
            selected: PanelKind.color.rawValue,
            collapsed: false,
            weight: 0.9
        ),
        DockGroup(id: "properties", panels: [PanelKind.properties.rawValue, PanelKind.adjustments.rawValue], selected: PanelKind.properties.rawValue, collapsed: false, weight: 1),
        DockGroup(id: "layers", panels: [PanelKind.layers.rawValue, PanelKind.paths.rawValue], selected: PanelKind.layers.rawValue,
                  collapsed: false, weight: 1.6),
        DockGroup(id: "history", panels: [PanelKind.history.rawValue, PanelKind.navigator.rawValue, PanelKind.histogram.rawValue, PanelKind.info.rawValue],
                  selected: PanelKind.history.rawValue, collapsed: true, weight: 0.9),
    ]

    struct Stored: Codable { var groups: [DockGroup]; var hidden: [String]; var width: Double }
    static let legacyKeyV1 = "chroma.workspaceLayout.v1"
    static let key = "chroma.workspaceLayout.v2"

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let s = try? JSONDecoder().decode(Stored.self, from: data) {
            groups = Self.reconcile(s.groups)
            hiddenPanels = Set(s.hidden.filter { PanelKind(rawValue: $0) != nil })
            dockWidth = min(max(s.width, Self.minDockWidth), Self.maxDockWidth)
        } else if let legacyData = defaults.data(forKey: Self.legacyKeyV1),
                  let s = try? JSONDecoder().decode(Stored.self, from: legacyData) {
            // Migrate v1 layout: keep user's tab arrangement and hidden state, insert any new panels
            // (Gradients, Patterns) beside Swatches, and widen narrow/old-default widths once.
            groups = Self.reconcile(s.groups)
            hiddenPanels = Set(s.hidden.filter { PanelKind(rawValue: $0) != nil })
            dockWidth = min(max(s.width, Double(Theme.panelWidth)), Self.maxDockWidth)
            save()
        } else {
            groups = Self.defaultGroups
            hiddenPanels = []
            dockWidth = Double(Theme.panelWidth)
        }
    }

    private static func reconcile(_ storedGroups: [DockGroup]) -> [DockGroup] {
        let valid = Set(PanelKind.allCases.map(\.rawValue))
        var seen = Set<String>()
        var result: [DockGroup] = []
        for var g in storedGroups {
            g.panels = g.panels.filter { valid.contains($0) && seen.insert($0).inserted }
            guard !g.panels.isEmpty else { continue }
            if !g.panels.contains(g.selected) { g.selected = g.panels[0] }
            result.append(g)
        }
        guard !result.isEmpty else { return defaultGroups }

        let missing = PanelKind.allCases.map(\.rawValue).filter { !seen.contains($0) }
        for raw in missing {
            // Paths joins Layers as its next tab, wherever the user keeps Layers (the Layers/Paths group).
            if raw == PanelKind.paths.rawValue,
               let gi = result.firstIndex(where: { $0.panels.contains(PanelKind.layers.rawValue) }),
               let li = result[gi].panels.firstIndex(of: PanelKind.layers.rawValue) {
                result[gi].panels.insert(raw, at: li + 1)
                continue
            }
            if raw == PanelKind.gradients.rawValue || raw == PanelKind.patterns.rawValue {
                if let gi = result.firstIndex(where: { $0.panels.contains(PanelKind.swatches.rawValue) }) {
                    let insertAfter = raw == PanelKind.patterns.rawValue
                        ? (result[gi].panels.firstIndex(of: PanelKind.gradients.rawValue) ?? result[gi].panels.firstIndex(of: PanelKind.swatches.rawValue)!)
                        : result[gi].panels.firstIndex(of: PanelKind.swatches.rawValue)!
                    result[gi].panels.insert(raw, at: insertAfter + 1)
                    continue
                }
            }
            if let def = defaultGroups.first(where: { $0.panels.contains(raw) }),
               let gi = result.firstIndex(where: { $0.id == def.id }) {
                result[gi].panels.append(raw)
            } else {
                result[0].panels.append(raw)
            }
        }
        return result
    }

    private func save() {
        let s = Stored(groups: groups, hidden: Array(hiddenPanels), width: dockWidth)
        if let data = try? JSONEncoder().encode(s) { defaults.set(data, forKey: Self.key) }
    }

    public func isVisible(_ p: PanelKind) -> Bool { !hiddenPanels.contains(p.rawValue) }

    /// Window ▸ <panel>: shows (and focuses the tab of) a hidden panel, or hides a visible one.
    public func toggle(_ p: PanelKind) {
        if isVisible(p) { hiddenPanels.insert(p.rawValue) } else { show(p) }
    }

    public func show(_ p: PanelKind) {
        hiddenPanels.remove(p.rawValue)
        guard let i = groups.firstIndex(where: { $0.panels.contains(p.rawValue) }) else { return }
        groups[i].selected = p.rawValue
        groups[i].collapsed = false
    }

    public func select(_ p: PanelKind, in groupID: String) {
        guard let i = groups.firstIndex(where: { $0.id == groupID }) else { return }
        if groups[i].selected == p.rawValue { groups[i].collapsed.toggle() } else {
            groups[i].selected = p.rawValue; groups[i].collapsed = false
        }
    }

    var arrangement: DockArrangement { DockArrangement(groups: groups, hidden: hiddenPanels) }

    /// Puts a panel's tab somewhere else in the dock. False, with nothing saved, when that changes nothing.
    @discardableResult func move(_ p: PanelKind, to place: DockPlace) -> Bool {
        guard let dock = arrangement.moving(p, to: place) else { return false }
        groups = dock.groups
        return true
    }

    @discardableResult func move(_ p: PanelKind, _ move: DockMove) -> Bool {
        arrangement.place(for: move, moving: p).map { self.move(p, to: $0) } ?? false
    }

    public func toggleCollapsed(_ groupID: String) {
        guard let i = groups.firstIndex(where: { $0.id == groupID }) else { return }
        groups[i].collapsed.toggle()
    }

    public func reset() {
        groups = Self.defaultGroups; hiddenPanels = []; dockWidth = Double(Theme.panelWidth)
    }

    /// Visible panels of a group, in tab order.
    public func visiblePanels(_ g: DockGroup) -> [PanelKind] {
        g.tabs(hiding: hiddenPanels)
    }
}
