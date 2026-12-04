import AppKit
import ChromaCore
@testable import ChromaTools
@testable import ChromaUI
import Foundation
import SwiftUI
import Testing

extension VectorOptions {
    /// These options as saved with the Pen tools drawing shapes.
    func drawingPenShapes() throws -> Self {
        var saved = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String: Any])
        saved["penOutput"] = "shape"
        return try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: saved))
    }
}

/// A session driven with tool events, as the canvas sends them.
@MainActor
struct PenShapeFixture {
    let session: EditorSession
    static let size = IntSize(width: 120, height: 100)
    static let base = Layer.pixels("Base", format: .rgba8)

    init(_ document: ChromaCore.Document, shapes: Bool = false) throws {
        let defaults = TestDefaults.make("pen-shape")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        app.foregroundColor = RGBA(r: 1, g: 0, b: 0)
        if shapes { app.toolOptions.vector = try app.toolOptions.vector.drawingPenShapes() }
        session = EditorSession(document: document, name: "Pen shape", app: app, viewDefaults: defaults)
        session.viewport = Viewport(zoom: 2, center: .zero)
    }

    init(shapes: Bool, format: PixelFormat = .rgba8) throws {
        var document = ChromaCore.Document(size: Self.size, pixelFormat: format, background: .clear)
        document.layers[0].name = "Base"
        try self.init(document, shapes: shapes)
    }

    var tool: any Tool { session.activeTool }
    var active: Layer? { session.document.activeLayer }
    var shape: ShapeContent? { if case .shape(let shape, _)? = active?.content { shape } else { nil } }
    var raster: RasterContent? { active?.raster }
    var outline: [Subpath]? { Self.outline(active) }
    var names: [String] { session.document.allLayers.map(\.name) }
    var step: Int { session.history.currentIndex }

    static func outline(_ layer: Layer?) -> [Subpath]? {
        guard case .shape(let shape, _)? = layer?.content, case .cubicPath(let outline) = shape.kind else { return nil }
        return outline.subpaths
    }

    func down(_ x: CGFloat, _ y: CGFloat, _ modifiers: ToolModifiers = [], count: Int = 1) {
        tool.mouseDown(ToolEvent(location: CGPoint(x: x, y: y), modifiers: modifiers, clickCount: count), session)
    }
    func drag(_ x: CGFloat, _ y: CGFloat, _ modifiers: ToolModifiers = []) {
        tool.mouseDragged(ToolEvent(location: CGPoint(x: x, y: y), modifiers: modifiers), session)
    }
    func up(_ x: CGFloat, _ y: CGFloat, _ modifiers: ToolModifiers = []) {
        tool.mouseUp(ToolEvent(location: CGPoint(x: x, y: y), modifiers: modifiers), session)
    }
    func move(_ x: CGFloat, _ y: CGFloat, _ modifiers: ToolModifiers = []) {
        tool.mouseMoved(ToolEvent(location: CGPoint(x: x, y: y), modifiers: modifiers), session)
    }
    func click(_ x: CGFloat, _ y: CGFloat, _ modifiers: ToolModifiers = [], count: Int = 1) {
        down(x, y, modifiers, count: count)
        up(x, y, modifiers)
    }
    func dragged(_ from: CGPoint, _ to: CGPoint, _ modifiers: ToolModifiers = []) {
        down(from.x, from.y, modifiers)
        drag(to.x, to.y, modifiers)
        up(to.x, to.y, modifiers)
    }
    @discardableResult func key(_ key: ToolKey, _ modifiers: ToolModifiers = []) -> Bool { tool.keyDown(key, modifiers: modifiers, session) }

    func alpha(_ x: Int, _ y: Int) -> Float { raster?.pixel(atDocument: IntPoint(x: x, y: y)).w ?? -1 }

