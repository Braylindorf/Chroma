import AppKit
import ChromaCore
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// The dock's tabs under real mouse events, menus and accessibility actions.
@MainActor
@Suite(.serialized) struct DockTabDragTests {
    /// A dock with its own layout, in an offscreen window at the width a person would give it.
    @MainActor final class Dock {
        let defaults = TestDefaults.make("dock.tabs")
        let layout: WorkspaceLayout
        let session: EditorSession
        let panel: HostedSwatches
        static let height: CGFloat = 900

        init(width: Double = 322, session: EditorSession? = nil, besideCanvas: Bool = false, _ arrange: (WorkspaceLayout) -> Void = { _ in }) {
            let app = session?.app ?? AppModel()
            app.openWindow = nil
            let layout = WorkspaceLayout(defaults: defaults)
            self.layout = layout
            layout.dockWidth = width
            arrange(layout)
            let session = session ?? EditorSession(document: Document(size: IntSize(width: 64, height: 64), background: .white), name: "Dock", app: app)
            self.session = session
            let content = HStack(spacing: 0) {
                if besideCanvas { CanvasView(session: session) }
                PanelDock(layout: layout)
            }
            panel = HostedSwatches(content.environment(session).environment(app),
                                   size: CGSize(width: width + (besideCanvas ? 301 : 1), height: Self.height), scrolls: false)
            for _ in 0..<20 { panel.settle() }
        }

        func close() { panel.close() }

        var tabs: [[PanelKind]] { layout.groups.map(layout.visiblePanels) }

        func tab(_ p: PanelKind) -> HostedSwatches.Control? {
            panel.controls.first { $0.label == p.title && ($0.help == "Show \(p.title)" || $0.help == "Collapse \(p.title)") }
        }

        func frame(_ p: PanelKind) throws -> CGRect {
            panel.window.convertFromScreen(try #require(tab(p), "no tab for \(p)").frame)
        }

        /// A point on a tab, `x` of the way across it.
        func point(_ p: PanelKind, x: CGFloat = 0.5) throws -> CGPoint {
            let frame = try frame(p)
            return CGPoint(x: frame.minX + frame.width * x, y: frame.midY)
        }

        /// The line above a group, in the window (where up is more).
        func top(of p: PanelKind) throws -> CGFloat { try frame(p).midY + PanelDock.headerHeight / 2 }

        // MARK: The pointer

        func mouse(_ type: NSEvent.EventType, _ p: CGPoint) {
            if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: panel.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                panel.window.sendEvent(e)
            }
            panel.settle()
        }

        /// Pulls a tab to a point and holds it there.
        func pull(_ p: PanelKind, to end: CGPoint) throws {
            let start = try point(p)
            mouse(.leftMouseDown, start)
            for t in [0.2, 0.6, 1] as [CGFloat] {
                mouse(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
            }
        }

        func letGo(at p: CGPoint) {
            mouse(.leftMouseUp, p)
            for _ in 0..<5 { panel.settle() }
        }

        /// Drags a tab to a point and lets go. False when that left the dock as it was.
        func drag(_ p: PanelKind, to end: CGPoint) throws -> Bool {
            let before = layout.groups
            try pull(p, to: end)
            letGo(at: end)
            return layout.groups != before
        }

        func escape() {
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: panel.window.windowNumber, context: nil, characters: "\u{1b}",
                                        charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: KeyCode.escape) {
                NSApp.sendEvent(e)
            }
            panel.settle()
        }

        func picture() -> NSBitmapImageRep? {
            let host = panel.host
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
    }

    // MARK: Within and between groups

    /// The default width, the narrowest, where tabs turn to icons, and a wide one.
    @Test(arguments: [322, 253, 552] as [Double]) func aTabLandsBesideTheOneUnderThePointer(width: Double) throws {
        let dock = Dock(width: width)
        defer { dock.close() }
        for group in 0..<3 {
            for target in dock.tabs[group] where target != .info {
                for x in [0.2, 0.8] as [CGFloat] {
                    var expected = dock.tabs.map { $0.filter { $0 != .info } }
                    let i = try #require(expected[group].firstIndex(of: target))
                    expected[group].insert(.info, at: i + (x > 0.5 ? 1 : 0))
                    let same = expected == dock.tabs
                    #expect(try dock.drag(.info, to: try dock.point(target, x: x)) == !same, "\(target) \(x)")
                    #expect(dock.tabs == expected, "\(target) \(x)")
                    #expect(dock.layout.groups.first { $0.panels.contains("info") }?.selected == "info")
                }
            }
        }
        // The empty end of the tabs.
        let end = CGPoint(x: width - 12, y: try dock.point(.color).y)
        #expect(try dock.drag(.layers, to: end))
        #expect(dock.tabs[0] == [.color, .swatches, .gradients, .patterns, .layers])
        #expect(try !dock.drag(.layers, to: end), "it is there already")
        #expect(WorkspaceLayout(defaults: dock.defaults).groups == dock.layout.groups, "the next launch has it")
    }

