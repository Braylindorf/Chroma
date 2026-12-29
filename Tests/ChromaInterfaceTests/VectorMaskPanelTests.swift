import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// The vector mask in the Layers panel's rows and in Properties, hosted and used as an assistive app and a mouse do.
@MainActor @Suite(.serialized) struct VectorMaskPanelTests {
    private typealias F = VectorMaskFixture

    // MARK: Layers row

    @MainActor private final class Row {
        let session: EditorSession
        let panel: HostedPanel
        let id: LayerID

        init(_ session: EditorSession, _ id: LayerID, width: CGFloat = 322, scheme: ColorScheme = .light) {
            self.session = session
            self.id = id
            panel = HostedPanel(LayersPanel().environment(session).environment(session.app).environment(\.colorScheme, scheme),
                                size: CGSize(width: width, height: 420), hasKeyboard: true)
            panel.window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            settle()
        }
        func close() { panel.close() }
        /// Lays out and draws the panel, which is when the table puts its rows in the window.
        func settle() {
            panel.settle()
            panel.window.displayIfNeeded()
        }

        /// A table describes its rows and cells with objects of its own, which answer only to the attributes an assistive
        /// app asks for by name.
        private static func attribute(_ node: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString("accessibilityAttributeValue:")
            return node.responds(to: selector) ? node.perform(selector, with: name)?.takeUnretainedValue() : nil
        }
        /// This layer's cell in the table. Nothing above it in these documents has rows for effects.
        private var cell: NSObject? {
            guard let index = session.layerRows.rows.firstIndex(where: { $0.id == id }),
                  let table = panel.elements.first(where: { $0.role == .table })?.node,
                  let rows = Self.attribute(table, "AXRows") as? [NSObject], rows.indices.contains(index) else { return nil }
            return (Self.attribute(rows[index], "AXChildren") as? [NSObject])?.first
        }
        /// What an assistive app reads for the row, and the actions it offers.
        var name: String? { cell.flatMap { Self.attribute($0, "AXDescription") as? String } }
        var actions: [NSAccessibilityCustomAction] {
            let selector = NSSelectorFromString("accessibilityCustomActions")
            guard let cell, cell.responds(to: selector) else { return [] }
            return cell.perform(selector)?.takeUnretainedValue() as? [NSAccessibilityCustomAction] ?? []
        }
        /// The elements inside this layer's row, once the table has put it in the window.
        var parts: [HostedPanel.Element] {
            (cell.flatMap { Self.attribute($0, "AXChildren") as? [NSObject] } ?? []).map { node in
                let any = node as AnyObject
                let origin = (Self.attribute(node, "AXPosition") as? NSValue)?.pointValue ?? .zero
                let size = (Self.attribute(node, "AXSize") as? NSValue)?.sizeValue ?? .zero
                return HostedPanel.Element(node: node, role: (any.accessibilityRole?() ?? nil) ?? .unknown, label: (any.accessibilityLabel?() ?? nil) ?? "",
                                           value: "", help: (any.accessibilityHelp?() ?? nil) ?? "",
                                           isEnabled: any.isAccessibilityEnabled?() ?? false, frame: NSRect(origin: origin, size: size))
            }.filter { panel.window.frame.contains($0.frame) }
        }
        func part(_ prefix: String) -> HostedPanel.Element? { parts.first { $0.label.hasPrefix(prefix) } }

