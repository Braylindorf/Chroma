import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

@MainActor
@Suite(.serialized) struct CanvasAidWorkflowTests {
    private typealias Document = ChromaCore.Document

    private func session(_ document: Document = Document(size: .init(width: 400, height: 300))) -> EditorSession {
        let defaults = TestDefaults.make("canvas-aids")
        return EditorSession(document: document, name: "Canvas aids", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
    }

    private func gridOnly(_ s: EditorSession, spacing: Double = 20, subdivisions: Int = 2) {
        var settings = SnapSettings(toGuides: false, toLayers: false, toDocumentBounds: false)
        settings.toGrid = true
        s.snapPreferences.settings = settings
        s.canvasPreferences.grid.spacing = spacing
        s.canvasPreferences.grid.subdivisions = subdivisions
        s.showGrid = true
    }

    private func drag(_ s: EditorSession, tool id: ToolID, from: CGPoint, to: CGPoint, modifiers: ToolModifiers = []) {
        s.selectTool(id)
        let tool = s.activeTool
        tool.mouseDown(ToolEvent(location: from, modifiers: modifiers), s)
        let end = ToolEvent(location: to, modifiers: modifiers)
        tool.mouseDragged(end, s)
        tool.mouseUp(end, s)
    }

    private func shapeRect(_ s: EditorSession) -> CGRect? {
        guard case .shape(let shape, _)? = s.document.activeLayer?.content else { return nil }
        return shape.rect
    }

    @Test(arguments: [1.0, 2.0])
    func moveMarqueeCropAndShapeLandOnGridSubdivisions(zoom: Double) {
        let move = session(), marquee = session(), crop = session(), shape = session()
        for s in [move, marquee, crop, shape] {
            gridOnly(s, spacing: 60, subdivisions: 3)
            s.viewport.zoom = zoom
        }
        let layer = Layer.pixels("Moving", buffer: PixelBuffer(width: 20, height: 20, fill: .black), at: .init(x: 20, y: 20))
        move.addLayer(layer, name: "Box")
        drag(move, tool: .move, from: CGPoint(x: 30, y: 30), to: CGPoint(x: 108, y: 30))
        #expect(move.document.layer(layer.id)?.raster?.contentBounds()?.minX == 100)

        let origin = CGPoint(x: 40, y: 40), end = CGPoint(x: 98, y: 78)
        drag(marquee, tool: .rectangularMarquee, from: origin, to: end)
        #expect(marquee.document.selection?.bounds == IntRect(x: 40, y: 40, width: 60, height: 40))
        drag(shape, tool: .rectangle, from: origin, to: end)
        #expect(shapeRect(shape) == CGRect(x: 40, y: 40, width: 60, height: 40))

        crop.options.selection.deleteCroppedPixels = false
        drag(crop, tool: .crop, from: CGPoint(x: 400, y: 150), to: CGPoint(x: 98, y: 150))
        crop.activeTool.commitPending(crop)
        #expect(crop.document.size.width == 100)
    }

    @Test func fineGridOnALargeCanvasHonorsAspectRatioAndVisibility() {
        var doc = Document(size: .init(width: 30_000, height: 240), background: nil)
        doc.pixelAspectRatio = .init(name: "Wide", ratio: 2)
        let s = session(doc)
        gridOnly(s, spacing: 4, subdivisions: 2)
        s.viewport.zoom = 2
        #expect(s.makeSnapper()?.xs.isEmpty == true && s.makeSnapper()?.ys.isEmpty == true)
        let point = CGPoint(x: 23_999.2, y: 51.2)
        let anchor = CGPoint(x: 23_980, y: 40)
        drag(s, tool: .rectangle, from: anchor, to: point)
        #expect(shapeRect(s) == CGRect(x: 23_980, y: 40, width: 20, height: 12))
        s.undo()
        drag(s, tool: .rectangle, from: anchor, to: point, modifiers: .control)
        #expect(shapeRect(s)?.maxX == 23_999)
        s.undo()
        s.showGrid = false
        drag(s, tool: .rectangle, from: anchor, to: point)
        #expect(shapeRect(s)?.maxX == 23_999)
        s.undo()
        s.showGrid = true
        s.showExtras = false
        drag(s, tool: .rectangle, from: anchor, to: point)
        #expect(shapeRect(s)?.maxX == 23_999)
    }

    @Test func realTargetWinsTiesAndGridHasNoFeedback() throws {
        let s = session()
        gridOnly(s, spacing: 20, subdivisions: 1)
        s.addGuide(.vertical, at: 104)
        s.snapPreferences.settings.toGuides = true
        let snap = try #require(s.makeSnapper())
        #expect(snap.snap(CGPoint(x: 102, y: 81), zoom: 1) == CGPoint(x: 104, y: 80))
        let point = snap.snap(CGPoint(x: 101, y: 81), zoom: 1)
        #expect(point == CGPoint(x: 100, y: 80))
        #expect(snap.feedback(forPoint: point).isEmpty)
        s.showGrid = false
        s.showExtras = false
        #expect(s.makeSnapper() == nil)
    }

    @Test func gridGeometryUsesEachAxisAndSkipsUndrawnSubdivisions() throws {
        var doc = Document(size: .init(width: 400, height: 300))
        doc.pixelAspectRatio = .init(name: "Wide", ratio: 2)
        let s = session(doc)
        gridOnly(s, spacing: 4, subdivisions: 4)
        s.canvasPreferences.grid.spacingUnit = .percent
        s.viewport.zoom = 1
        // Main intervals are 16 × 12 px. Subdivisions are spaced 8 × 3 pt on screen.
        let snap = try #require(s.makeSnapper())
        #expect(snap.snap(CGPoint(x: 41, y: 39), zoom: 1) == CGPoint(x: 40, y: 36))
        s.canvasPreferences.grid.subdivisions = 1
        let major = try #require(s.makeSnapper())
        #expect(major.snap(CGPoint(x: 44, y: 44), zoom: 1) == CGPoint(x: 44, y: 48))
    }

    @Test func movingAGuideUsesTheGridAndCanBypassIt() throws {
        _ = NSApplication.shared
        let s = session()
        gridOnly(s)
        s.selectTool(.move)
        s.addGuide(.vertical, at: 50)
        let canvas = CanvasNSView(session: s)
        let window = NSWindow(contentRect: CGRect(x: -6000, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        defer { window.close() }
        s.setViewport(Viewport(zoom: 1, center: CGPoint(x: 200, y: 150)), animated: false)
        func mouse(_ type: NSEvent.EventType, x: Double, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            let p = s.viewport.documentToView(CGPoint(x: x, y: 75), viewSize: canvas.bounds.size)
            return try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(p, to: nil), modifierFlags: flags,
                                                  timestamp: 1, windowNumber: window.windowNumber, context: nil,
                                                  eventNumber: 1, clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try mouse(.leftMouseDown, x: 50))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, x: 82))
        #expect(s.document.guides.first?.position == 80)
        canvas.mouseUp(with: try mouse(.leftMouseUp, x: 82, flags: .control))
        #expect(s.document.guides.first?.position == 82)
        s.undo()
        #expect(s.document.guides.first?.position == 50)
    }

    @Test func preferencesAndExtrasPreserveCanvasState() async throws {
        _ = NSApplication.shared
        let defaults = TestDefaults.make("mark-prefs")
        let prefs = CanvasMarkPreferences(defaults: defaults)
        #expect(prefs.showsSlices && prefs.showsColorSamplers && prefs.showsArtboardOutlines)
        prefs.showsSlices = false
        prefs.showsColorSamplers = false
        prefs.showsArtboardOutlines = false
        let restored = CanvasMarkPreferences(defaults: defaults)
        #expect(!restored.showsSlices && !restored.showsColorSamplers && !restored.showsArtboardOutlines)

        var doc = Document(size: .init(width: 400, height: 300))
        doc.layers.append(.artboard("Board", .init(rect: .init(x: 30, y: 30, width: 120, height: 90))))
        doc.slices = [Slice(rect: .init(x: 20, y: 20, width: 15, height: 15))]
        doc.colorSamplers = [ColorSampler(at: CGPoint(x: 20.5, y: 15.5))]
        doc.guides = [Guide(orientation: .vertical, position: 50)]
        doc.selection = Selection(rect: IntRect(x: 10, y: 10, width: 20, height: 20), canvas: doc.size)
        let path = VectorPath(name: "Work Path", subpaths: [.init(anchors: [
            PathAnchor(CGPoint(x: 10, y: 10)), PathAnchor(CGPoint(x: 30, y: 20))
        ])])
        doc.workPath = path
        doc.activePathID = path.id
        let s = session(doc)
        s.selectTool(.move)
        s.showRulers = true
        s.showGrid = true
        s.showPixelGrid = true
        s.canvasMarkPreferences.showsSlices = false
        let container = CanvasContainerView(session: s)
        container.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        container.layout()
        let canvas = container.canvas

        func content() -> CanvasOverlayView.Content {
            canvas.refreshOverlay()
            return canvas.overlay.content
        }
        let before = content()
        #expect(before.items.contains { if case .pathGeometry = $0 { true } else { false } })
        #expect(before.slices.isEmpty && before.samplers == doc.colorSamplers && before.artboards.count == 1)
        #expect(before.guides == doc.guides && !container.grid.isHidden && canvas.renderer.selection != nil)
        s.showExtras = false
        await Task.yield()
        let hidden = content()
        #expect(!hidden.items.contains { if case .pathGeometry = $0 { true } else { false } })
        #expect(hidden.hoverBounds == nil && hidden.snap == nil)
        #expect(hidden.guides.isEmpty && hidden.slices.isEmpty && hidden.samplers.isEmpty && hidden.artboards.isEmpty)
        #expect(await eventually { container.grid.isHidden && canvas.renderer.selection == nil })
        #expect(s.showRulers && s.showPixelGrid && s.showGrid && s.showGuides && canvas.renderer.showsPixelGrid)
        #expect(s.document.selection == doc.selection && s.document.colorSamplers == doc.colorSamplers && s.document.slices == doc.slices)
        #expect(!s.canvasMarkPreferences.showsSlices && s.canvasMarkPreferences.showsColorSamplers && s.canvasMarkPreferences.showsArtboardOutlines)
        #expect(session(doc).showExtras, "another window starts with Extras on")

        for id in [ToolID.slice, .sliceSelect, .colorSampler, .artboard, .crop] {
            s.selectTool(id)
            let overlay = content()
            #expect(!overlay.slices.isEmpty == (id == .slice || id == .sliceSelect))
            #expect(!overlay.samplers.isEmpty == (id == .colorSampler))
            #expect(!overlay.artboards.isEmpty == (id == .artboard))
            if id == .crop {
                #expect(overlay.items.contains { if case .handles = $0 { true } else { false } })
            }
        }
        s.selectTool(.move)
        s.showExtras = true
        #expect(await eventually { !container.grid.isHidden && canvas.renderer.selection != nil })
        #expect(content().drawsSame(as: before))
        s.showExtras = false
        s.showGuides = true
        #expect(s.showExtras)
        s.showExtras = false
        s.showGrid = true
        #expect(s.showExtras)
    }

    @Test(arguments: LengthUnit.allCases)
    func guidePositionsConvertEveryRulerUnitOnBothAxes(unit: LengthUnit) throws {
        let s = session(Document(size: .init(width: 600, height: 300), resolution: 240))
        let expected: (x: Double, y: Double) = switch unit {
        case .pixels: (1.5, 1.5)
        case .percent: (9, 4.5)
        case .inches: (360, 360)
        case .centimeters: (360 / 2.54, 360 / 2.54)
        case .millimeters: (360 / 25.4, 360 / 25.4)
        case .points: (5, 5)
        case .picas: (60, 60)
        }
        for orientation in [Guide.Orientation.vertical, .horizontal] {
            let target = orientation == .vertical ? expected.x : expected.y
            let position = try #require(GuidePosition.pixels("1.5", orientation: orientation, unit: unit,
                                                             size: s.document.size, resolution: s.document.resolution))
            s.showGuides = false
            s.showExtras = false
            let index = s.history.currentIndex
            s.addGuide(orientation, at: position)
            #expect(s.showGuides && s.showExtras)
            #expect(s.history.currentIndex == index + 1 && s.history.current.name == "New Guide")
            #expect(abs((s.document.guides.last?.position ?? 0) - target) < 1e-9)
            s.undo()
            #expect(s.document.guides.isEmpty)
            s.redo()
            #expect(s.document.guides.last?.orientation == orientation)
            s.undo()
        }
    }

    @Test(arguments: [false, true])
    func newGuideDialogValidatesInputAndCommitsExactPosition(dark: Bool) throws {
        let s = session()
        s.canvasPreferences.rulerUnit = .percent
        s.activeDialog = .newGuide
        let sheet = HostedPanel(DialogHost(request: .newGuide).environment(s).environment(s.app), size: CGSize(width: 340, height: 220))
        defer { sheet.close() }
        sheet.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let foundPosition = sheet.wait { sheet.field("Position") != nil }
        try #require(foundPosition, "\(sheet.elements.map { [$0.label, $0.role.rawValue, $0.help] })")
        let typedInvalid = sheet.type("4 junk", into: "Position")
        try #require(typedInvalid)
        let rejectsInvalid = sheet.wait { sheet.button("OK")?.isEnabled == false }
        try #require(rejectsInvalid)
        #expect(sheet.button("OK")?.help == "Enter a valid position.")
        #expect(s.document.guides.isEmpty)
        let typedValid = sheet.type("−5.25", into: "Position")
        try #require(typedValid)
        let acceptsValid = sheet.wait { sheet.button("OK")?.isEnabled == true }
        try #require(acceptsValid)
        let submitted = sheet.press("OK")
        try #require(submitted)
        #expect(s.activeDialog == nil && s.history.currentIndex == 1)
        #expect(s.document.guides.first?.orientation == .horizontal)
        #expect(s.document.guides.first?.position == -15.75)

        s.guidesLocked = true
        s.activeDialog = .newGuide
        #expect(s.activeDialog == nil && s.statusMessage == "Guides are locked.")
    }

    @Test func oldSnapPreferencesPickUpGridAndKeepExistingChoices() {
        let defaults = TestDefaults.make("snap-compatibility")
        defaults.set(Data(#"{"toGuides":false,"toLayers":false,"showsSmartGuides":false}"#.utf8), forKey: "chroma.snapSettings")
        let prefs = SnapPreferences(defaults: defaults)
        #expect(prefs.settings.toGrid)
        #expect(!prefs.settings.toGuides && !prefs.settings.toLayers && !prefs.settings.showsSmartGuides)
        prefs.settings.toGrid = false
        #expect(!SnapPreferences(defaults: defaults).settings.toGrid)
    }
}