    @Test func aCollapsedGroupTakesATabAndOpens() throws {
        let dock = Dock()
        defer { dock.close() }
        #expect(dock.layout.groups[3].collapsed)
        #expect(try dock.drag(.adjustments, to: try dock.point(.navigator, x: 0.2)))
        #expect(dock.tabs[3] == [.history, .adjustments, .navigator, .histogram, .info])
        #expect(!dock.layout.groups[3].collapsed && dock.tab(.adjustments)?.help == "Collapse Adjustments")
    }

    /// Every panel in one group: too many for titles, so the tabs are icons that stay in the dock.
    @Test func aGroupOfEveryPanelStillFitsAndDrags() throws {
        let dock = Dock(width: WorkspaceLayout.minDockWidth) { layout in
            layout.groups = [DockGroup(id: "all", panels: PanelKind.allCases.map(\.rawValue), selected: "layers", collapsed: false, weight: 1)]
        }
        defer { dock.close() }
        var right: CGFloat = 0
        for p in PanelKind.allCases {
            let frame = try dock.frame(p)
            #expect(frame.minX >= right - 0.5 && frame.width >= 12, "\(p) \(frame)")
            right = frame.maxX
        }
        let collapse = dock.panel.window.convertFromScreen(try #require(dock.panel.control("Collapse Layers")).frame)
        #expect(right <= collapse.minX && collapse.maxX <= WorkspaceLayout.minDockWidth + 1, "\(right) \(collapse)")
        try save(dock.picture(), "every-panel")
        #expect(try dock.drag(.info, to: try dock.point(.paths, x: 0.2)))
        #expect(dock.tabs[0].prefix(3) == [.layers, .info, .paths])
    }

    // MARK: New groups

    @Test func aTabDroppedBetweenGroupsStartsANewOne() throws {
        for (above, dy, expected) in [(PanelKind.color, -2.0, 0), (.properties, -2.0, 1), (.properties, 8.0, 1), (.history, 8.0, 3)] {
            let dock = Dock()
            defer { dock.close() }
            #expect(try dock.drag(.swatches, to: CGPoint(x: 200, y: try dock.top(of: above) + dy)), "\(above) \(dy)")
            #expect(dock.tabs.count == 5 && dock.tabs[expected] == [.swatches], "\(above) \(dy)")
            #expect(dock.tab(.swatches)?.help == "Collapse Swatches")
        }
        // Between two collapsed groups, under a collapsed last one, and at the foot of an open one.
        for collapsed in [true, false] {
            let dock = Dock { layout in
                for i in layout.groups.indices { layout.groups[i].collapsed = collapsed }
            }
            defer { dock.close() }
            #expect(try dock.drag(.swatches, to: CGPoint(x: 200, y: try dock.top(of: .layers) - 2)))
            #expect(dock.tabs[2] == [.swatches])
            #expect(try dock.drag(.info, to: CGPoint(x: 200, y: 6)))
            #expect(dock.tabs.count == 6 && dock.tabs[5] == [.info])
        }
    }

    @Test func theLastTabTakesItsGroupAway() throws {
        let dock = Dock { $0.hiddenPanels = ["paths"] }
        defer { dock.close() }
        #expect(try dock.drag(.adjustments, to: try dock.point(.layers, x: 0.2)))
        #expect(try dock.drag(.properties, to: try dock.point(.layers, x: 0.2)))
        #expect(dock.tabs == [[.color, .swatches, .gradients, .patterns], [.adjustments, .properties, .layers], [.history, .navigator, .histogram, .info]])
        dock.layout.show(.paths)
        dock.panel.settle()
        #expect(dock.tabs[1] == [.adjustments, .properties, .layers, .paths])
    }

    // MARK: Nothing moves

    @Test func aDropElsewhereLeavesTheDockAlone() throws {
        let dock = Dock()
        defer { dock.close() }
        #expect(try !dock.drag(.swatches, to: CGPoint(x: 160, y: try dock.top(of: .properties) - 80)), "a panel's body isn't a place")
        #expect(try !dock.drag(.color, to: try dock.point(.color, x: 0.8)), "its own place isn't a move")
        for outside in [CGPoint(x: -40, y: 886), CGPoint(x: 160, y: -30), CGPoint(x: 160, y: 930)] {
            #expect(try !dock.drag(.swatches, to: outside), "\(outside)")
        }
        #expect(dock.layout.groups == WorkspaceLayout.defaultGroups)
    }

    @Test func escapePutsTheTabBackUntilTheNextDrag() throws {
        let dock = Dock()
        defer { dock.close() }
        let still = try #require(dock.picture()?.tiffRepresentation), layers = try dock.point(.layers, x: 0.2)
        try dock.pull(.swatches, to: layers)
        #expect(dock.picture()?.tiffRepresentation != still)
        dock.escape()
        dock.mouse(.leftMouseDragged, try dock.point(.paths))
        #expect(dock.picture()?.tiffRepresentation == still, "moving on doesn't lift it again")
        dock.letGo(at: layers)
        #expect(dock.layout.groups == WorkspaceLayout.defaultGroups)
        #expect(try dock.drag(.swatches, to: layers))
        #expect(dock.tabs[2] == [.swatches, .layers, .paths])
    }

    #if DEBUG
    /// The canvas reads keys before anything else in its window.
    @Test func escapeDuringADragLeavesTheToolsWorkAlone() throws {
        let app = AppModel()
        app.openWindow = nil
        var document = Document(size: IntSize(width: 64, height: 64), background: .white)
        document.layers.append(Layer.pixels("Paint", buffer: PixelBuffer(width: 32, height: 32, fill: RGBA(r: 1, g: 0, b: 0))))
        document.setActiveLayer(document.layers[1].id)
        let session = EditorSession(document: document, name: "Dock", app: app)
        let dock = Dock(session: session, besideCanvas: true)
        defer { dock.close() }
        let ignored = CanvasNSView.selfTestIgnoresKeyWindow
        CanvasNSView.selfTestIgnoresKeyWindow = true
        defer { CanvasNSView.selfTestIgnoresKeyWindow = ignored }
        SelectionTools.beginFreeTransform(session)
        try #require(session.activeTool.hasPendingState)
        dock.panel.window.makeFirstResponder(nil)
        let layers = try dock.point(.layers)
        try dock.pull(.swatches, to: layers)
        dock.escape()
        #expect(session.activeTool.hasPendingState, "Escape was for the drag")
        dock.letGo(at: layers)
        #expect(dock.layout.groups == WorkspaceLayout.defaultGroups)
        dock.escape()
        #expect(!session.activeTool.hasPendingState, "and then for the tool")
    }
    #endif

    /// `DockDragOverlay` is the only view that reads a drag, and the layout it leaves alone is all the panels' strips read.
    @Test func nothingIsWrittenUntilTheDrop() throws {
        let dock = Dock()
        defer { dock.close() }
        let points = try [PanelKind.color, .gradients, .paths, .info, .layers].map { try dock.point($0) }
        dock.defaults.removeObject(forKey: WorkspaceLayout.key)
        nonisolated(unsafe) var changed = false
        withObservationTracking { _ = (dock.layout.groups, dock.layout.hiddenPanels, dock.layout.dockWidth) } onChange: { changed = true }
        try dock.pull(.swatches, to: points[0])
        for p in points { dock.mouse(.leftMouseDragged, p) }
        #expect(!changed && dock.layout.groups == WorkspaceLayout.defaultGroups && dock.defaults.data(forKey: WorkspaceLayout.key) == nil)
        dock.letGo(at: points[4])
        #expect(changed && dock.defaults.data(forKey: WorkspaceLayout.key) != nil)
    }

    /// The tab can go while it is in the air: a panel is hidden, or Tab hides the dock.
    @Test func hidingTheTabMidDragEndsTheDrag() throws {
        let dock = Dock()
        defer { dock.close() }
        let layers = try dock.point(.layers, x: 0.2)
        try dock.pull(.swatches, to: layers)
        #expect(DockTabDrag.takesEscape)
        dock.layout.toggle(.swatches)
        for _ in 0..<5 { dock.panel.settle() }
        dock.letGo(at: layers)
        #expect(dock.layout.groups == WorkspaceLayout.defaultGroups && !DockTabDrag.takesEscape)
        dock.layout.hiddenPanels = []
        for _ in 0..<5 { dock.panel.settle() }
        #expect(try dock.drag(.gradients, to: layers))
    }

    // MARK: Clicks

    @Test func aClickSelectsAndAClickOnTheSelectedTabCollapses() throws {
        let dock = Dock()
        defer { dock.close() }
        let before = dock.tabs
        dock.panel.click("Swatches")
        #expect(dock.layout.groups[0].selected == "swatches" && dock.tab(.swatches)?.help == "Collapse Swatches")
        dock.panel.click("Swatches")
        #expect(dock.layout.groups[0].collapsed && dock.tab(.swatches)?.help == "Show Swatches")
        dock.panel.click("Swatches")
        #expect(!dock.layout.groups[0].collapsed)
        // A hand that shakes is still clicking.
        let start = try dock.point(.gradients), end = CGPoint(x: start.x + 2, y: start.y + 1)
        dock.mouse(.leftMouseDown, start)
        dock.mouse(.leftMouseDragged, end)
        dock.letGo(at: end)
        #expect(dock.layout.groups[0].selected == "gradients")
        // A drag that comes back to its own tab isn't a click.
        try dock.pull(.patterns, to: try dock.point(.layers))
        let home = try dock.point(.patterns)
        dock.mouse(.leftMouseDragged, home)
        dock.letGo(at: home)
        #expect(dock.layout.groups[0].selected == "gradients" && dock.tabs == before)
    }

    // MARK: Edits under way

    enum Departure: CaseIterable { case otherTab, dragged, newGroup, buried }

    /// A layer name still being typed ends the same way whether the Layers panel is switched away from, is dragged, is
    /// moved from its menu, or has another panel dropped in front of it.
    @Test(arguments: Departure.allCases) func aMoveEndsAnEditAsSwitchingTabsDoes(_ departure: Departure) throws {
        let dock = Dock()
        defer { dock.close() }
        func find<T: NSView>(_ type: T.Type, in v: NSView) -> T? { v as? T ?? v.subviews.lazy.compactMap { find(type, in: $0) }.first }
        let list = try #require(find(LayersTableView.self, in: dock.panel.host)?.controller)
        let id = try #require(dock.session.document.activeLayerID)
        list.beginRename(id)
        for _ in 0..<50 where find(RenameFieldBox.self, in: dock.panel.host) == nil { dock.panel.settle() }
        let editor = try #require(find(RenameFieldBox.self, in: dock.panel.host)?.field.currentEditor())
        editor.string = "Sky"
        switch departure {
        case .otherTab: dock.layout.select(.paths, in: "layers")
        case .dragged: #expect(try dock.drag(.layers, to: try dock.point(.color, x: 0.8)))
        case .newGroup: #expect(dock.panel.choose("Move to New Group", over: "Layers"))
        case .buried: #expect(try dock.drag(.info, to: try dock.point(.layers, x: 0.8)))
        }
        for _ in 0..<20 { dock.panel.settle() }
        #expect(dock.session.document.layer(id)?.name == "Sky")
        #expect(dock.session.history.entries.map(\.name) == ["Open", "Rename Layer"])
    }

    // MARK: The mark

    /// Saves a picture to look at: `CHROMA_DOCK_SNAPSHOTS=<dir> swift test --filter DockTabDragTests`.
    private func save(_ picture: NSBitmapImageRep?, _ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["CHROMA_DOCK_SNAPSHOTS"] else { return }
        try picture?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("drag-\(name).png"))
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua]) func aMarkShowsWhereTheTabWillGo(_ name: NSAppearance.Name) throws {
        let dock = Dock()
        defer { dock.close() }
        dock.panel.window.appearance = NSAppearance(named: name)
        for _ in 0..<10 { dock.panel.settle() }
        let still = try #require(dock.picture())
        let scale = CGFloat(still.pixelsWide) / dock.panel.host.bounds.width

        /// The bar in the accent color that a drag to a point adds, in the dock's points from the top left.
        func marked(_ p: CGPoint, _ place: String) throws -> CGRect {
            try dock.pull(.info, to: p)
            let now = try #require(dock.picture())
            dock.escape()
            dock.letGo(at: p)
            try save(now, "\(name == .aqua ? "light" : "dark")-\(place)")
            var box = CGRect.null
            for y in 0..<now.pixelsHigh {
                for x in 0..<now.pixelsWide {
                    guard let raw = now.colorAt(x: x, y: y), raw != still.colorAt(x: x, y: y), let c = raw.usingColorSpace(.sRGB) else { continue }
                    // The lifted tab is gray.
                    if c.blueComponent > c.redComponent + 0.2 { box = box.union(CGRect(x: x, y: y, width: 1, height: 1)) }
                }
            }
            return CGRect(x: box.minX / scale, y: box.minY / scale, width: box.width / scale, height: box.height / scale)
        }

        let between = try marked(try dock.point(.gradients, x: 0.2), "between-tabs")
        #expect(abs(between.midX - (try dock.frame(.gradients)).minX) <= 1 && between.width <= 3, "\(between)")
        #expect(between.height > 15 && between.maxY <= PanelDock.headerHeight, "\(between)")
        let top = Dock.height - (try dock.top(of: .layers))
        let line = try marked(CGPoint(x: 200, y: try dock.top(of: .layers) + 2), "between-groups")
        #expect(abs(line.midY - top) <= 1 && line.height <= 3 && abs(line.width - 322) <= 1, "\(line)")
        _ = try marked(CGPoint(x: 310, y: 16), "bottom-right")
        #expect(dock.picture()?.tiffRepresentation == still.tiffRepresentation, "nothing is left behind")
    }