    /// The document the tool draws over, and nothing else, is in the window, committed and in history.
    func checkSettled(_ when: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!tool.hasPendingState, "\(when)", sourceLocation: sourceLocation)
        let live = DocPrint(session.document)
        #expect(live == DocPrint(session.committedDocument), "\(when): uncommitted edits", sourceLocation: sourceLocation)
        #expect(live.ignoringActive == DocPrint(session.history.current.document).ignoringActive, "\(when): not the history state",
                sourceLocation: sourceLocation)
    }

    /// The layer's pixels are what its geometry draws.
    func checkPixels(_ when: String = "", sourceLocation: SourceLocation = #_sourceLocation) throws {
        let shape = try #require(shape, sourceLocation: sourceLocation), drawn = try #require(raster, sourceLocation: sourceLocation)
        let fresh = ShapeRenderer.render(shape, colorSpace: session.document.colorSpace, format: session.document.pixelFormat)
        let area = IntRect(x: -60, y: -60, width: 300, height: 300)
        #expect(drawn.read(documentRect: area).data == fresh.read(documentRect: area).data, "\(when)", sourceLocation: sourceLocation)
        #expect(drawn.surface.format == fresh.surface.format, "\(when)", sourceLocation: sourceLocation)
    }
}

/// The Pen, Freeform Pen and Curvature Pen with Shape chosen.
@MainActor @Suite(.serialized) struct PenShapeTests {
    @Test func penDrawsOneShapeInPlaceAndEachAnchorIsAStep() throws {
        let f = try PenShapeFixture(shapes: true), s = f.session
        s.setActiveTool(.pen)
        f.click(10, 10)
        #expect(f.names == ["Base", "Shape 1"])
        #expect(f.outline?.first?.anchors.map(\.point) == [CGPoint(x: 10, y: 10)])
        #expect(f.raster?.surface.tiles.isEmpty == true)
        #expect(f.step == 1 && s.document.workPath == nil)
        let layer = try #require(f.active?.id)
        f.move(40, 30)
        #expect(f.tool.overlay(s).contains { if case .pathGeometry(let path, _) = $0 { path.subpaths.count == 1 } else { false } })
        #expect(f.tool.overlay(s).contains { if case .pathPreview = $0 { true } else { false } })
        f.click(80, 10)
        f.dragged(CGPoint(x: 80, y: 70), CGPoint(x: 60, y: 80))
        #expect(f.step == 3)
        #expect(f.outline?.first?.anchors[2] == PathAnchor(CGPoint(x: 80, y: 70), in: CGPoint(x: 100, y: 60),
                                                           out: CGPoint(x: 60, y: 80), kind: .smooth))
        #expect(f.alpha(60, 25) == 1 && f.outline?.first?.isClosed == false)
        f.move(10, 10)
        #expect(f.tool.cursor(s) == .penClose)
        f.click(10, 10)
        #expect(f.step == 4 && f.outline?.count == 1 && f.outline?[0].isClosed == true && f.outline?[0].anchors.count == 3)
        #expect(f.active?.id == layer && f.names == ["Base", "Shape 1"])
        #expect(f.shape?.fill == RGBA(r: 1, g: 0, b: 0) && f.shape?.stroke == nil)
        try f.checkPixels()
        f.checkSettled()

        let closed = f.outline
        for (count, isClosed) in [(3, false), (2, false), (1, false)] {
            s.undo()
            #expect(f.outline?.first?.anchors.count == count && f.outline?.first?.isClosed == isClosed)
            f.checkSettled("after undoing to \(count)")
        }
        s.undo()
        #expect(f.names == ["Base"] && f.active?.name == "Base" && f.step == 0)
        for _ in 0..<4 { s.redo() }
        #expect(f.outline == closed && f.active?.id == layer)
        #expect(s.history.current.name == "Pen")
    }

    @Test func drawingGoesOnAfterUndoAndRedo() throws {
        let f = try PenShapeFixture(shapes: true), s = f.session
        s.setActiveTool(.pen)
        for x in [10, 40, 70] { f.click(CGFloat(x), 20) }
        s.undo()
        s.undo()
        f.move(30, 60)
        f.click(30, 60)
        #expect(f.names == ["Base", "Shape 1"])
        #expect(f.outline?.first?.anchors.map(\.point) == [CGPoint(x: 10, y: 20), CGPoint(x: 30, y: 60)])
        s.undo()
        s.undo()
        f.move(90, 90)
        #expect(f.names == ["Base"])
        s.redo()
        f.click(80, 80)
        #expect(f.names == ["Base", "Shape 1"] && f.outline?.first?.anchors.count == 2)
        f.click(80, 20)
        f.click(10, 20)
        #expect(f.outline?.first?.isClosed == true)
        s.undo()
        f.move(50, 90)
        f.click(50, 90)
        #expect(f.outline?.count == 1 && f.outline?[0].anchors.count == 4 && f.names == ["Base", "Shape 1"], "undoing the close reopens the contour")
        f.checkSettled()
    }

    @Test(arguments: [ToolKey.return, .escape])
    func returnAndEscapeEndAContourAndTheNextMakesItsOwnLayer(key: ToolKey) throws {
        let f = try PenShapeFixture(shapes: true), s = f.session
        s.setActiveTool(.pen)
        f.click(10, 10)
        f.click(50, 10)
        f.click(50, 40)
        let first = f.outline, id = try #require(f.active?.id)
        #expect(f.key(key))
        #expect(f.outline == first && f.step == 3)
        #expect(!f.key(key), "nothing is left to end")
        f.click(70, 60)
        f.click(100, 60)
        f.click(100, 90)
        #expect(f.names == ["Base", "Shape 1", "Shape 2"])
        #expect(PenShapeFixture.outline(s.document.layer(id)) == first)
        #expect(f.outline?.count == 1 && f.outline?[0].anchors.count == 3)
        f.click(70, 60)
        f.click(20, 80)
        #expect(f.names == ["Base", "Shape 1", "Shape 2", "Shape 3"], "a contour after a closed one starts a layer too")
        f.checkSettled()
    }

    /// Every way to stop after one anchor. Drawing that never drew anything leaves the document it began with.
    enum Ending: CaseIterable {
        case `return`, escape, delete, switchTool, pathMode, newLayer, selectLayer, save, opacity, deleteLayer, otherPen
    }

    @Test(arguments: Ending.allCases)
    func oneAnchorLeavesNoLayer(ending: Ending) throws {
        let f = try PenShapeFixture(shapes: true), s = f.session
        s.perform("Other") { $0.insert(Layer.pixels("Other", format: .rgba8), above: $0.activeLayerID) }
        let other = try #require(s.document.layers.last?.id), base = try #require(s.document.layers.first?.id)
        s.markSavedAtCurrentState()
        s.setActiveTool(.pen)
        let before = DocPrint(s.document)
        f.click(20, 20)
        #expect(f.names == ["Base", "Shape 1", "Other"] && s.isDirty)
        let shape = try #require(f.active?.id)
        var expected = ["Base", "Other"], steps = 1
        switch ending {
        case .return: #expect(f.key(.return))
        case .escape: #expect(f.key(.escape))
        case .delete: #expect(f.key(.delete))
        case .switchTool: s.setActiveTool(.hand)
        case .otherPen: s.setActiveTool(.curvaturePen)
        case .pathMode: s.options.vector = VectorOptions(); f.move(60, 60)
        case .save: s.endPendingToolEdits()
        case .selectLayer: s.selectLayer(other); #expect(f.active?.id == other)
        case .newLayer: s.newLayer(); expected = ["Base", "Layer 1", "Other"]; steps = 2
        case .opacity: s.setOpacity(base, 0.5, commit: true); steps = 2
        case .deleteLayer: s.deleteLayers([shape])
        }
        #expect(f.names == expected)
        #expect(f.step == steps)
        if steps == 1 {
            #expect(!s.isDirty)
            if ending != .selectLayer { #expect(DocPrint(s.document) == before) }
        }
        f.checkSettled("\(ending)")
        #expect(f.tool.overlay(s).isEmpty)
    }

    /// Undo can leave one anchor with another tool active. Commands clear it, and Redo still has it.
    @Test func undoingToOneAnchorLaterLeavesNothingBehindEither() throws {
        let f = try PenShapeFixture(shapes: true), s = f.session
        s.setActiveTool(.pen)
        f.click(20, 20)
        f.click(60, 20)
        s.setActiveTool(.rectangularMarquee)
        s.undo()
        #expect(f.names == ["Base", "Shape 1"])
        s.endPendingToolEdits()
        #expect(f.names == ["Base"])
        s.redo()
        s.redo()
        #expect(f.outline?.first?.anchors.count == 2)
        s.undo()
        s.setActiveTool(.hand)
        s.selectAll()
        #expect(f.names == ["Base"] && s.document.selection != nil)
        f.checkSettled()
    }

    /// Nor does a press on the canvas, which goes to a tool without a command in between.
    @Test(arguments: [ToolID.brush, .rectangle, .pen])
    func aPressAfterUndoingToOneAnchorStartsWithoutIt(tool: ToolID) async throws {
        _ = NSApplication.shared
        let f = try PenShapeFixture(shapes: true), s = f.session
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let canvas = CanvasNSView(session: s)
        window.contentView = canvas
        canvas.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        canvas.layout()
        defer { window.close() }
        s.setViewport(Viewport(zoom: 2, center: CGPoint(x: 60, y: 50)), animated: false)
        func send(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws {
            let point = canvas.convert(s.viewport.documentToView(CGPoint(x: x, y: y), viewSize: canvas.bounds.size), to: nil)
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseDragged: canvas.mouseDragged(with: event)
            default: canvas.mouseUp(with: event)
            }
        }
        s.options.paint.brush.diameter = 12
        s.setActiveTool(.pen)
        f.click(20, 20)
        f.click(60, 20)
        s.setActiveTool(tool)
        s.undo()
        #expect(f.names == ["Base", "Shape 1"] && f.outline?.first?.anchors.count == 1)
        try send(.leftMouseDown, 40, 50)
        try send(.leftMouseDragged, 80, 80)
        try send(.leftMouseUp, 80, 80)
        await s.waitForPendingToolEdits()
        switch tool {
        case .brush:
            #expect(f.names == ["Base"])
            #expect(s.document.layers[0].raster?.pixel(atDocument: IntPoint(x: 60, y: 65)).w == 1, "the stroke lands on the layer below")
        case .rectangle:
            #expect(f.names.count == 2 && f.outline == nil, "only the new rectangle")
        default:
            // The Pen is still drawing it.
            #expect(f.names == ["Base", "Shape 1"] && f.outline?.first?.anchors.count == 2)
        }
        f.checkSettled("\(tool)")
    }

    @Test func curvatureAndFreeformPensDrawShapes() throws {
        let f = try PenShapeFixture(shapes: true), s = f.session
        s.setActiveTool(.curvaturePen)
        f.click(20, 50)
        f.click(50, 15)
        f.click(80, 50)
        #expect(f.names == ["Base", "Shape 1"] && f.step == 3)
        #expect(f.outline?.first?.anchors[1].kind == .smooth)
        f.dragged(CGPoint(x: 50, y: 15), CGPoint(x: 52, y: 20))
        #expect(f.outline?.first?.anchors[1].point == CGPoint(x: 52, y: 20) && f.step == 4)
        f.click(52, 20, count: 2)
        #expect(f.outline?.first?.anchors[1] == PathAnchor(CGPoint(x: 52, y: 20)))
        f.click(20, 50)
        #expect(f.outline?.first?.isClosed == true && f.names == ["Base", "Shape 1"])
        try f.checkPixels()

        s.setActiveTool(.freeformPen)
        for n in 1...2 {
            f.down(30, 60)
            for i in 1...40 {
                let angle = Double(i) / 40 * 2 * .pi
                f.drag(30 + 15 * (1 - cos(angle)), 60 + 15 * sin(angle))
            }
            #expect(f.names.count == 1 + n, "the trace adds its layer on release")
            f.up(30, 60)
            #expect(f.names.count == 2 + n)
            #expect(f.outline?.count == 1 && f.outline?[0].isClosed == true)
            #expect(f.alpha(45, 60) == 1 && f.alpha(62, 47) == 0)
        }
        #expect(s.document.workPath == nil)
        let steps = f.step
        f.click(5, 5)
        #expect(f.step == steps && f.names.count == 4, "a click draws no trace")
        f.checkSettled()
    }

    @Test func styleComesFromTheShapeOptions() throws {
        for format in [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f] {
            let f = try PenShapeFixture(shapes: true, format: format), s = f.session
            s.options.vector.fillColor = RGBA(r: 0, g: 0, b: 1)
            s.options.vector.strokeEnabled = true
            s.options.vector.strokeColor = .white
            s.options.vector.strokeWidth = 6
            s.options.vector.strokeAlignment = .inside
            s.setActiveTool(.pen)
            for (x, y) in [(20, 20), (80, 20), (80, 80), (20, 80), (20, 20)] { f.click(CGFloat(x), CGFloat(y)) }
            let shape = try #require(f.shape)
            #expect(shape.fill == RGBA(r: 0, g: 0, b: 1) && shape.stroke == .white && shape.strokeWidth == 6 && shape.strokeAlignment == .inside)
            #expect(f.alpha(18, 50) == 0 && f.raster?.pixel(atDocument: IntPoint(x: 23, y: 50)).x == 1)
            #expect(f.raster?.pixel(atDocument: IntPoint(x: 50, y: 50)).x == 0)
            try f.checkPixels("\(format)")
            #expect(f.raster?.surface.format == format)
        }
        let f = try PenShapeFixture(shapes: true)
        f.session.options.vector.fillEnabled = false
        f.session.setActiveTool(.pen)
        f.click(20, 20)
        #expect(f.session.statusMessage == "Choose a visible fill or stroke that draws on this path.")
        #expect(f.step == 0 && f.names == ["Base"])
    }

    @Test(arguments: [ColorMode.grayscale, .lab])
    func otherModesDrawShapes(mode: ColorMode) async throws {
        let f = try PenShapeFixture(shapes: true), s = f.session
        s.convertMode(to: mode, depth: .sixteen)
        try await waitForDocumentConversion(s)
        s.setActiveTool(.pen)
        let start = f.step
        for (x, y) in [(20, 20), (80, 20), (80, 80), (20, 20)] { f.click(CGFloat(x), CGFloat(y)) }
        #expect(f.step == start + 4 && f.outline?.first?.isClosed == true && f.alpha(70, 40) == 1)
        try f.checkPixels()
        s.setActiveTool(.directSelection)
        f.dragged(CGPoint(x: 80, y: 80), CGPoint(x: 90, y: 90))
        #expect(f.outline?.first?.anchors[2].point == CGPoint(x: 90, y: 90))
        try f.checkPixels()
        f.checkSettled()
    }

    @Test func shapesTakeOverFromADocumentPathInOneStep() throws {
        let f = try PenShapeFixture(shapes: true), s = f.session
        let path = VectorPath(name: "Work Path", subpaths: [Subpath(anchors: [PathAnchor(CGPoint(x: 5, y: 90)), PathAnchor(CGPoint(x: 40, y: 90))])])
        s.perform("Path") { $0.editPath(path) }
        s.setActiveTool(.pen)
        f.click(5, 90)
        #expect(s.document.workPath?.subpaths.first?.anchors.count == 1, "the Pen still edits the path it touches")
        s.undo()
        f.click(60, 20)
        #expect(s.document.activePathID == nil && s.document.workPath == path && f.names == ["Base", "Shape 1"])
        f.click(90, 20)
        #expect(f.outline?.first?.anchors.count == 2)
        s.undo()
        s.undo()
        #expect(s.document.activePath == path && f.names == ["Base"])
    }

    @Test func switchingBetweenPathAndShapeEndsTheContour() throws {
        let f = try PenShapeFixture(shapes: true), s = f.session, shapes = s.options.vector
        s.setActiveTool(.pen)
        f.click(10, 10)
        f.click(50, 10)
        s.options.vector = VectorOptions()
        f.click(70, 40)
        f.click(90, 40)
        let shape = try #require(f.active?.id)
        #expect(f.outline?.first?.anchors.count == 2 && s.document.workPath?.subpaths.first?.anchors.count == 2)
        s.options.vector = shapes
        f.click(70, 80)
        #expect(f.names == ["Base", "Shape 1", "Shape 2"])
        #expect(PenShapeFixture.outline(s.document.layer(shape))?.first?.anchors.count == 2)
        #expect(s.document.workPath?.subpaths.count == 1 && s.document.activePathID == nil)
        #expect(f.key(.escape))
        #expect(f.names == ["Base", "Shape 1"] && s.document.activePathID != nil, "the step that began the shape is taken back whole")
        f.checkSettled()
    }

    @Test func changingLayersAndFreeTransformMidContour() throws {
        let f = try PenShapeFixture(shapes: true), s = f.session, base = try #require(f.active?.id)
        s.setActiveTool(.pen)
        f.click(10, 10)
        f.click(50, 10)
        let first = f.outline, id = try #require(f.active?.id)
        s.selectLayer(base)
        f.move(80, 60)
        f.click(80, 60)
        #expect(f.names == ["Base", "Shape 2", "Shape 1"] && PenShapeFixture.outline(s.document.layer(id)) == first)
        f.click(100, 60)
        f.click(100, 70)

        let other = try #require(f.active?.id)
        SelectionTools.applyLayerTransform(TransformRepeat(geometry: .affine(CGAffineTransform(translationX: 0, y: 20)), interpolation: .bicubic),
                                           named: "Free Transform", in: s)
        f.move(90, 95)
        f.click(90, 95)
        #expect(f.active?.id == other && f.names.count == 3)
        let points = f.shape.flatMap { shape in f.outline?.first?.anchors.map { $0.point.applying(shape.transform) } }
        #expect(points == [CGPoint(x: 80, y: 80), CGPoint(x: 100, y: 80), CGPoint(x: 100, y: 90), CGPoint(x: 90, y: 95)],
                "a moved contour goes on where it shows")
        try f.checkPixels()

        // Free Transform's box belongs to the Move tool, so opening it ends the contour.
        let drawn = f.active.map(LayerPrint.init)
        SelectionTools.beginFreeTransform(s)
        #expect(s.activeToolID == .move && s.activeTool.hasPendingState)
        s.setActiveTool(.pen)
        #expect(f.active.map(LayerPrint.init) == drawn)
        f.click(20, 80)
        #expect(f.names.count == 4)
        f.key(.escape)
        SelectionTools.beginFreeTransform(s)
        s.undo()
        s.setActiveTool(.pen)
        f.checkSettled()
    }

    @Test func hiddenGroupsRefuseAndOtherLayersLocksDoNot() throws {
        var document = ChromaCore.Document(size: PenShapeFixture.size, background: .clear)
        var child = Layer.pixels("Child", format: .rgba8)
        child.locks = .all
        child.isVisible = false
        let group = Layer(name: "Group", content: .group(GroupContent(children: [child])))
        document.layers.append(group)
        document.setActiveLayer(child.id)
        let f = try PenShapeFixture(document, shapes: true), s = f.session
        s.setActiveTool(.pen)
        f.click(20, 20)
        f.click(60, 20)
        #expect(s.document.layer(group.id)?.children?.map(\.name) == ["Child", "Shape 1"])
        s.undo()
        s.undo()
        s.setVisibility(group.id, false)
        let step = f.step
        f.click(20, 20)
        #expect(s.statusMessage == "The layer is hidden." && f.step == step && !f.tool.hasPendingState)
    }

    @Test func nativeInksRefuseAtTheControlAndTheTool() async throws {
        let ink = ChromaCore.Document(size: PenShapeFixture.size, inkFormat: .cmyk8, profile: try .generic(), background: .paper(.cmyk8))
        let f = try PenShapeFixture(ink, shapes: true), s = f.session
        s.setActiveTool(.pen)
        f.click(20, 20)
        #expect(s.document.workPath?.subpaths.count == 1, "a CMYK document starts with Path")
        let panel = HostedPanel(OptionsBar().environment(s).environment(s.app), size: CGSize(width: 900, height: 40))
        defer { panel.close() }
        try #require(await eventually(step: { panel.settle() }) { panel.button("Shape")?.help == "Shape layers are unavailable in native CMYK." })
        #expect(panel.button("Shape")?.isEnabled == false && panel.button("Path")?.isEnabled == true)

        f.key(.escape)
        s.options.vector = try s.options.vector.drawingPenShapes()
        let before = DocPrint(s.document), step = f.step
        for tool in [ToolID.pen, .curvaturePen, .freeformPen] {
            s.setActiveTool(tool)
            s.showMessage("")
            f.dragged(CGPoint(x: 50, y: 50), CGPoint(x: 70, y: 70))
            #expect(s.statusMessage == "Shape layers are unavailable in native CMYK.")
        }
        #expect(DocPrint(s.document) == before && f.step == step)
    }

    // MARK: Options

    @Test(arguments: [ColorScheme.light, .dark])
    func theBarChoosesPathOrShapeAndShowsTheShapeStyle(scheme: ColorScheme) async throws {
        let f = try PenShapeFixture(shapes: false), s = f.session
        let labels = ["Fill", "Fill color", "Stroke", "Stroke color", "Width"]
        for tool in [ToolID.pen, .curvaturePen, .freeformPen] {
            s.setActiveTool(tool)
            let panel = HostedPanel(OptionsBar().environment(s).environment(s.app).environment(\.colorScheme, scheme),
                                    size: CGSize(width: 1100, height: 40))
            defer { panel.close() }
            func has(_ label: String) -> Bool { panel.elements.contains { $0.label == label } }
            try #require(await eventually(step: { panel.settle() }) { panel.button("Shape")?.isEnabled == true })
            #expect(panel.button("Path")?.help == "Draw an editable document path")
            #expect(panel.button("Shape")?.help == "Draw shape layers. Each new contour makes its own layer.")
            #expect(has("Make shape") && !has("Width"))
            #expect(panel.press("Shape"))
            #expect(await eventually(step: { panel.settle() }) { labels.allSatisfy(has) })
            #expect(!has("Make shape"))
            #expect(panel.field("Width")?.isEnabled == false)
            s.options.vector.strokeEnabled = true
            #expect(await eventually(step: { panel.settle() }) { panel.field("Width")?.isEnabled == true })
            s.options.vector.strokeEnabled = false
            let shapes = try VectorOptions().drawingPenShapes()
            #expect(s.options.vector == shapes)
            #expect(panel.press("Path"))
            #expect(await eventually(step: { panel.settle() }) { has("Make shape") && !has("Width") })
            #expect(s.options.vector == VectorOptions())
        }
    }

    @Test func pressingPathEndsAShapeWithOneAnchor() async throws {
        let f = try PenShapeFixture(shapes: true), s = f.session
        s.setActiveTool(.pen)
        f.click(20, 20)
        let panel = HostedPanel(OptionsBar().environment(s).environment(s.app), size: CGSize(width: 1100, height: 40))
        defer { panel.close() }
        try #require(await eventually(step: { panel.settle() }) { panel.button("Path") != nil })
        #expect(panel.press("Path"))
        #expect(f.names == ["Base"] && f.step == 0)
    }

    @Test func optionsSavedBeforeTheChoiceDrawPaths() throws {
        var saved = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(VectorOptions())) as? [String: Any])
        #expect(saved.removeValue(forKey: "penOutput") as? String == "path")
        saved["strokeWidth"] = 12
        var expected = VectorOptions()
        expected.strokeWidth = 12
        let old = try JSONDecoder().decode(VectorOptions.self, from: JSONSerialization.data(withJSONObject: saved))
        #expect(old == expected)
        saved["penOutput"] = "ribbon"
        #expect(try JSONDecoder().decode(VectorOptions.self, from: JSONSerialization.data(withJSONObject: saved)) == expected)
        let shapes = try VectorOptions().drawingPenShapes()
        #expect(shapes != VectorOptions())
    }
}
