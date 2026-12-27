@testable import ChromaUI
import Foundation
import Testing

/// The moves behind dragging a panel's tab, its context menu and its accessibility actions.
@MainActor
struct DockArrangementTests {
    private func group(_ id: String, _ panels: [PanelKind], selected: PanelKind? = nil, collapsed: Bool = false, weight: Double = 1) -> DockGroup {
        DockGroup(id: id, panels: panels.map(\.rawValue), selected: (selected ?? panels[0]).rawValue, collapsed: collapsed, weight: weight)
    }

    private var standard: DockArrangement { DockArrangement(groups: WorkspaceLayout.defaultGroups) }

    private func tabs(_ a: DockArrangement) -> [[PanelKind]] { a.groups.map { $0.panels.compactMap(PanelKind.init(rawValue:)) } }

    private func moved(_ a: DockArrangement, _ p: PanelKind, _ place: DockPlace) throws -> DockArrangement {
        try #require(a.moving(p, to: place), "\(p) to \(place)")
    }

    // MARK: Every move

    /// Every place in the default dock and in one with collapsed groups, a panel alone in its group and hidden panels.
    @Test func everyMoveKeepsEachPanelOnceAndTheOthersInOrder() throws {
        let mixed = DockArrangement(groups: [
            group("a", [.color, .swatches, .gradients], selected: .swatches, weight: 0.9),
            group("b", [.layers], weight: 1.6),
            group("c", [.info, .navigator], collapsed: true, weight: 0.4),
            group("d", [.histogram]),
            group("e", [.properties, .paths, .patterns, .adjustments, .history], selected: .paths, weight: 2),
        ], hidden: ["gradients", "navigator", "histogram", "properties", "patterns"])
        for start in [standard, mixed] {
            var changes = 0
            for panel in PanelKind.allCases {
                let places = start.groups.flatMap { g in
                    [DockPlace.newGroup(above: g.id), .tab(group: g.id, before: nil)] + PanelKind.allCases.map { .tab(group: g.id, before: $0) }
                } + [.newGroup(above: nil), .newGroup(above: "gone"), .tab(group: "gone", before: nil)]
                for place in places {
                    guard let end = start.moving(panel, to: place) else { continue }
                    changes += 1
                    #expect(end.visibleGroups.map { $0.tabs(hiding: end.hidden) } != start.visibleGroups.map { $0.tabs(hiding: start.hidden) }, "\(panel) to \(place)")
                    let flat = end.groups.flatMap(\.panels)
                    #expect(flat.count == PanelKind.allCases.count && Set(flat).count == flat.count, "\(panel) to \(place)")
                    #expect(Set(end.groups.map(\.id)).count == end.groups.count && end.groups.allSatisfy { !$0.panels.isEmpty && $0.weight > 0 })
                    #expect(end.hidden == start.hidden && !start.hidden.contains(panel.rawValue))
                    let home = try #require(end.groups.first { $0.panels.contains(panel.rawValue) })
                    #expect(home.selected == panel.rawValue && !home.collapsed, "\(panel) to \(place): selected in an open group")
                    for g in end.groups {
                        #expect(g.panels.contains(g.selected))
                        guard let before = start.groups.first(where: { $0.id == g.id }) else { continue }
                        // Shown or hidden, the panels that stayed keep their order.
                        #expect(g.panels.filter { $0 != panel.rawValue } == before.panels.filter { $0 != panel.rawValue }, "\(panel) to \(place)")
                        #expect(g.weight == before.weight, "\(panel) to \(place): the others keep their proportions")
                        if g.id != home.id { #expect(g.collapsed == before.collapsed) }
                    }
                }
            }
            #expect(changes > 50)
        }
    }

    // MARK: Reordering

    @Test func aTabMovesWithinItsGroup() throws {
        #expect(tabs(try moved(standard, .patterns, .tab(group: "color", before: .color)))[0] == [.patterns, .color, .swatches, .gradients])
        #expect(tabs(try moved(standard, .color, .tab(group: "color", before: .patterns)))[0] == [.swatches, .gradients, .color, .patterns])
        #expect(tabs(try moved(standard, .color, .tab(group: "color", before: nil)))[0] == [.swatches, .gradients, .patterns, .color])
    }

    @Test func aPlaceThatChangesNothingIsRefused() {
        var a = standard
        for (panel, place) in [(PanelKind.color, DockPlace.tab(group: "color", before: .color)), (.color, .tab(group: "color", before: .swatches)),
                               (.patterns, .tab(group: "color", before: nil))] {
            #expect(a.moving(panel, to: place) == nil, "\(panel) to \(place)")
        }
        // Hidden panels between two tabs don't make a place of their own.
        a.hidden = ["swatches", "gradients"]
        #expect(a.moving(.color, to: .tab(group: "color", before: .patterns)) == nil)
        #expect(a.moving(.swatches, to: .tab(group: "layers", before: nil)) == nil, "a hidden panel has no tab to move")
        #expect(a.moving(.layers, to: .tab(group: "color", before: .gradients)) == nil, "nor is one a place")
        // A panel alone in its group is in a new group already.
        let alone = DockArrangement(groups: [group("a", [.color]), group("b", [.layers, .paths], selected: .layers), group("c", [.info])], hidden: ["paths"])
        for above in ["b", "c"] { #expect(alone.moving(.layers, to: .newGroup(above: above)) == nil) }
        for above in ["a", "b"] { #expect(alone.moving(.color, to: .newGroup(above: above)) == nil) }
        for above in ["c", nil] { #expect(alone.moving(.info, to: .newGroup(above: above)) == nil) }
    }

    @Test func hiddenPanelsKeepTheirPlace() throws {
        var a = standard
        a.hidden = ["swatches"]
        a = try moved(a, .patterns, .tab(group: "color", before: .gradients))
        #expect(tabs(a)[0] == [.color, .swatches, .patterns, .gradients])
        a = try moved(a, .color, .tab(group: "layers", before: .paths))
        #expect(tabs(a)[0] == [.swatches, .patterns, .gradients])
        #expect(a.groups[0].selected == "patterns", "a hidden neighbor isn't selected")
    }

    // MARK: Between groups

    @Test func theGroupLeftBehindSelectsANeighbor() throws {
        #expect(try moved(standard, .color, .tab(group: "layers", before: nil)).groups[0].selected == "swatches", "the tab after it")
        var a = standard
        a.groups[0].selected = "patterns"
        #expect(try moved(a, .patterns, .tab(group: "layers", before: nil)).groups[0].selected == "gradients", "the tab before the last one")
        #expect(try moved(a, .swatches, .tab(group: "layers", before: nil)).groups[0].selected == "patterns", "its selection stays when another tab leaves")
        // With its selected panel hidden, a group shows its first tab.
        a.hidden = ["patterns"]
        #expect(try moved(a, .color, .tab(group: "layers", before: nil)).groups[0].selected == "swatches")
    }

    @Test func aCollapsedGroupOpensForWhatLandsInIt() throws {
        let a = try moved(standard, .paths, .tab(group: "history", before: .info))
        #expect(a.groups[3] == group("history", [.history, .navigator, .histogram, .paths, .info], selected: .paths, weight: 0.9))
        // Leaving a collapsed group doesn't open it.
        #expect(try moved(standard, .info, .tab(group: "layers", before: nil)).groups[3].collapsed)
    }

    @Test func theLastPanelOutRemovesItsGroup() throws {
        let a = DockArrangement(groups: [group("a", [.color], weight: 2), group("b", [.layers], weight: 0.5), group("c", [.info, .paths], weight: 1)])
        #expect(try moved(a, .color, .tab(group: "b", before: .layers)).groups
            == [group("b", [.color, .layers], weight: 0.5), group("c", [.info, .paths], weight: 1)])
        // Hidden panels hold their group's place for when they are shown.
        var b = a
        b.hidden = ["paths"]
        b = try moved(b, .info, .tab(group: "a", before: nil))
        #expect(b.groups.last == group("c", [.paths], weight: 1) && b.visibleGroups.map(\.id) == ["a", "b"])
    }

    // MARK: New groups

    @Test func aPanelStartsANewGroupBetweenOthers() throws {
        for (above, index) in [("color", 0), ("properties", 1), ("layers", 2), ("history", 3), (nil, 4)] as [(String?, Int)] {
            let a = try moved(standard, .swatches, .newGroup(above: above))
            #expect(a.groups.count == 5)
            #expect(tabs(a)[index] == [.swatches])
            // An even share of the open groups' height: 0.9, 1 and 1.6.
            #expect(abs(a.groups[index].weight - 3.5 / 3) < 1e-9)
        }
        var closed = standard
        for i in closed.groups.indices { closed.groups[i].collapsed = true }
        #expect(try moved(closed, .swatches, .newGroup(above: nil)).groups[4].weight == 1)
    }

    @Test func aPanelAloneTakesItsGroupAlong() throws {
        let a = DockArrangement(groups: [group("a", [.color]), group("b", [.layers, .paths]), group("c", [.info], collapsed: true, weight: 0.4)])
        #expect(try moved(a, .info, .newGroup(above: "a")).groups == [group("c", [.info], weight: 0.4), a.groups[0], a.groups[1]])
        #expect(try moved(a, .color, .newGroup(above: nil)).groups == [a.groups[1], a.groups[2], a.groups[0]])
    }

    // MARK: Without a mouse

    @Test func theCommandsFindTheirPlaceOrHaveNone() {
        let a = standard
        #expect(a.place(for: .left, moving: .color) == nil && a.place(for: .right, moving: .patterns) == nil)
        #expect(a.place(for: .groupAbove, moving: .color) == nil && a.place(for: .groupBelow, moving: .info) == nil)
        #expect(a.place(for: .left, moving: .gradients) == .tab(group: "color", before: .swatches))
        #expect(a.place(for: .right, moving: .swatches) == .tab(group: "color", before: .patterns))
        #expect(a.place(for: .right, moving: .gradients) == .tab(group: "color", before: nil))
        #expect(a.place(for: .groupAbove, moving: .layers) == .tab(group: "properties", before: nil))
        #expect(a.place(for: .groupBelow, moving: .layers) == .tab(group: "history", before: nil))
        #expect(a.place(for: .newGroup, moving: .layers) == .newGroup(above: "history"))
        #expect(a.place(for: .newGroup, moving: .info) == .newGroup(above: nil))
    }

    /// Hidden panels and groups with none showing are stepped over.
    @Test func theCommandsSeeOnlyWhatShows() {
        var a = standard
        a.hidden = ["swatches", "gradients", "properties", "adjustments", "paths"]
        #expect(a.place(for: .left, moving: .patterns) == .tab(group: "color", before: .color))
        #expect(a.place(for: .right, moving: .color) == .tab(group: "color", before: nil))
        #expect(a.place(for: .groupAbove, moving: .layers) == .tab(group: "color", before: nil))
        #expect(a.place(for: .groupBelow, moving: .color) == .tab(group: "layers", before: nil))
        #expect(a.place(for: .newGroup, moving: .layers) == nil, "alone as far as anyone sees")
        for move in DockMove.allCases { #expect(a.place(for: move, moving: .paths) == nil, "a hidden panel has no tab") }
    }

    @Test func everyCommandThatHasAPlaceChangesTheDock() {
        for hidden in [[], ["swatches", "layers"]] as [Set<String>] {
            for panel in PanelKind.allCases {
                for move in DockMove.allCases {
                    var a = standard
                    a.hidden = hidden
                    if let place = a.place(for: move, moving: panel) { #expect(a.moving(panel, to: place) != nil, "\(panel) \(move)") }
                }
            }
        }
    }
}