    // MARK: Without a mouse

    @Test func theContextMenuMovesATabAndSaysWhyItCant() throws {
        let dock = Dock()
        defer { dock.close() }
        func reasons(_ p: PanelKind) throws -> [String: String] {
            let items = try #require(dock.panel.contextMenu(over: p.title)).items.filter { !$0.isSeparatorItem }
            #expect(items.map(\.title) == ["Move Left", "Move Right", "Move to Group Above", "Move to Group Below", "Move to New Group"])
            return Dictionary(uniqueKeysWithValues: items.filter { !$0.isEnabled }.map { ($0.title, $0.toolTip ?? "") })
        }
        #expect(try reasons(.color) == ["Move Left": "This is the first tab in its group.", "Move to Group Above": "There is no group above this one."])
        #expect(try reasons(.info) == ["Move Right": "This is the last tab in its group.", "Move to Group Below": "There is no group below this one."])
        #expect(dock.panel.choose("Move Right", over: "Color") && dock.tabs[0] == [.swatches, .color, .gradients, .patterns])
        #expect(dock.panel.choose("Move Left", over: "Color") && dock.tabs[0] == [.color, .swatches, .gradients, .patterns])
        #expect(dock.panel.choose("Move to Group Below", over: "Paths") && dock.tabs[3] == [.history, .navigator, .histogram, .info, .paths])
        #expect(dock.panel.choose("Move to New Group", over: "Gradients") && dock.tabs[1] == [.gradients])
        #expect(try reasons(.gradients)["Move to New Group"] == "This panel is already alone in its group.")
        #expect(dock.panel.choose("Move to Group Above", over: "Gradients") && dock.tabs[0] == [.color, .swatches, .patterns, .gradients])
        #expect(WorkspaceLayout(defaults: dock.defaults).groups == dock.layout.groups)
    }