        func click(_ prefix: String, _ modifiers: NSEvent.ModifierFlags = [], count: Int = 1) throws {
            let frame = try #require(part(prefix)?.frame, "\(prefix) in \(parts.map(\.label))")
            let point = panel.window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
            for n in 1...count {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                                windowNumber: panel.window.windowNumber, context: nil, eventNumber: 0,
                                                                clickCount: n, pressure: 1))
                    panel.window.sendEvent(event)
                }
            }
            settle()
        }

        /// The gray level drawn at a document pixel of a mask's thumbnail, 0 to 1.
        func shade(_ prefix: String, at p: IntPoint) throws -> CGFloat {
            let frame = try #require(part(prefix)?.frame), host = panel.host
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let box = panel.window.convertFromScreen(frame)
            // The picture is the canvas fitted into the thumbnail, centered.
            let canvas = session.document.size
            let scale = min(box.width, box.height) / CGFloat(max(canvas.width, canvas.height))
            let x = box.midX + (CGFloat(p.x) + 0.5 - CGFloat(canvas.width) / 2) * scale
            let y = host.bounds.height - box.midY + (CGFloat(p.y) + 0.5 - CGFloat(canvas.height) / 2) * scale
            let pixels = CGFloat(rep.pixelsWide) / host.bounds.width
            let color = try #require(rep.colorAt(x: Int(x * pixels), y: Int(y * pixels))?.usingColorSpace(.genericGray))
            return color.whiteComponent
        }
    }

    private func session(masked: Bool = true, pixelMask: Bool = true) throws -> (EditorSession, LayerID) {
        var layer = F.pixels("Paint")
        if pixelMask { layer.mask = LayerMask(size: F.size, fill: 255) }
        if masked { layer.vectorMask = try F.vectorMask() }
        var d = try F.document([F.pixels("Below"), layer])
        d.setActiveLayer(d.layers[0].id)
        return (F.session(d), layer.id)
    }

    @Test(arguments: [ColorScheme.light, .dark]) func theThumbnailShowsTheOutline(scheme: ColorScheme) async throws {
        let (s, id) = try session()
        let row = Row(s, id, scheme: scheme)
        defer { row.close() }
        try #require(await eventually(step: { row.settle() }) { row.part("Vector mask") != nil }, "\(row.parts.map(\.label))")
        let pixel = try #require(row.part("Layer mask")), vector = try #require(row.part("Vector mask"))
        #expect(pixel.label == "Layer mask" && vector.label == "Vector mask" && vector.role == .button)
        #expect(vector.help.isEmpty == false && vector.help != pixel.help)
        #expect(vector.frame.minX >= pixel.frame.maxX, "after the layer mask's")
        #expect(try await eventually(step: { row.settle() }) { try row.shade("Vector mask", at: F.hole) < 0.7 })
        #expect(try row.shade("Vector mask", at: F.inside) > 0.97)
        let gray = 0.3...0.7
        for p in [F.hole, F.outside, IntPoint(x: 3, y: 44)] { #expect(gray.contains(try row.shade("Vector mask", at: p)), "\(p)") }
        #expect(try row.shade("Layer mask", at: F.outside) > 0.97)
    }

    /// The picture follows the mask when a linked layer moves.
    @Test func theThumbnailMovesWithTheMask() throws {
        let mask = try #require(try F.vectorMask().applying(CGAffineTransform(translationX: 16, y: 0)))
        let image = try #require(ImageSampling.thumbnail(of: mask, canvas: F.size, maxSide: 64))
        let gray = try #require(image.dataProvider?.data as Data?)
        func shade(_ p: IntPoint) -> UInt8 { gray[p.y * image.bytesPerRow + p.x] }
        #expect((120...136).contains(shade(IntPoint(x: 12, y: 12))) && shade(IntPoint(x: 28, y: 12)) == 255)
        #expect((120...136).contains(shade(IntPoint(x: 41, y: 25))) && shade(IntPoint(x: 52, y: 12)) == 255)
    }

    @Test func clicksSelectLoadAndToggle() async throws {
        let (s, id) = try session()
        let below = s.document.layers[0].id, row = Row(s, id)
        defer { row.close() }
        try #require(await eventually(step: { row.settle() }) { row.part("Vector mask") != nil })
        let steps = { s.history.entries.dropFirst().map(\.name) }

        try row.click("Vector mask", .shift)
        #expect(s.document.layer(id)?.vectorMask?.isEnabled == false && s.document.layer(id)?.mask?.isEnabled == true)
        #expect(steps() == ["Disable Vector Mask"] && s.document.activeLayerID == below, "⇧-click leaves the selection alone")
        #expect(row.part("Vector mask")?.label == "Vector mask, off" && row.part("Layer mask")?.label == "Layer mask")
        #expect(try F.alpha(s, F.outside) == 1)

        // Its shape loads whether or not the mask is on, as the layer mask's does.
        for enabled in [false, true] {
            if enabled { try row.click("Vector mask", .shift) }
            s.deselect()
            try row.click("Vector mask", .command)
            let selection = try #require(s.document.selection)
            #expect(selection.coverage(F.inside.x, F.inside.y) == 1 && selection.coverage(F.hole.x, F.hole.y) == 0 && selection.coverage(F.outside.x, F.outside.y) == 0)
            #expect(selection.bounds == IntRect(x: 8, y: 8, width: 32, height: 32))
            #expect(s.history.current.name == "Load Selection" && s.document.activeLayerID == below)
        }
        #expect(row.part("Vector mask")?.label == "Vector mask")

        // ⌘ replaces the selection whatever else is held, exactly as on the layer mask.
        let everything = { s.perform("All") { $0.selection = .all(F.size) } }
        for extra: NSEvent.ModifierFlags in [.shift, .option, [.shift, .option]] {
            var loaded: [GrayBuffer] = []
            for mask in ["Layer mask", "Vector mask"] {
                everything()
                try row.click(mask, extra.union(.command))
                loaded.append(try #require(s.document.selection?.mask))
            }
            #expect(loaded[0].data.allSatisfy { $0 == 255 } && loaded[1][F.inside.x, F.inside.y] == 255 && loaded[1][F.outside.x, F.outside.y] == 0)
        }

        let count = s.history.entries.count
        try row.click("Vector mask", count: 2)
        #expect(s.history.entries.count == count && s.activeDialog == nil)
        #expect(s.document.activeLayerID == id && s.paintTarget == .pixels, "a click selects the layer; a double-click adds nothing")
        s.undo()
    }

    @Test func clicksThatCantWorkSayWhy() async throws {
        let (s, id) = try session()
        s.setLocks(id, .all)
        let row = Row(s, id)
        defer { row.close() }
        try #require(await eventually(step: { row.settle() }) { row.part("Vector mask") != nil })
        let count = s.history.entries.count
        try row.click("Vector mask", .shift)
        #expect(s.statusMessage == F.locked && s.history.entries.count == count && s.document.layer(id)?.vectorMask?.isEnabled == true)
        try row.click("Vector mask", .command)
        #expect(s.document.selection?.coverage(F.inside.x, F.inside.y) == 1, "a locked layer's mask still loads")
        // A mask with nothing on the canvas loads nothing and keeps the selection.
        s.setLocks(id, [])
        let away = VectorPath(name: "Away", subpaths: [F.contour(CGRect(x: 500, y: 500, width: 20, height: 20))])
        let mask = try F.vectorMask(away)
        s.perform("Move away") { try? $0.setVectorMask(mask, for: id) }
        let kept = s.document.selection?.mask, steps = s.history.entries.count
        try row.click("Vector mask", .command)
        #expect(s.statusMessage == "The vector mask shows nothing on the canvas.")
        #expect(s.document.selection?.mask == kept && s.history.entries.count == steps)
    }

    @Test func assistiveAppsHearWhichMaskIsOff() async throws {
        let (s, id) = try session()
        let row = Row(s, id)
        defer { row.close() }
        try #require(await eventually(step: { row.settle() }) { row.name != nil }, "the row has a name")
        #expect(row.name == "Paint, pixel layer")
        s.setMaskEnabled(id, false)
        row.settle()
        #expect(row.name == "Paint, pixel layer, layer mask off")
        try F.choose("Disable Vector Mask", s, id)
        row.settle()
        #expect(row.name == "Paint, pixel layer, layer mask off, vector mask off")
        s.setMaskEnabled(id, true)
        s.selectLayer(id)
        row.settle()
        #expect(row.name == "Paint, pixel layer, painting here, vector mask off")
        let names = { row.actions.map(\.name) }
        #expect(names().contains("Layer mask") && names().contains("Enable vector mask"))
        let enable = try #require(row.actions.first { $0.name == "Enable vector mask" }?.handler)
        #expect(enable())
        row.settle()
        #expect(s.document.layer(id)?.vectorMask?.isEnabled == true && names().contains("Disable vector mask"))
    }

    /// The narrowest dock, nested two groups deep, with both masks, effects and a lock: nothing covers anything else,
    /// every part keeps a usable size and a click lands on the part under it.
    @Test(arguments: [(253.0, 0), (253.0, 2), (322.0, 2), (552.0, 0)]) func aFullRowStaysUsable(width: Double, depth: Int) async throws {
        var layer = F.pixels("Paint with a long name")
        layer.mask = LayerMask(size: F.size, fill: 255)
        layer.vectorMask = try F.vectorMask()
        layer.locks = .position
        var style = LayerStyle()
        style.stroke = StrokeEffect()
        layer.style = style
        let id = layer.id
        var top = layer
        for i in 0..<depth { top = Layer.group("Group \(i)", children: [top]) }
        let s = try F.session([F.pixels("Below"), top])
        let row = Row(s, id, width: width)
        defer { row.close() }
        try #require(await eventually(step: { row.settle() }) { row.part("Vector mask") != nil })
        let names = ["Hide Paint", "Layer mask", "Vector mask", "Layer effects", "Locked"]
        let frames = try names.map { name in try #require(row.part(name)?.frame, "\(name)") }
        for (i, pair) in zip(frames, frames.dropFirst()).enumerated() {
            #expect(pair.0.maxX <= pair.1.minX, "\(names[i]) runs into \(names[i + 1]) at \(width)")
        }
        for i in [1, 2] { #expect(frames[i].width >= 20 && frames[i].height >= 20, "\(names[i]): \(frames[i].size)") }
        #expect(frames[1].size == frames[2].size)
        if width > 400 { #expect(frames[1].width == 32, "full size when there is room") }
        #expect(frames[3].minX - frames[2].maxX >= LayerRowMetrics.nameMin, "the name keeps some room")
        try row.click("Vector mask", .shift)
        #expect(s.document.layer(id)?.vectorMask?.isEnabled == false && s.document.layer(id)?.mask?.isEnabled == true)
        try row.click("Layer mask", .shift)
        #expect(s.document.layer(id)?.mask?.isEnabled == false)
    }

    // MARK: When the thumbnail is rebuilt

    /// The row's thumbnail keys without the layer's own picture: what decides whether a mask's is drawn again.
    private func maskKeys(_ s: EditorSession, _ id: LayerID) -> RowThumbnails? {
        var keys = s.layerRows.row(id)?.thumbnails
        keys?.layer = nil
        return keys
    }

    @Test func onlyTheMaskAndTheCanvasRebuildTheThumbnail() throws {
        let (s, id) = try session(masked: false)
        s.selectLayer(id)
        let bare = maskKeys(s, id)
        let mask = try F.vectorMask()
        s.perform("Mask") { try? $0.setVectorMask(mask, for: id) }
        let shown = maskKeys(s, id)
        try #require(shown != bare, "a vector mask has a thumbnail of its own")

        // Painting the layer and its layer mask.
        s.perform("Paint") { d in
            d.updateLayer(id) { $0.withPixels { $0.write(PixelBuffer(width: 4, height: 4, fill: .white), atDocument: .zero) } }
        }
        #expect(maskKeys(s, id) == shown, "painting")
        s.setActiveTool(.brush)
        for p in [CGPoint(x: 10, y: 10), CGPoint(x: 30, y: 30)] { s.activeTool.mouseMoved(ToolEvent(location: p), s) }
        s.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        s.activeTool.mouseDragged(ToolEvent(location: CGPoint(x: 30, y: 30)), s)
        #expect(maskKeys(s, id) == shown, "during a stroke")
        s.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 30, y: 30)), s)
        s.endPendingToolEdits()
        #expect(maskKeys(s, id) == shown, "after a stroke")

        // Panning, zooming, selecting, renaming and hiding.
        var v = s.viewport
        v.center.x += 40; v.zoom *= 2
        s.viewport = v
        s.selectLayer(s.document.layers[0].id)
        s.selectLayer(id)
        s.renameLayer(id, "Renamed")
        s.setVisibility(id, false)
        s.setVisibility(id, true)
        s.setOpacity(id, 0.5, commit: true)
        #expect(maskKeys(s, id) == shown)

        // Moving the layer carries a linked mask on every event; the row waits for the drop.
        s.viewport = Viewport(zoom: 1, center: .zero)
        s.setActiveTool(.move)
        let tool = s.activeTool
        tool.mouseDown(ToolEvent(location: CGPoint(x: 12, y: 12)), s)
        for x in 13...20 {
            tool.mouseDragged(ToolEvent(location: CGPoint(x: CGFloat(x), y: 12)), s)
            #expect(maskKeys(s, id) == shown, "while dragging to \(x)")
        }
        tool.mouseUp(ToolEvent(location: CGPoint(x: 20, y: 12)), s)
        s.endPendingToolEdits()
        #expect(s.document.layer(id)?.vectorMask?.bounds == IntRect(x: 16, y: 8, width: 32, height: 32))
        #expect(maskKeys(s, id) != shown, "the drop changes the mask")
        s.undo()
        #expect(maskKeys(s, id)?.mask == shown?.mask && s.document.layer(id)?.vectorMask == mask)

        let before = maskKeys(s, id)
        s.perform("Canvas Size") { $0.size = IntSize(width: 128, height: 48) }
        #expect(maskKeys(s, id) != before, "a new canvas size")
        s.undo()
        s.perform("Unmask") { try? $0.removeVectorMask(for: id) }
        #expect(maskKeys(s, id)?.mask == bare?.mask)
    }

    // MARK: Properties

    private struct Properties: NSViewRepresentable {
        let controller: PropertiesController
        func makeNSView(context: Context) -> PropertiesPanelView { controller.makeView() }
        func updateNSView(_ view: PropertiesPanelView, context: Context) {}
    }

    private func properties(_ s: EditorSession) -> HostedPanel {
        let prefs = CanvasPreferences(defaults: TestDefaults.make("vector-mask-properties"))
        return HostedPanel(Properties(controller: PropertiesController(session: s, app: s.app, prefs: prefs)), size: CGSize(width: 300, height: 1000))
    }

    private static let controls = ["Vector mask on", "Link vector mask to layer", "Select vector mask", "Rasterize vector mask", "Delete vector mask"]

    private func control(_ label: String, _ panel: HostedPanel) -> HostedPanel.Element? { panel.elements.first { $0.label == label } }
    @discardableResult private func press(_ label: String, _ panel: HostedPanel) throws -> Bool {
        let node = try #require(control(label, panel)?.node as? NSView, "\(label)")
        defer { panel.settle() }
        return node.accessibilityPerformPress()
    }

    @Test func propertiesShowAndChangeTheVectorMask() async throws {
        let (s, id) = try session(masked: false)
        s.selectLayer(id)
        let panel = properties(s)
        defer { panel.close() }
        try #require(await eventually(step: { panel.settle() }) { control("Layer mask on", panel) != nil }, "\(panel.elements.map(\.label))")
        for label in Self.controls { #expect(control(label, panel) == nil, "\(label) without a vector mask") }

        try F.choose("Add Vector Mask from Current Path", s, id)
        panel.settle()
        for label in Self.controls {
            #expect(control(label, panel)?.isEnabled == true, "\(label)")
            #expect(control(label, panel)?.help.isEmpty == false, "\(label) has a help tag")
        }
        #expect(control("Vector Mask", panel) != nil && control("Layer Mask", panel) != nil)
        #expect(control("Vector mask on", panel)?.isChecked == true && control("Link vector mask to layer", panel)?.isChecked == true)
        let labels = panel.elements.filter { [.button, .checkBox].contains($0.role) && $0.label.lowercased().contains("mask") }.map(\.label)
        #expect(Set(labels).count == labels.count, "no two controls share a name: \(labels)")

        try press("Vector mask on", panel)
        #expect(s.document.layer(id)?.vectorMask?.isEnabled == false && s.history.current.name == "Disable Vector Mask")
        #expect(control("Vector mask on", panel)?.isChecked == false)
        #expect(control("Rasterize vector mask", panel)?.isEnabled == false)
        #expect(control("Rasterize vector mask", panel)?.help == "Enable the vector mask to rasterize it.")
        s.undo()
        panel.settle()
        #expect(control("Vector mask on", panel)?.isChecked == true && control("Rasterize vector mask", panel)?.isEnabled == true)

        try press("Link vector mask to layer", panel)
        #expect(s.document.layer(id)?.vectorMask?.isLinked == false && s.history.current.name == "Unlink Vector Mask")
        try press("Select vector mask", panel)
        #expect(s.document.selection?.bounds == IntRect(x: 8, y: 8, width: 32, height: 32))

        s.setLocks(id, .pixels)
        panel.settle()
        let count = s.history.entries.count
        for label in Self.controls where label != "Select vector mask" {
            #expect(control(label, panel)?.isEnabled == false && control(label, panel)?.help == F.locked, "\(label)")
            #expect(try !press(label, panel), "\(label)")
        }
        // A click reaches the checkbox whether or not it's on.
        for label in Self.controls.prefix(2) {
            let box = try #require(control(label, panel)?.node as? NSView)
            let center = box.convert(CGPoint(x: box.bounds.midX, y: box.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: center, modifierFlags: [], timestamp: 0,
                                                            windowNumber: panel.window.windowNumber, context: nil, eventNumber: 0,
                                                            clickCount: 1, pressure: 1))
                if type == .leftMouseDown { box.mouseDown(with: event) } else { box.mouseUp(with: event) }
            }
        }
        #expect(control("Select vector mask", panel)?.isEnabled == true)
        #expect(s.history.entries.count == count && control("Vector mask on", panel)?.isChecked == true)
        s.setLocks(id, [])
        panel.settle()

        try press("Rasterize vector mask", panel)
        #expect(s.document.layer(id)?.vectorMask == nil && s.document.layer(id)?.mask?.value(atDocument: F.outside) == 0)
        #expect(control("Vector mask on", panel) == nil)
        s.undo()
        panel.settle()
        try press("Delete vector mask", panel)
        #expect(s.document.layer(id)?.vectorMask == nil && s.document.layer(id)?.mask?.value(atDocument: F.outside) == 255)
        #expect(control("Vector mask on", panel) == nil && control("Layer mask on", panel) != nil)
        s.selectLayer(s.document.layers[0].id)
        panel.settle()
        #expect(control("Layer mask on", panel) == nil)
    }

    /// Groups, adjustments and shapes show it below their own section.
    @Test func everyKindOfLayerHasTheSection() async throws {
        var shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 0, y: 0, width: 64, height: 48))
        shape.fill = .black
        let drawn = ShapeRenderer.render(shape, colorSpace: ChromaCore.Document(size: F.size).colorSpace)
        for var layer in [Layer.group("Group", children: [F.pixels("Card")]), Layer(name: "Invert", content: .adjustment(.invert)),
                          Layer(name: "Shape", content: .shape(shape, rendered: drawn))] {
            layer.vectorMask = try F.vectorMask()
            let s = try F.session([F.pixels("Below"), layer])
            let panel = properties(s)
            defer { panel.close() }
            #expect(await eventually(step: { panel.settle() }) { control("Vector mask on", panel) != nil }, "\(layer.name)")
            #expect(control("Layer mask on", panel) == nil, "\(layer.name)")
            try press("Vector mask on", panel)
            #expect(s.document.layer(layer.id)?.vectorMask?.isEnabled == false, "\(layer.name)")
        }
    }
}
