import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import ObjectiveC
import SwiftUI
import Testing

/// The keys Help ▸ Keyboard Shortcuts lists beside the menus' own, each pressed in the view that handles it. An entry
/// this suite doesn't know, or whose key does nothing, fails. `MenuBarTests` checks the menus' part of the list.
@MainActor
@Suite(.serialized) struct ShortcutCatalogTests {
    private func entries(_ section: String) -> [ShortcutEntry] { ShortcutCatalog.keys.filter { $0.section == section } }

    @Test func everySectionIsPressedByATestHere() {
        let sections = Set(ShortcutCatalog.keys.map(\.section))
        #expect(sections == ["Start window", "Canvas", "Colors", "Brushes", "Selection tools", "Move and path tools", "Free Transform", "Pen tool", "Type tool",
                             "Layers panel", "Paths panel", "History panel", "Select and Mask"])
        #expect(sections.isDisjoint(with: ["Tools", "Chroma", "File", "Edit", "Image", "Layer", "Type", "Select", "Filter", "View", "Window", "Help"]))
        let ids = ShortcutCatalog.all(in: nil).map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(Set(ShortcutCatalog.keys.map { $0.section + $0.name }).count == ShortcutCatalog.keys.count)
    }

    // MARK: Reading a menu

    private final class Target: NSObject {
        var chosen = 0
        @objc func choose(_ sender: Any?) { chosen += 1 }
    }

    @Test func menuItemsReadAsMenusShowThem() {
        let target = Target(), main = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""), menu = NSMenu(title: title)
            item.submenu = menu
            main.addItem(item)
            return menu
        }
        func add(_ title: String, _ key: String, _ flags: NSEvent.ModifierFlags = .command, to menu: NSMenu) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(Target.choose), keyEquivalent: key)
            item.target = target
            item.keyEquivalentModifierMask = flags
            menu.addItem(item)
            return item
        }
        let app = menu("helper"), view = menu("View"), system = menu("View"), layer = menu("Layer")
        _ = add("Hide Chroma", "h", [.command, .control], to: app)
        _ = add("Hide Rulers", "r", to: view)
        _ = add("Exit Full Screen", "f", [.command, .control], to: view)
        _ = add("Close", "w", to: view)
        let all = add("Close All", "w", [.command, .option], to: view)
        all.isAlternate = true
        _ = add("Redo Paste", "Z", to: view)
        _ = add("Reset…", "\u{1B}", [.command, .option], to: view)
        _ = add("Fill…", "\u{F708}", .shift, to: view)
        _ = add("No Shortcut", "", to: view)
        add("Hidden", "y", to: view).isHidden = true
        _ = add("Gone", "g", to: system)
        main.items[2].isHidden = true
        for title in ["New", "Arrange"] {
            let inner = NSMenu(title: title), item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = inner
            layer.addItem(item)
            _ = title == "New" ? add("Layer", "n", [.command, .shift], to: inner) : add("Bring Forward", "]", to: inner)
        }
        let listed = ShortcutCatalog.menuItems(in: main)
        #expect(listed.map { "\($0.section): \($0.name) \($0.keys)" } == [
            "Chroma: Hide Chroma ⌃⌘H", "View: Show or Hide Rulers ⌘R", "View: Enter or Exit Full Screen ⌃⌘F", "View: Close ⌘W",
            "View: Close All ⌥⌘W", "View: Redo ⇧⌘Z", "View: Reset ⌥⌘⎋", "View: Fill ⇧F5", "Layer: New ▸ Layer ⇧⌘N", "Layer: Bring Forward ⌘]",
        ])
        #expect(listed.map(\.spokenKeys).suffix(5) == ["Shift Command Z", "Option Command Escape", "Shift F5", "Shift Command N", "Command Right Bracket"])
        #expect(target.chosen == 0)
        #expect(ShortcutCatalog.menuItems(in: nil).isEmpty)
    }

    // MARK: Search

    @Test func searchFindsNamesAndTypedKeys() {
        func item(_ name: String, _ modifiers: KeyChord.Modifiers, _ key: String, in submenu: String? = nil) -> ShortcutEntry {
            ShortcutEntry(section: "Menu", name: name, submenu: submenu, chords: [KeyChord(modifiers, key)])
        }
        let all = [item("Rulers", .command, "R"), item("Select and Mask", [.option, .command], "R"), item("Again", [.shift, .command], "T", in: "Transform"),
                   item("Free Transform", .command, "T"), item("Zoom In", .command, "="), item("Zoom Out", .command, "-"), item("Fill", .shift, "F5"),
                   item("Last Filter", [.control, .command], "F"), item("Grid", .command, "'"), item("Layer via Copy", .command, "J")]
            + ShortcutCatalog.keys.filter { $0.section == "Layers panel" || $0.section == "Colors" }
        func found(_ query: String) -> [String] { all.filter(ShortcutQuery(query).matches).map(\.name) }
        for query in ["⌘R", "⌘r", "cmd r", "cmd+r", "CMD-R", "command R", " ⌘ R ", "cmd + r", "command-r"] { #expect(found(query) == ["Rulers"], "\(query)") }
        for query in ["⌥⌘R", "⌘⌥R", "opt cmd r", "cmd alt r", "Option+Command+R"] { #expect(found(query) == ["Select and Mask"], "\(query)") }
        for query in ["⇧⌘T", "shift-cmd-t", "cmd shift t"] { #expect(found(query) == ["Again"], "\(query)") }
        for query in ["⌘=", "⌘+", "cmd +", "cmd+", "cmd++", "cmd plus"] { #expect(found(query) == ["Zoom In"], "\(query)") }
        for query in ["⌘-", "⌘−", "cmd -", "cmd+-"] { #expect(found(query) == ["Zoom Out"], "\(query)") }
        #expect(found("ctrl") == ["Last Filter"] && found("⌃⌘F") == ["Last Filter"])
        #expect(found("⇧F5") == ["Fill"] && found("shift f5") == ["Fill"] && found("f5") == ["Fill"] && found("cmd f").isEmpty)
        #expect(found("cmd '") == ["Grid"] && found("cmd apostrophe") == ["Grid"])
        #expect(found("transform") == ["Again", "Free Transform"], "by submenu too")
        #expect(found("ruler") == ["Rulers"] && found("COPY") == ["Layer via Copy"])
        #expect(found("⌘↑") == ["Move the layer up or down"] && found("cmd up") == ["Move the layer up or down"])
        #expect(found("shift down") == ["Select several layers"])
        #expect(found("return") == ["Rename"] && found("space") == ["Show or hide"])
        #expect(found("opt click").contains("Show only this layer") && found("option-click").contains("Pick a color while painting"))
        #expect(found("swap") == ["Swap colors"] && found("x").contains("Swap colors"))
        #expect(found("") == all.map(\.name) && found("   ") == all.map(\.name))
        #expect(found("nothing like this").isEmpty && found("ctrl q").isEmpty)
    }

    // MARK: The dialog

    @Test func theDialogSearchesSaysWhenNothingMatchesAndReadsAloud() throws {
        let panel = HostedPanel(KeyboardShortcutsDialog(), size: CGSize(width: 460, height: 520), hasKeyboard: true)
        defer { panel.close() }
        #expect(panel.wait { panel.shows("Move, V (Shift V cycles)") }, "it opens on the tools")
        #expect(panel.button("Clear search") == nil)
        func headings() -> [String] { panel.elements.filter { $0.role.rawValue == "AXHeading" }.map { $0.label.isEmpty ? $0.value : $0.label } }
        #expect(headings().contains("Tools"))

        #expect(panel.type("shift command z", into: "Search shortcuts"))
        #expect(panel.wait { panel.shows("Redo a brush stroke, Shift Command Z") && !panel.shows("Move, V (Shift V cycles)") })
        #expect(headings().contains("Select and Mask") && !headings().contains("Tools"))
        #expect(panel.type("flow", into: "Search shortcuts"))
        #expect(panel.wait { panel.shows("Flow 10–100%, Shift 1 to Shift 0") })
        #expect(panel.type("⌘click", into: "Search shortcuts"))
        #expect(panel.wait { panel.shows("Select points, Command click") })

        #expect(panel.type("qwxyz", into: "Search shortcuts"))
        #expect(panel.wait { panel.shows("No shortcuts match “qwxyz”.") })
        #expect(panel.press("Clear search"))
        #expect(panel.wait { panel.shows("Move, V (Shift V cycles)") && !panel.shows("No shortcuts match “qwxyz”.") })
        #expect(panel.field("Search shortcuts").map(panel.value) == "")
    }

    @Test func startSearchKey() async {
        // While SwiftUI moves focus, another suite can make its own panel key in the same process.
        await #expect(processExitsWith: .success) { try await ShortcutCatalogTests().checkStartSearchKey() }
    }

    private func checkStartSearchKey() async throws {
        let shortcut = try #require(entries("Start window").first)
        #expect(shortcut.name == "Search recent files or templates")
        let panel = HostedPanel(StartTemplates(choose: { _ in }), size: CGSize(width: 980, height: 640), hasKeyboard: true)
        defer { panel.close() }
        try #require(panel.wait { panel.field("Search templates") != nil })
        panel.window.makeFirstResponder(nil)
        panel.settle()
        #expect(panel.focused?.label != "Search templates")
        #expect(try panel.window.performKeyEquivalent(with: shortcut.chords[0].event(panel.window)))
        for _ in 0..<100 where panel.focused?.role != .textField {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(panel.focused?.role == .textField && panel.focused?.label == "Search templates")
    }

    // MARK: Canvas and tools

    #if DEBUG
    @Test func everyToolsKeyChoosesIt() throws {
        let tools = ShortcutCatalog.tools
        #expect(Set(tools.map(\.name)) == Set(ToolID.built.map(\.displayName)))
        for tool in ToolID.built {
            let entry = try #require(tools.first { $0.name == tool.displayName })
            let stage = Stage()
            defer { stage.close() }
            stage.session.setActiveTool(tool == .hand || tool == .rotateView ? .zoom : .hand)
            #expect(try stage.press(entry.chords[0]) && stage.session.activeToolID.group == tool.group, "\(entry.name) \(entry.keys)")
            for _ in tool.group.tools where stage.session.activeToolID != tool {
                #expect(try stage.press(#require(entry.chords.dropFirst().first)))
            }
            #expect(stage.session.activeToolID == tool, "\(entry.name) \(entry.keys)")
        }
    }

    @Test func canvasKeys() async throws {
        for entry in entries("Canvas") {
            for chord in entry.chords {
                let stage = Stage()
                defer { stage.close() }
                let s = stage.session, before = s.viewport, middle = CGPoint(x: 60, y: 50)
                switch entry.name {
                case "Pan":
                    try stage.drag([middle, CGPoint(x: 80, y: 60)], chord)
                    #expect(s.viewport.center != before.center && s.viewport.zoom == before.zoom, "\(entry)")
                case "Zoom in", "Zoom out", "Zoom out with the Zoom tool":
                    s.setActiveTool(entry.name.hasSuffix("tool") ? .zoom : .hand)
                    try stage.drag([middle], chord)
                    let grows = entry.name == "Zoom in"
                    #expect(await eventually { grows ? s.viewport.zoom > before.zoom : s.viewport.zoom < before.zoom }, "\(entry)")
                case "Zoom at the pointer":
                    let scroll = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 30, wheel2: 0, wheel3: 0))
                    scroll.flags = CGEventFlags(rawValue: UInt64(chord.flags.rawValue))
                    stage.canvas.scrollWheel(with: try #require(NSEvent(cgEvent: scroll)))
                    #expect(s.viewport.zoom != before.zoom, "\(entry)")
                case "Hide or show the tools, options and panels":
                    #expect(try stage.press(chord) && s.panelsHidden && !s.dockHidden, "\(entry)")
                    #expect(try stage.press(chord) && !s.panelsHidden)
                case "Hide or show the panels only":
                    #expect(try stage.press(chord) && s.dockHidden && !s.panelsHidden, "\(entry)")
                    #expect(try stage.press(chord) && !s.dockHidden)
                case "Finish what the tool has started", "Cancel what the tool has started":
                    let finishes = entry.name.hasPrefix("Finish")
                    s.setActiveTool(.polygonalLasso)
                    for p in [CGPoint(x: 10, y: 10), CGPoint(x: 60, y: 10), CGPoint(x: 60, y: 60)] { try stage.drag([p]) }
                    try #require(s.activeTool.hasPendingState)
                    #expect(try stage.press(chord) && !s.activeTool.hasPendingState && (s.document.selection != nil) == finishes, "\(entry)")
                case "Clear the selected pixels, or delete the layer":
                    s.newLayer()
                    #expect(try stage.press(chord) && s.document.layers.count == 1, "\(entry): the layer")
                    s.performImmediately("Select") { $0.selection = Selection(rect: IntRect(x: 0, y: 0, width: 20, height: 20), canvas: $0.size) }
                    #expect(try stage.press(chord) && stage.alpha(10, 10) == 0 && stage.alpha(30, 30) == 1, "\(entry): the pixels")
                default: Issue.record("Nothing presses \(entry.section) ▸ \(entry.name)")
                }
            }
        }
    }

    @Test func colorKeys() throws {
        for entry in entries("Colors") {
            for chord in entry.chords {
                let stage = Stage()
                defer { stage.close() }
                let app = stage.session.app
                app.foregroundColor = RGBA(r: 1, g: 0, b: 0)
                app.backgroundColor = RGBA(r: 0, g: 0, b: 1)
                switch entry.name {
                case "Swap colors":
                    #expect(try stage.press(chord) && app.foregroundColor.hex == "0000FF" && app.backgroundColor.hex == "FF0000", "\(entry)")
                case "Default colors":
                    #expect(try stage.press(chord) && app.foregroundColor.hex == "000000" && app.backgroundColor.hex == "FFFFFF", "\(entry)")
                case "Pick a color while painting", "Pick the background color with the Eyedropper":
                    let paints = entry.name.hasSuffix("painting"), steps = stage.session.history.entries.count
                    stage.session.setActiveTool(paints ? .brush : .eyedropper)
                    try stage.drag([CGPoint(x: 30, y: 30)], chord)
                    stage.session.finishColorSamples()
                    #expect((paints ? app.foregroundColor : app.backgroundColor).hex == Stage.paper.hex, "\(entry)")
                    #expect((paints ? app.backgroundColor : app.foregroundColor).hex != Stage.paper.hex, "\(entry): the other one stays")
                    #expect(stage.session.history.entries.count == steps, "\(entry): nothing is painted")
                default: Issue.record("Nothing presses \(entry.section) ▸ \(entry.name)")
                }
            }
        }
    }

    @Test func brushKeys() throws {
        for entry in entries("Brushes") {
            let stage = Stage(), s = stage.session
            defer { stage.close() }
            s.setActiveTool(.brush)
            s.options.paint.brush.diameter = 20
            s.options.paint.brush.hardness = 0.5
            s.options.paint.brush.opacity = 0.33
            s.options.paint.brush.flow = 0.33
            var brush: BrushSettings { s.options.paint.brush }
            let tenths = [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1]
            switch entry.name {
            case "Smaller brush": #expect(try stage.press(entry.chords[0]) && brush.diameter < 20, "\(entry)")
            case "Larger brush": #expect(try stage.press(entry.chords[0]) && brush.diameter > 20, "\(entry)")
            case "Softer brush": #expect(try stage.press(entry.chords[0]) && brush.hardness < 0.5, "\(entry)")
            case "Harder brush": #expect(try stage.press(entry.chords[0]) && brush.hardness > 0.5, "\(entry)")
            case "Brush or layer opacity 10–100%", "Flow 10–100%":
                let isFlow = entry.name.hasPrefix("Flow")
                #expect(entry.chords.count == tenths.count)
                for (chord, value) in zip(entry.chords, tenths) {
                    // Another canvas, so the digit before doesn't make a pair with this one.
                    let one = Stage()
                    defer { one.close() }
                    one.session.setActiveTool(.brush)
                    one.session.options.paint.brush.opacity = 0.33
                    one.session.options.paint.brush.flow = 0.33
                    #expect(try one.press(chord))
                    let set = one.session.options.paint.brush
                    #expect(abs((isFlow ? set.flow : set.opacity) - value) < 1e-9 && (isFlow ? set.opacity : set.flow) == 0.33, "\(entry) \(chord.text)")
                    if !isFlow {
                        let layer = Stage()
                        defer { layer.close() }
                        layer.session.setActiveTool(.move)
                        #expect(try layer.press(chord) && abs(Double(layer.session.document.activeLayer?.opacity ?? 0) - value) < 1e-6)
                    }
                }
            case "Exact opacity, such as 45%":
                for chord in entry.chords { #expect(try stage.press(chord)) }
                #expect(abs(brush.opacity - 0.45) < 1e-9, "\(entry)")
            case "Straight line from the last stroke":
                s.options.paint.brush.opacity = 1
                s.options.paint.brush.flow = 1
                s.app.foregroundColor = .black
                for (chord, reaches) in [(nil, false), (entry.chords[0], true)] {
                    try stage.drag([CGPoint(x: 20, y: reaches ? 70 : 30)])
                    try stage.drag([CGPoint(x: 100, y: reaches ? 70 : 30)], chord)
                    s.endPendingToolEdits()
                    #expect((stage.red(60, reaches ? 70 : 30) < 0.1) == reaches, "\(entry)")
                }
            case "Set the clone or healing source":
                for tool in [ToolID.cloneStamp, .healingBrush] {
                    s.setActiveTool(tool)
                    let steps = s.history.entries.count
                    func marksSource() -> Bool { s.activeTool.overlay(s).contains { if case .crosshair = $0 { true } else { false } } }
                    #expect(!marksSource())
                    try stage.drag([CGPoint(x: 30, y: 30)], entry.chords[0])
                    s.endPendingToolEdits()
                    s.activeTool.mouseMoved(ToolEvent(location: CGPoint(x: 70, y: 70)), s)
                    #expect(marksSource() && s.history.entries.count == steps, "\(entry) \(tool)")
                }
            default: Issue.record("Nothing presses \(entry.section) ▸ \(entry.name)")
            }
        }
    }

    @Test func selectionToolKeys() throws {
        let inOld = IntPoint(x: 15, y: 15), inBoth = IntPoint(x: 35, y: 35), inNew = IntPoint(x: 50, y: 50)
        for entry in entries("Selection tools") {
            for chord in entry.chords {
                let stage = Stage(), s = stage.session
                defer { stage.close() }
                s.setActiveTool(.rectangularMarquee)
                func has(_ p: IntPoint) -> Bool { s.document.selection?.mask[p.x, p.y] == 255 }
                func expect(_ old: Bool, _ both: Bool, _ new: Bool) throws {
                    s.performImmediately("Select") { $0.selection = Selection(rect: IntRect(x: 10, y: 10, width: 30, height: 30), canvas: $0.size) }
                    try stage.drag([CGPoint(x: 55, y: 55), CGPoint(x: 30, y: 30)], chord)
                    #expect([has(inOld), has(inBoth), has(inNew)] == [old, both, new], "\(entry)")
                }
                switch entry.name {
                case "Add to the selection": try expect(true, true, true)
                case "Subtract from the selection": try expect(true, false, false)
                case "Intersect with the selection": try expect(false, true, false)
                case "Draw a square or circle", "Draw a marquee from its center":
                    let square = entry.name == "Draw a square or circle"
                    try stage.drag([CGPoint(x: 40, y: 40), CGPoint(x: 60, y: 50)], chord)
                    #expect(s.document.selection?.bounds == (square ? IntRect(x: 40, y: 40, width: 20, height: 20)
                                                                    : IntRect(x: 20, y: 30, width: 40, height: 20)), "\(entry)")
                case "Move a marquee while drawing it":
                    // The canvas reads Space from the keyboard itself, so the tool gets the event here.
                    #expect(chord.modifiers == .space)
                    let tool = s.activeTool
                    tool.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
                    tool.mouseDragged(ToolEvent(location: CGPoint(x: 30, y: 30)), s)
                    tool.mouseDragged(ToolEvent(location: CGPoint(x: 50, y: 40), modifiers: .space), s)
                    tool.mouseUp(ToolEvent(location: CGPoint(x: 50, y: 40)), s)
                    #expect(s.document.selection?.bounds == IntRect(x: 30, y: 20, width: 20, height: 20), "\(entry)")
                case "Take back the last lasso point":
                    s.setActiveTool(.polygonalLasso)
                    for p in [CGPoint(x: 10, y: 10), CGPoint(x: 50, y: 10), CGPoint(x: 50, y: 50), CGPoint(x: 90, y: 70)] { try stage.drag([p]) }
                    #expect(try stage.press(chord) && s.activeTool.hasPendingState)
                    s.endPendingToolEdits()
                    #expect(s.document.selection?.bounds == IntRect(x: 10, y: 10, width: 40, height: 40), "\(entry)")
                default: Issue.record("Nothing presses \(entry.section) ▸ \(entry.name)")
                }
            }
        }
    }

    @Test func moveAndPathToolKeys() throws {
        let steps = ["←": CGPoint(x: -1, y: 0), "→": CGPoint(x: 1, y: 0), "↑": CGPoint(x: 0, y: -1), "↓": CGPoint(x: 0, y: 1)]
        for entry in entries("Move and path tools") {
            #expect(entry.chords.count == (entry.name.contains("pixel") ? 4 : 1))
            for chord in entry.chords {
                let stage = Stage(), s = stage.session
                defer { stage.close() }
                let box = stage.addBox()
                switch entry.name {
                case "Move by 1 pixel", "Move by 10 pixels":
                    let step = try #require(steps[chord.key]) * (entry.name.contains("10") ? 10 : 1)
                    s.setActiveTool(.move)
                    #expect(try stage.press(chord))
                    #expect(stage.box == IntRect(x: box.minX + Int(step.x), y: box.minY + Int(step.y), width: 20, height: 20), "\(entry) \(chord.text)")
                    let path = stage.addPath()
                    s.setActiveTool(.pathSelection)
                    try stage.drag([path])
                    #expect(try stage.press(chord) && s.document.activePath?.subpaths[0].anchors[0].point == path + step, "\(entry) \(chord.text)")
                case "Move without snapping":
                    s.document.guides = [Guide(orientation: .vertical, position: 60)]
                    s.setActiveTool(.move)
                    var landed: [Int] = []
                    for held in [nil, chord] {
                        // The box's left edge stops 3 pixels from the guide.
                        try stage.drag([CGPoint(x: 45, y: 45), CGPoint(x: 55, y: 45), CGPoint(x: 45 + 57 - box.minX, y: 45)], held)
                        landed.append(stage.box.minX)
                        s.undo()
                    }
                    #expect(landed == [60, 57], "\(entry)")
                default: Issue.record("Nothing presses \(entry.section) ▸ \(entry.name)")
                }
            }
        }
    }

    @Test func freeTransformKeys() throws {
        /// Pulls the box's top-left corner (or turns it from outside) with `chord` held, and returns the result.
        func result(_ chord: KeyChord?, from: CGPoint = CGPoint(x: 40, y: 40), to: CGPoint = CGPoint(x: 30, y: 34)) throws -> [Float] {
            let stage = Stage()
            defer { stage.close() }
            stage.addBox()
            stage.session.beginLayerTransform()
            try #require(stage.session.activeTool.hasPendingState)
            try stage.drag([from, to], chord)
            stage.session.endPendingToolEdits()
            return (0..<100).flatMap { y in (0..<120).map { x in stage.alpha(x, y) } }
        }
        let plain = try result(nil)
        func touches(_ r: [Float], x: Int) -> Bool { (0..<100).contains { r[$0 * 120 + x] > 0.5 } }
        var seen = [plain]
        for entry in entries("Free Transform") {
            let chord = try #require(entry.chords.first)
            #expect(entry.chords.count == 1)
            switch entry.name {
            case "Apply", "Cancel":
                let stage = Stage(), applies = entry.name == "Apply"
                defer { stage.close() }
                let box = stage.addBox()
                stage.session.beginLayerTransform()
                try stage.drag([CGPoint(x: 50, y: 50), CGPoint(x: 70, y: 50)])
                #expect(try stage.press(chord) && !stage.session.activeTool.hasPendingState)
                #expect((stage.box.minX != box.minX) == applies, "\(entry)")
            case "Take the reference point from the middle":
                for chord in [chord, nil] {
                    let stage = Stage()
                    defer { stage.close() }
                    let box = stage.addBox()
                    stage.session.beginLayerTransform()
                    try stage.drag([CGPoint(x: 50, y: 50), CGPoint(x: 70, y: 50)], chord)
                    #expect((SelectionTools.transformReadout(stage.session)?.anchor == nil) == (chord != nil), "\(entry)")
                    stage.session.endPendingToolEdits()
                    #expect((stage.box.minX == box.minX) == (chord != nil), "\(entry)")
                }
            case "Rotate in steps of 15°":
                // About the box's center, from the right: 14° and 17° both land on 15°.
                let center = CGPoint(x: 50, y: 50), far = CGPoint(x: 90, y: 50)
                func turned(_ degrees: Double, _ chord: KeyChord?) throws -> [Float] {
                    try result(chord, from: far, to: center + CGPoint(x: 40 * cos(degrees * .pi / 180), y: 40 * sin(degrees * .pi / 180)))
                }
                #expect(try turned(14, chord) == turned(17, chord) && turned(14, nil) != turned(17, nil), "\(entry)")
            case "Scale width and height separately", "Scale from the reference point", "Distort", "Perspective":
                let r = try result(chord)
                #expect(!seen.contains(r), "\(entry) does something of its own")
                seen.append(r)
                if entry.name == "Scale from the reference point" { #expect(touches(r, x: 64) && !touches(plain, x: 64), "\(entry): the other side grows too") }
                if entry.name == "Distort" { #expect(!touches(r, x: 64) && r[58 * 120 + 35] < 0.5, "\(entry): only that corner goes") }
            default: Issue.record("Nothing presses \(entry.section) ▸ \(entry.name)")
            }
        }
    }

    @Test func penToolKeys() throws {
        for entry in entries("Pen tool") {
            for chord in entry.chords {
                let stage = Stage(), s = stage.session
                defer { stage.close() }
                let corner = stage.addPath()
                s.setActiveTool(.pen)
                func anchors() -> [PathAnchor] { s.document.activePath?.subpaths.first?.anchors ?? [] }
                let before = anchors()
                try #require(before.count == 4)
                switch entry.name {
                case "Select points", "Delete the selected points":
                    let select = try #require(entries("Pen tool").first { $0.name == "Select points" }?.chords.first)
                    let delete = try #require(entries("Pen tool").first { $0.name == "Delete the selected points" }?.chords.first)
                    #expect(chord == select || chord == delete)
                    try stage.drag([corner], select)
                    #expect(anchors() == before, "\(entry): selecting changes nothing")
                    #expect(try stage.press(delete) && anchors() == Array(before.dropFirst()), "\(entry)")
                case "Convert a point":
                    try stage.drag([corner, corner + CGPoint(x: 12, y: 0)], chord)
                    #expect(anchors().count == 4 && anchors().first?.kind == .smooth, "\(entry)")
                case "Finish the path":
                    #expect(try stage.press(chord) && s.document.activePathID == nil && s.document.paths.count == 1, "\(entry) \(chord.text)")
                default: Issue.record("Nothing presses \(entry.section) ▸ \(entry.name)")
                }
            }
        }
    }
    #endif

    @Test func typeToolKeys() throws {
        for entry in entries("Type tool") {
            for chord in entry.chords {
                let s = EditorSession(document: Document(size: IntSize(width: 120, height: 100), background: .white), name: "Type", app: AppModel())
                let (window, view) = offscreenWindow()
                defer { window.close() }
                s.viewSize = view.bounds.size
                s.setActiveTool(.text)
                let click = ToolEvent(location: CGPoint(x: 8, y: 20), viewLocation: CGPoint(x: 8, y: 20))
                s.activeTool.mouseDown(click, s)
                s.activeTool.mouseUp(click, s)
                let editor = InlineTextEditorController(session: s, layerID: try #require(s.textEditingLayerID), hostView: view)
                editor.insert("A")
                let event = try chord.event()
                if !(chord.modifiers.contains(.command) && editor.view.performKeyEquivalent(with: event)) { editor.view.keyDown(with: event) }
                #expect(s.textEditingLayerID == nil, "\(entry)")
                #expect(s.document.allLayers.contains { $0.kind == .text } == (entry.name == "Finish typing"), "\(entry)")
                #expect(["Finish typing", "Cancel typing"].contains(entry.name), "Nothing presses \(entry.section) ▸ \(entry.name)")
            }
        }
    }

    // MARK: Panels

    @Test func layersPanelKeys() async throws {
        for entry in entries("Layers panel") {
            for (i, chord) in entry.chords.enumerated() {
                var d = Document(size: IntSize(width: 64, height: 64), background: .white)
                var buffer = PixelBuffer(width: 20, height: 20)
                buffer.fill(.black)
                var middle = Layer.pixels("Middle", buffer: buffer, at: IntPoint(x: 10, y: 10))
                middle.mask = LayerMask(size: IntSize(width: 32, height: 64))
                middle.mask?.defaultValue = 0
                let inside = Layer.pixels("Inside"), group = Layer.group("Group", children: [inside])
                d.layers += [middle, group]
                d.setActiveLayer(middle.id)
                let s = EditorSession(document: d, name: "Layers", app: AppModel()), list = LayersListController(session: s)
                let (window, host) = offscreenWindow(), view = list.makeView()
                view.frame = host.bounds
                host.addSubview(view)
                view.layoutSubtreeIfNeeded()
                defer { list.detach(); window.close() }
                let back = d.layers[0].id, isFirst = i == 0
                func press() throws -> Bool { try list.keyDown(chord.event()) }
                func click(_ part: LayerRowPart) throws {
                    let row = try #require(list.items.firstIndex(of: .layer(middle.id)))
                    let cell = try #require(view.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? LayerRowCell)
                    let x = try #require(stride(from: CGFloat(0), to: cell.bounds.width, by: 2).first { cell.part(at: CGPoint(x: $0, y: cell.bounds.midY)) == part })
                    let place = cell.convert(CGPoint(x: x + 4, y: cell.bounds.midY), to: nil)
                    list.mouseDown(try mouse(.leftMouseDown, place, window, chord.flags))
                    list.mouseUp(try mouse(.leftMouseUp, place, window, chord.flags))
                }
                switch entry.name {
                case "Select the layer above or below":
                    let next = isFirst ? inside.id : back
                    #expect(try press() && s.document.selectedLayerIDs == [next], "\(entry) \(chord.text)")
                case "Select several layers": #expect(try press() && s.document.selectedLayerIDs.count == 2, "\(entry) \(chord.text)")
                case "Move the layer up or down":
                    #expect(try press() && s.document.layers.map(\.id) == (isFirst ? [back, group.id, middle.id] : [middle.id, back, group.id]), "\(entry) \(chord.text)")
                case "Close or open a group":
                    s.selectLayer(group.id)
                    s.setGroupExpanded(group.id, isFirst)
                    #expect(try press() && s.layerRows.row(group.id)?.state.groupExpanded == !isFirst, "\(entry) \(chord.text)")
                case "Rename": #expect(try press() && list.renaming == middle.id, "\(entry)")
                case "Show or hide": #expect(try press() && s.document.layer(middle.id)?.isVisible == false, "\(entry)")
                case "Delete": #expect(try press() && s.document.layer(middle.id) == nil, "\(entry)")
                case "Show only this layer": await #expect(processExitsWith: .success) { await ShortcutCatalogTests.optionClickOnAnEye() }
                case "Select the layer's pixels":
                    try click(.thumbnail)
                    #expect(s.document.selection?.bounds == IntRect(x: 10, y: 10, width: 20, height: 20), "\(entry)")
                case "Select the mask's shape":
                    try click(.mask)
                    #expect(s.document.selection?.bounds == IntRect(x: 0, y: 0, width: 32, height: 64), "\(entry)")
                case "Turn the mask off or on":
                    try click(.mask)
                    #expect(s.document.layer(middle.id)?.mask?.isEnabled == false, "\(entry)")
                case "Clip to the layer below":
                    let row = view.table.rect(ofRow: try #require(list.items.firstIndex(of: .layer(middle.id))))
                    let place = view.table.convert(CGPoint(x: row.midX, y: row.maxY - 1), to: nil)
                    view.table.mouseDown(with: try mouse(.leftMouseDown, place, window, chord.flags))
                    view.table.mouseUp(with: try mouse(.leftMouseUp, place, window, chord.flags))
                    #expect(s.document.layer(middle.id)?.isClippingMask == true, "\(entry)")
                default: Issue.record("Nothing presses \(entry.section) ▸ \(entry.name)")
                }
            }
        }
    }

    /// The eye reads the keyboard itself, not the event. In a child process, where ⌥ can be held for the whole app.
    nonisolated private static func optionClickOnAnEye() async {
        await MainActor.run {
            _ = NSApplication.shared
            guard let held = class_getClassMethod(NSEvent.self, #selector(getter: NSEvent.modifierFlags)),
                  let option = class_getClassMethod(HeldOption.self, #selector(getter: HeldOption.modifierFlags)) else { exit(EXIT_FAILURE) }
            method_setImplementation(held, method_getImplementation(option))
            var d = Document(size: IntSize(width: 8, height: 8), background: .white)
            d.layers.append(.pixels("Top"))
            let s = EditorSession(document: d, name: "Eye", app: AppModel())
            LayersListController(session: s).eyeClicked(d.layers[1].id)
            #expect(s.document.layers.map(\.isVisible) == [false, true])
        }
    }

    @Test func pathsPanelKeys() throws {
        for entry in entries("Paths panel") {
            for (i, chord) in entry.chords.enumerated() {
                var d = Document(size: IntSize(width: 64, height: 64), background: .white)
                d.paths = (0..<3).map { square("Path \($0)", at: CGPoint(x: 10 + $0, y: 10), side: 20) }
                d.activePathID = d.paths[1].id
                let s = EditorSession(document: d, name: "Paths", app: AppModel()), list = PathsListController(session: s)
                let (window, host) = offscreenWindow(), view = list.makeView()
                view.frame = host.bounds
                host.addSubview(view)
                view.layoutSubtreeIfNeeded()
                defer { window.close() }
                func press() throws -> Bool { try list.keyDown(chord.event()) }
                switch entry.name {
                case "Select the path above or below": #expect(try press() && s.document.activePathID == d.paths[i == 0 ? 0 : 2].id, "\(entry) \(chord.text)")
                case "Rename": #expect(try press() && list.renaming == d.paths[1].id, "\(entry)")
                case "Delete": #expect(try press() && s.document.paths.map(\.name) == ["Path 0", "Path 2"], "\(entry)")
                case "Deselect the path": #expect(try press() && s.document.activePathID == nil && s.document.paths.count == 3, "\(entry)")
                case "Load the path as a selection":
                    let row = try #require(list.items.firstIndex(of: d.paths[1].id))
                    let cell = try #require(view.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? PathRowCell)
                    let place = cell.convert(CGPoint(x: cell.thumb.frame.midX, y: cell.thumb.frame.midY), to: nil)
                    list.mouseDown(try mouse(.leftMouseDown, place, window, chord.flags))
                    list.mouseUp(try mouse(.leftMouseUp, place, window, chord.flags))
                    #expect(s.document.selection?.bounds == IntRect(x: 11, y: 10, width: 20, height: 20), "\(entry)")
                default: Issue.record("Nothing presses \(entry.section) ▸ \(entry.name)")
                }
            }
        }
    }

    @Test func historyPanelKeys() async throws {
        #expect(entries("History panel").map(\.name) == ["Go back or forward a step"])
        let chords = try #require(entries("History panel").first).chords
        let s = EditorSession(document: Document(size: IntSize(width: 64, height: 48), background: .white), name: "History", app: AppModel())
        s.newLayer()
        s.selectAll()
        let panel = HostedPanel(HistoryPanel().environment(s).environment(s.app), size: CGSize(width: 300, height: 320), hasKeyboard: true)
        defer { panel.close() }
        #expect(panel.focusList(of: "New Layer"))
        /// The step whose row is shown as the current one.
        func shown() -> String? { panel.elements.first { ($0.node as AnyObject).isAccessibilitySelected?() == true }?.label }
        let names = s.history.entries.map(\.name)
        for (chord, step) in zip([chords[0]] + chords, [1, 0, 1]) {
            for type in [NSEvent.EventType.keyDown, .keyUp] { panel.window.sendEvent(try chord.event(panel.window, type)) }
            #expect(await eventually(step: panel.settle) { s.history.currentIndex == step && shown() == names[step] }, "\(chord.text) \(names) \(shown() ?? "-")")
        }
    }

    // MARK: Select and Mask

    @Test func selectAndMaskKeys() async throws {
        var d = Document(size: IntSize(width: 1600, height: 1200), background: .white)
        d.selection = Selection(rect: IntRect(x: 0, y: 0, width: 800, height: 1200), canvas: d.size)
        let s = EditorSession(document: d, name: "Mask", app: AppModel())
        let panel = HostedPanel(SelectAndMaskDialog().environment(s), size: CGSize(width: 1012, height: 780), hasKeyboard: true)
        defer { panel.close() }
        func picture() -> HostedPanel.Element? { panel.elements.first { $0.label.hasPrefix("Refined selection preview") } }
        try #require(await eventually(step: panel.settle) { picture() != nil && !panel.elements.contains { $0.label == "Preparing preview" } })
        func number(_ field: String) -> Double { Double((panel.field(field).map { panel.value(of: $0) } ?? "").split(separator: " ").first ?? "") ?? 0 }
        func strokes() -> String { picture()?.value ?? "" }
        func canvas() throws -> NSView {
            let frame = try #require(picture()).frame, point = panel.window.convertPoint(fromScreen: CGPoint(x: frame.midX, y: frame.midY))
            return try #require(panel.window.contentView?.superview?.hitTest(point))
        }
        func press(_ chord: KeyChord) throws {
            let event = try chord.event(panel.window), view = try canvas()
            if !chord.modifiers.contains(.command) || !view.performKeyEquivalent(with: event) { view.keyDown(with: event) }
            panel.settle()
        }
        func drag(_ flags: NSEvent.ModifierFlags = []) throws {
            let view = try canvas(), middle = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            view.mouseDown(with: try mouse(.leftMouseDown, middle, panel.window, flags))
            for x in [10.0, 40] { view.mouseDragged(with: try mouse(.leftMouseDragged, middle + CGPoint(x: x, y: 0), panel.window, flags)) }
            view.mouseUp(with: try mouse(.leftMouseUp, middle + CGPoint(x: 40, y: 0), panel.window, flags))
            panel.settle()
        }
        try #require(panel.type("50", into: "Brush Size"))
        for entry in entries("Select and Mask") {
            let chord = try #require(entry.chords.first)
            #expect(entry.chords.count == 1)
            switch entry.name {
            case "Smaller brush", "Larger brush":
                let before = number("Brush Size"), grows = entry.name == "Larger brush"
                try press(chord)
                #expect(await eventually(step: panel.settle) { grows ? number("Brush Size") > before : number("Brush Size") < before }, "\(entry)")
            case "Erase brush strokes":
                try drag(chord.flags)
                #expect(strokes() == "1 brush stroke", "\(entry): \(strokes())")
            case "Undo a brush stroke":
                try press(chord)
                #expect(await eventually(step: panel.settle) { strokes() == "No brush strokes" }, "\(entry)")
            case "Redo a brush stroke":
                try press(chord)
                #expect(await eventually(step: panel.settle) { strokes() == "1 brush stroke" }, "\(entry)")
            case "Pan":
                #expect(chord.isGesture && chord.modifiers == .space)
                let view = try canvas()
                view.keyDown(with: try KeyChord("Space").event(panel.window))
                try drag()
                view.keyUp(with: try KeyChord("Space").event(panel.window, .keyUp))
                #expect(strokes() == "1 brush stroke", "\(entry): nothing is painted")
            case "Zoom in", "Zoom out":
                let before = number("Zoom"), grows = entry.name == "Zoom in"
                try press(chord)
                #expect(await eventually(step: panel.settle) { grows ? number("Zoom") > before : number("Zoom") < before }, "\(entry)")
            case "Fit the picture", "100%":
                let fitted = number("Zoom")
                try press(KeyChord(.command, "="))
                try press(KeyChord(.command, "="))
                #expect(await eventually(step: panel.settle) { number("Zoom") > fitted })
                try press(chord)
                #expect(await eventually(step: panel.settle) { entry.name == "100%" ? number("Zoom") == 100 : number("Zoom") == fitted }, "\(entry): \(number("Zoom"))")
            default: Issue.record("Nothing presses \(entry.section) ▸ \(entry.name)")
            }
        }
    }

    // MARK: Helpers

    private func offscreenWindow() -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 300, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        window.contentView = view
        return (window, view)
    }

    private func mouse(_ type: NSEvent.EventType, _ p: CGPoint, _ window: NSWindow, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }
}

private func square(_ name: String, at p: CGPoint, side: CGFloat) -> VectorPath {
    let corners = [p, p + CGPoint(x: side, y: 0), p + CGPoint(x: side, y: side), p + CGPoint(x: 0, y: side)]
    return VectorPath(name: name, subpaths: [Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)])
}

private final class HeldOption: NSObject {
    @objc dynamic class var modifierFlags: NSEvent.ModifierFlags { .option }
}

private extension KeyChord {
    var flags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.control) { flags.insert(.control) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.command) { flags.insert(.command) }
        return flags
    }

    /// The press of this key on a US keyboard.
    @MainActor func event(_ window: NSWindow? = nil, _ type: NSEvent.EventType = .keyDown) throws -> NSEvent {
        let keys: [String: (UInt16, String)] = [
            "↑": (126, "\u{F700}"), "↓": (125, "\u{F701}"), "←": (123, "\u{F702}"), "→": (124, "\u{F703}"), "↩": (36, "\r"), "⎋": (53, "\u{1B}"),
            "⇥": (48, "\t"), "⌫": (51, "\u{7F}"), "Space": (49, " "), "[": (33, "["), "]": (30, "]"), "=": (24, "="), "-": (27, "-"),
            "0": (29, "0"), "1": (18, "1"), "2": (19, "2"), "3": (20, "3"), "4": (21, "4"), "5": (23, "5"), "6": (22, "6"), "7": (26, "7"),
            "8": (28, "8"), "9": (25, "9"), "Z": (6, "z"), "F": (3, "f"),
        ]
        // The canvas reads letters by what they type, so their key code doesn't matter.
        let (code, characters) = try #require(keys[key] ?? (key.count == 1 ? (0, key.lowercased()) : nil), "no key \(key)")
        return try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window?.windowNumber ?? 0, context: nil, characters: characters,
                                             charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }
}

#if DEBUG
/// A document's canvas in an offscreen window, at 100% with document point (0, 0) near its top left.
@MainActor private final class Stage {
    static let paper = RGBA(r: 0.2, g: 0.6, b: 0.4)
    let session: EditorSession
    let canvas: CanvasNSView
    private let window: NSWindow
    private let ignored = CanvasNSView.selfTestIgnoresKeyWindow

    init() {
        _ = NSApplication.shared
        session = EditorSession(document: Document(size: IntSize(width: 120, height: 100), background: Self.paper), name: "Keys", app: AppModel(),
                                viewDefaults: TestDefaults.make("shortcut-keys"))
        canvas = CanvasNSView(session: session)
        window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 320, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        canvas.layout()
        window.makeFirstResponder(canvas)
        session.viewport = Viewport(zoom: 2, center: CGPoint(x: 60, y: 50))
        CanvasNSView.selfTestIgnoresKeyWindow = true
    }

    func close() {
        CanvasNSView.selfTestIgnoresKeyWindow = ignored
        window.close()
    }

    /// Whether the canvas took the key.
    func press(_ chord: KeyChord) throws -> Bool { canvas.handleKey(try chord.event(window)) }

    /// Presses, moves and releases the mouse at document points, with the keys of `chord` held.
    func drag(_ points: [CGPoint], _ chord: KeyChord? = nil) throws {
        #expect(chord?.isGesture != false)
        let flags = chord?.flags ?? [], usesSpace = chord?.modifiers.contains(.space) == true
        if usesSpace { #expect(canvas.handleKey(try KeyChord("Space").event(window))) }
        // Fixed before the drag: a pan moves the document under the pointer.
        let places = points.map { canvas.convert(session.viewport.documentToView($0, viewSize: canvas.bounds.size), to: nil) }
        func event(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try event(.leftMouseDown, places[0]))
        for p in places.dropFirst() { canvas.mouseDragged(with: try event(.leftMouseDragged, p)) }
        canvas.mouseUp(with: try event(.leftMouseUp, places[places.count - 1]))
        if usesSpace { #expect(canvas.handleKey(try KeyChord("Space").event(window, .keyUp))) }
    }

    /// A 20-pixel box at (40, 40) on its own layer.
    @discardableResult func addBox() -> IntRect {
        var buffer = PixelBuffer(width: 20, height: 20)
        buffer.fill(.black)
        let layer = Layer.pixels("Box", buffer: buffer, at: IntPoint(x: 40, y: 40))
        session.performImmediately("Box") { $0.layers.append(layer); $0.setActiveLayer(layer.id) }
        return box
    }

    /// Where the active layer's pixels are.
    var box: IntRect { session.document.activeLayer?.raster?.contentBounds() ?? IntRect(x: 0, y: 0, width: 0, height: 0) }

    /// A square path, which becomes active. Returns its first corner.
    func addPath() -> CGPoint {
        let corner = CGPoint(x: 30, y: 30), path = square("Square", at: corner, side: 40)
        session.performImmediately("Path") { $0.paths = [path]; $0.activePathID = path.id }
        return corner
    }

    private func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> { session.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: x, y: y)) ?? .zero }
    func alpha(_ x: Int, _ y: Int) -> Float { pixel(x, y).w }
    func red(_ x: Int, _ y: Int) -> Float { pixel(x, y).x }
}
#endif