    @Test func assistiveAppsCanMakeTheSameMoves() throws {
        let dock = Dock()
        defer { dock.close() }
        func actions(_ p: PanelKind) -> Set<String> {
            let element = dock.tab(p)?.element as AnyObject?
            return Set((element?.accessibilityCustomActions?() ?? []).map(\.name).filter { $0.hasPrefix("Move") })
        }
        #expect(actions(.color) == ["Move Right", "Move to Group Below", "Move to New Group"], "the ones that can't be made aren't offered")
        #expect(dock.panel.perform("Move Right", on: "Color") && dock.tabs[0] == [.swatches, .color, .gradients, .patterns])
        #expect(actions(.color) == ["Move Left", "Move Right", "Move to Group Below", "Move to New Group"])
        #expect(dock.panel.perform("Move to New Group", on: "Color") && dock.tabs[1] == [.color])
        #expect(actions(.color) == ["Move to Group Above", "Move to Group Below"])
        #expect(dock.panel.perform("Move to Group Above", on: "Color") && dock.tabs[0] == [.swatches, .gradients, .patterns, .color])
    }

    // MARK: Reset Workspace

    @Test func resetBringsTheDefaultArrangementBack() throws {
        let dock = Dock()
        defer { dock.close() }
        #expect(dock.layout.move(.layers, to: .newGroup(above: "color")) && dock.layout.move(.info, .groupAbove))
        dock.layout.reset()
        #expect(dock.layout.groups == WorkspaceLayout.defaultGroups)
        #expect(WorkspaceLayout(defaults: dock.defaults).groups == WorkspaceLayout.defaultGroups)
    }
}
