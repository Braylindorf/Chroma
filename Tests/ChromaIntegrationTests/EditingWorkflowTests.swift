import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// End-to-end workflows through `EditorSession` using the real tools, GPU engines and file formats.
@MainActor
@Suite(.serialized) struct EditingWorkflowTests {
    let app = AppModel()

    func makeSession(_ w: Int = 400, _ h: Int = 300) -> EditorSession {
        app.openWindow = nil
        return app.createDocument(NewDocumentSpec(name: "Test", size: IntSize(width: w, height: h)))
    }

    func drag(_ tool: any Tool, _ s: EditorSession, from a: CGPoint, to b: CGPoint, steps: Int = 20, mods: ToolModifiers = []) {
        tool.mouseDown(ToolEvent(location: a, modifiers: mods, timestamp: 0), s)
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            tool.mouseDragged(ToolEvent(location: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t),
                                        modifiers: mods, timestamp: Double(i) / 120), s)
        }
        tool.mouseUp(ToolEvent(location: b, modifiers: mods, timestamp: Double(steps + 1) / 120), s)
    }

    func flat(_ s: EditorSession) -> PixelBuffer { s.compositor.flatten(s.document) }

    @Test func resizingPastTheMaskOriginLimitPreservesTheLastReadableSave() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        let size = IntSize(width: 8, height: 8), origin = IntPoint(x: Int.max / 4, y: 0)
        var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 8, height: 8, fill: .white), at: .zero, format: .rgba8)
        layer.mask = LayerMask(size: size, fill: 255, origin: origin)
        try DocumentIO.writeNative(Document(size: size, layers: [layer]), to: url)
        let bytes = try Data(contentsOf: url)
        let opened = try DocumentIO.read(from: url)
        try #require(opened.layers.first?.mask?.origin == origin)
        let edited = ImageOps.resizeCanvas(opened, to: .init(width: 10, height: 8), anchor: .center, fill: nil)
        try #require(edited.layers.first?.mask?.origin.x == origin.x + 1)
        do {
            try DocumentIO.writeNative(edited, to: url)
            Issue.record("Saved a mask that cannot be reopened")
        } catch IOError.writeFailed {}
        #expect(try Data(contentsOf: url) == bytes)
        #expect(try DocumentIO.read(from: url).layers.first?.mask?.origin == origin)
    }

    @Test func brushPaintsOnNewLayerAndUndoRestores() {
        let s = makeSession()
        s.newLayer()
        app.foregroundColor = RGBA(r: 1, g: 0, b: 0)
        app.toolOptions.paint.brush.diameter = 20
        app.toolOptions.paint.brush.hardness = 1
        app.activeToolID = .brush
        let brush = s.tool(for: .brush)
        drag(brush, s, from: CGPoint(x: 50, y: 150), to: CGPoint(x: 350, y: 150))
        #expect(s.history.current.name.contains("Brush"))
        let p = flat(s).color(200, 150)
        #expect(p.r > 0.95 && p.g < 0.05, "painted pixel \(p)")
        #expect(flat(s).color(200, 20).g > 0.95, "unpainted stays white")
        s.undo()
        #expect(flat(s).color(200, 150).g > 0.95, "undo removes stroke")
        s.redo()
        #expect(flat(s).color(200, 150).g < 0.05, "redo restores stroke")
    }

    @Test func marqueeFillAndFilterRespectSelection() {
        let s = makeSession()
        let marquee = s.tool(for: .rectangularMarquee)
        drag(marquee, s, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 200, y: 200))
        let b = s.document.selection?.bounds
        #expect(b != nil && abs(b!.width - 100) <= 1 && abs(b!.height - 100) <= 1, "selection \(String(describing: b))")
        s.fillSelection(with: RGBA(r: 0, g: 0, b: 1))
        #expect(flat(s).color(150, 150).b > 0.95 && flat(s).color(150, 150).r < 0.05)
        #expect(flat(s).color(50, 50).r > 0.95, "outside selection untouched")
        s.applyFilter(.gaussianBlur(radius: 8))
        let edge = flat(s).color(101, 150)
        #expect(edge.r > 0.02 && edge.r < 0.98, "blur softens inside edge: \(edge)")
        #expect(flat(s).color(95, 150).r > 0.99, "outside selection not blurred")
    }

    @Test func adjustmentLayerInvertsComposite() {
        let s = makeSession()
        s.addAdjustmentLayer(.invert)
        #expect(flat(s).color(10, 10).r < 0.02, "white inverted to black")
        s.addAdjustmentLayer(.hueSaturation({ var p = HueSaturationParams(); p.lightness = 50; return p }()))
        #expect(flat(s).color(10, 10).r > 0.3)
    }

    @Test func textAndShapeLayersRender() {
        let s = makeSession()
        app.foregroundColor = .black
        app.toolOptions.vector.fontSize = 60
        let type = s.tool(for: .text)
        type.mouseDown(ToolEvent(location: CGPoint(x: 40, y: 120)), s)
        type.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 120)), s)
        let id = try! #require(s.textEditingLayerID)
        guard case .text(var text, _)? = s.document.layer(id)?.content else { Issue.record("not text"); return }
        text.string = "Chroma"
        s.updateText(id, text, commit: "Type Layer")
        s.textEditingLayerID = nil
        let img = flat(s)
        var dark = 0
        for y in 0..<img.height { for x in 0..<img.width where img.color(x, y).r < 0.5 { dark += 1 } }
        #expect(dark > 500, "text drew \(dark) dark pixels")

        app.foregroundColor = RGBA(r: 0, g: 1, b: 0)
        let rect = s.tool(for: .rectangle)
        drag(rect, s, from: CGPoint(x: 300, y: 200), to: CGPoint(x: 380, y: 280))
        #expect(s.document.activeLayer?.kind == .shape)
        #expect(flat(s).color(340, 240).g > 0.95 && flat(s).color(340, 240).r < 0.05)
    }

    @Test func freeTransformScalesLayer() {
        let s = makeSession()
        var l = Layer.pixels("Box", buffer: PixelBuffer(width: 50, height: 50, fill: .black), at: IntPoint(x: 100, y: 100))
        l.id = LayerID()
        s.addLayer(l, name: "Add")
        SelectionTools.beginFreeTransform(s)
        let move = s.tool(for: .move)
        #expect(move.hasPendingState)
        // Drag bottom-right handle from (150,150) to (200,200).
        drag(move, s, from: CGPoint(x: 150, y: 150), to: CGPoint(x: 200, y: 200))
        move.commitPending(s)
        let b = s.document.layer(l.id)?.raster?.contentBounds()
        #expect(b != nil && b!.width >= 95 && b!.width <= 102, "scaled bounds \(String(describing: b))")
    }

    @Test func filterPreviewCommitAndCancel() {
        let s = makeSession()
        s.fillSelection(with: .black)
        s.selectAll()
        s.beginPreview()
        s.updatePreview { d in
            let sel = d.selection
            let size = d.size
            d.updateLayer(d.activeLayerID!) { l in l.withPixels { r in
                try? FilterEngine().applyAdjustment(.invert, to: &r, canvas: size, selection: sel)
            } }
        }
        #expect(flat(s).color(5, 5).r > 0.95)
        s.endPreview(commit: nil)
        #expect(flat(s).color(5, 5).r < 0.05, "cancel restores")
    }

    @Test func saveAndReopenNativePSDAndPNG() throws {
        let s = makeSession()
        s.newLayer()
        s.fillSelection(with: RGBA(r: 0.2, g: 0.6, b: 0.9, a: 0.7))
        s.setBlendMode(s.document.activeLayerID!, .multiply)
        s.addMask(s.document.activeLayerID!, .revealAll)
        s.newGroup()
        s.addAdjustmentLayer(.curves(.init()))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-int-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reference = flat(s)

        let native = dir.appendingPathComponent("a.chroma")
        try DocumentIO.writeNative(s.document, to: native)
        let back = try DocumentIO.read(from: native)
        #expect(back.allLayers.map(\.name) == s.document.allLayers.map(\.name))
        #expect(Compositor().flatten(back) == reference, "native round trip is exact")

        let psd = dir.appendingPathComponent("a.psd")
        try DocumentIO.writePSD(s.document, flattened: reference, to: psd)
        let psdBack = try DocumentIO.read(from: psd)
        #expect(psdBack.allLayers.count == s.document.allLayers.count)
        let pf = Compositor().flatten(psdBack)
        let a = pf.color(10, 10), r = reference.color(10, 10)
        #expect(abs(a.r - r.r) < 0.02 && abs(a.b - r.b) < 0.02, "psd composite \(a) vs \(r)")

        let png = dir.appendingPathComponent("a.png")
        try DocumentIO.export(reference, colorProfile: .sRGB, resolution: 72, format: .png, options: ExportOptions(), to: png)
        let pngBack = try DocumentIO.read(from: png)
        #expect(pngBack.size == s.document.size)
    }

    @Test func layerStructureOperations() {
        let s = makeSession()
        s.newLayer(); s.fillSelection(with: RGBA(r: 1, g: 0, b: 0, a: 0.5))
        s.mergeDown()
        #expect(s.document.layers.count == 1)
        s.newLayer(); s.newLayer()
        s.groupSelectedLayers()
        #expect(s.document.layers.contains { $0.isGroup })
        s.duplicateActiveLayer()
        s.flattenImage()
        #expect(s.document.layers.count == 1)
        s.transformDocument("Image Size") { ImageOps.resizeImage($0, to: IntSize(width: 200, height: 150), interpolation: .bicubic) }
        #expect(s.document.size == IntSize(width: 200, height: 150))
        #expect(flat(s).width == 200)
    }

    /// A deep knockout shows the Background, which takes no part in the merge.
    @Test func mergeDownKeepsWhatADeepKnockoutExposes() throws {
        let s = makeSession(8, 8)
        #expect(s.document.layers.first?.isBackgroundLayer == true)
        for color in [RGBA(r: 1, g: 0, b: 0), RGBA(r: 0, g: 1, b: 0), RGBA(r: 0, g: 0, b: 1)] {
            s.newLayer()
            s.fillSelection(with: color)
        }
        let blue = try #require(s.document.activeLayerID)
        s.perform("Knockout") { d in d.updateLayer(blue) { $0.fillOpacity = 0.5; $0.knockout = .deep } }
        let before = flat(s).pixel(4, 4)
        #expect(abs(before.x - 0.5) < 0.01 && abs(before.y - 0.5) < 0.01 && before.z > 0.99, "\(before)")
        s.mergeDown()
        let after = flat(s).pixel(4, 4)
        #expect(s.document.layers.count == 3 && s.document.activeLayer?.knockout == LayerKnockout.none)
        #expect(max(abs(after.x - before.x), abs(after.y - before.y), abs(after.z - before.z), abs(after.w - before.w)) < 0.01, "\(after)")
    }

    @Test func mergeDownBakesLayerStyleOnce() {
        let s = makeSession(200, 200)
        s.newLayer()
        s.newLayer()
        let top = s.document.activeLayerID!
        s.setSelection(Selection(rect: IntRect(x: 60, y: 60, width: 80, height: 80), canvas: s.document.size), name: "Select")
        s.fillSelection(with: RGBA(r: 0, g: 0, b: 1))
        s.deselect()
        var style = LayerStyle()
        var stroke = StrokeEffect(); stroke.size = 6; stroke.color = RGBA(r: 1, g: 0, b: 0); stroke.position = .outside
        style.stroke = stroke
        var shadow = DropShadowEffect(); shadow.opacity = 0.5; shadow.distance = 10; shadow.size = 4
        // Multiply would depend on the background below the empty merge target.
        shadow.blendMode = .normal
        style.dropShadow = shadow
        s.setLayerStyle(top, style, commit: "Layer Style")
        let before = flat(s)
        #expect(before.color(57, 100).r > 0.9, "stroke drawn outside the box")
        #expect(s.availability.mergeDown == nil)
        s.mergeDown()
        #expect(s.document.layer(s.document.activeLayerID!)?.style == nil, "merged layer keeps no style")
        let after = flat(s)
        var maxDiff: Float = 0
        for y in stride(from: 0, to: 200, by: 3) { for x in stride(from: 0, to: 200, by: 3) {
            let a = before.pixel(x, y), b = after.pixel(x, y)
            maxDiff = max(maxDiff, abs(a.x - b.x), abs(a.y - b.y), abs(a.z - b.z), abs(a.w - b.w))
        } }
        #expect(maxDiff < 0.01, "merge must look identical (max diff \(maxDiff))")
    }
}
