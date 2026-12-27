import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
import CoreGraphics
import Foundation
import Testing
@testable import ChromaUI

@MainActor @Suite(.serialized) struct PathWorkflowTests {
    private static let size = IntSize(width: 80, height: 72)

    private func session(path: VectorPath? = nil, format: PixelFormat = .rgba8) -> EditorSession {
        var document = Document(size: Self.size, pixelFormat: format, background: .clear)
        if let path { document.editPath(path) }
        let session = EditorSession(document: document, name: "Paths", app: AppModel())
        session.viewport = Viewport(zoom: 2, center: .zero)
        return session
    }

    private func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

    private func rectangle(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> Subpath {
        Subpath(anchors: [p(x, y), p(x + width, y), p(x + width, y + height), p(x, y + height)]
            .map { PathAnchor($0) }, isClosed: true)
    }

    private func click(_ point: CGPoint, in s: EditorSession, modifiers: ToolModifiers = [], count: Int = 1) {
        let event = ToolEvent(location: point, modifiers: modifiers, clickCount: count)
        s.activeTool.mouseDown(event, s)
        s.activeTool.mouseUp(event, s)
    }

    private func drag(_ a: CGPoint, _ b: CGPoint, in s: EditorSession, modifiers: ToolModifiers = []) {
        s.activeTool.mouseDown(ToolEvent(location: a, modifiers: modifiers), s)
        s.activeTool.mouseDragged(ToolEvent(location: b, modifiers: modifiers), s)
        s.activeTool.mouseUp(ToolEvent(location: b, modifiers: modifiers), s)
    }

    @Test func penClosureModifiersAndHistory() throws {
        let s = session()
        s.setActiveTool(.pen)
        click(p(8, 12), in: s)
        drag(p(34, 12), p(42, 12), in: s)
        click(p(54, 31), in: s, modifiers: .shift)
        s.activeTool.mouseMoved(ToolEvent(location: p(24, 40)), s)
        #expect(s.activeTool.overlay(s).contains { if case .pathPreview = $0 { true } else { false } })
        click(p(8, 12), in: s)
        let closed = try #require(s.document.workPath?.subpaths.first)
        #expect(closed.isClosed)
        #expect(closed.anchors[1] == PathAnchor(p(34, 12), in: p(26, 12), out: p(42, 12), kind: .smooth))
        #expect(abs((closed.anchors[2].point.x - 34) - (closed.anchors[2].point.y - 12)) < 0.000001)
        #expect(s.history.currentIndex == 4)
        s.undo()
        #expect(s.document.workPath?.subpaths.first?.isClosed == false)
        s.redo()
        #expect(s.document.workPath?.subpaths.first == closed)
        drag(p(34, 12), p(35, 16), in: s, modifiers: .command)
        #expect(s.document.workPath?.subpaths.first?.anchors[1].point == p(35, 16))
        drag(p(35, 16), p(50, 18), in: s, modifiers: .option)
        #expect(s.document.workPath?.subpaths.first?.anchors[1].kind == .corner)
        #expect(s.document.workPath?.subpaths.first?.anchors[1].inHandle == p(27, 16))
        #expect(s.activeTool.keyDown(.return, modifiers: [], s))
        #expect(s.document.activePathID == nil)
        #expect(s.document.workPath?.subpaths.first?.isClosed == true)
    }

    @Test(arguments: [ToolID.pen, .curvaturePen]) func drawingAPathGoesOnAfterUndoAndRedo(tool: ToolID) throws {
        let other = rectangle(50, 40, 10, 8)
        let s = session(path: VectorPath(name: "Work Path", subpaths: [other]))
        s.setActiveTool(tool)
        func points(_ i: Int = 1) -> [CGPoint]? {
            guard let subpaths = s.document.workPath?.subpaths, subpaths.indices.contains(i) else { return nil }
            return subpaths[i].anchors.map(\.point)
        }
        for point in [p(6, 6), p(20, 6), p(34, 10)] { click(point, in: s) }
        s.undo()
        s.undo()
        s.activeTool.mouseMoved(ToolEvent(location: p(16, 20)), s)
        #expect(s.activeTool.overlay(s).contains { if case .pathPreview = $0 { true } else { false } })
        click(p(16, 24), in: s)
        #expect(points() == [p(6, 6), p(16, 24)])
        // Undo takes the whole contour away. Redo brings it back, still open.
        s.undo()
        s.undo()
        #expect(s.document.workPath?.subpaths == [other])
        s.activeTool.mouseMoved(ToolEvent(location: p(30, 30)), s)
        s.redo()
        click(p(22, 20), in: s)
        click(p(34, 30), in: s)
        click(p(6, 6), in: s)
        #expect(s.document.workPath?.subpaths.count == 2 && s.document.workPath?.subpaths[1].isClosed == true)
        s.undo()
        click(p(8, 34), in: s)
        #expect(points() == [p(6, 6), p(22, 20), p(34, 30), p(8, 34)], "undoing the close reopens the contour")
        // With the contour undone, a click starts its own and leaves the closed one alone.
        for _ in 0..<4 { s.undo() }
        click(p(10, 10), in: s)
        #expect(s.document.workPath?.subpaths.first == other && points() == [p(10, 10)])
    }

    @Test func redoingACloseLeavesTheContourClosed() {
        let s = session()
        s.setActiveTool(.pen)
        for point in [p(6, 6), p(20, 6), p(34, 30), p(6, 6)] { click(point, in: s) }
        let closed = s.document.workPath?.subpaths
        for step in [s.undo, s.redo] {
            step()
            s.activeTool.mouseMoved(ToolEvent(location: p(16, 20)), s)
        }
        #expect(s.document.workPath?.subpaths == closed && closed?.first?.isClosed == true)
        click(p(8, 34), in: s)
        #expect(s.document.workPath?.subpaths.first == closed?.first)
        #expect(s.document.workPath?.subpaths.dropFirst().map(\.anchors.count) == [1], "a click starts another contour")
    }

    /// An ended contour stays ended, whatever Undo shows of it.
    @Test func undoDoesNotReopenAnEndedPath() throws {
        for end in [{ (s: EditorSession) in _ = s.activeTool.keyDown(.return, modifiers: [], s) },
                    { s in s.setActiveTool(.brush); s.setActiveTool(.pen) }] {
            let s = session()
            s.setActiveTool(.pen)
            for point in [p(6, 6), p(20, 6), p(34, 10)] { click(point, in: s) }
            end(s)
            s.undo()
            click(p(20, 30), in: s)
            #expect(s.document.workPath?.subpaths.map(\.anchors.count) == [2, 1])
        }
    }

    @Test func splitConvertAndDelete() throws {
        let a = PathAnchor(p(10, 30), out: p(20, 10)), b = PathAnchor(p(50, 30), in: p(40, 10))
        let path = VectorPath(name: "Work Path", subpaths: [Subpath(anchors: [a, b])])
        let s = session(path: path)
        s.setActiveTool(.addAnchorPoint)
        click(p(30, 15), in: s)
        let split = try #require(s.document.workPath?.subpaths[0].anchors)
        try #require(split.count == 3)
        #expect(split[0].outHandle == p(15, 20))
        #expect(split[1] == PathAnchor(p(30, 15), in: p(22.5, 15), out: p(37.5, 15), kind: .smooth))
        #expect(split[2].inHandle == p(45, 20))
        s.setActiveTool(.deleteAnchorPoint)
        click(p(30, 15), in: s)
        let merged = try #require(s.document.workPath?.subpaths[0].anchors)
        try #require(merged.count == 2)
        #expect(abs(merged[0].outHandle.x - a.outHandle.x) < 0.01)
        #expect(abs(merged[1].inHandle.y - b.inHandle.y) < 0.01)
        s.setActiveTool(.convertPoint)
        drag(p(10, 30), p(20, 25), in: s)
        #expect(s.document.workPath?.subpaths[0].anchors[0].inHandle == p(0, 35))
        drag(p(20, 25), p(24, 22), in: s)
        #expect(s.document.workPath?.subpaths[0].anchors[0].kind == .corner)
        #expect(s.document.workPath?.subpaths[0].anchors[0].inHandle == p(0, 35))
        click(p(10, 30), in: s)
        #expect(s.document.workPath?.subpaths[0].anchors[0] == PathAnchor(p(10, 30)))
    }

    @Test func freeformFitAndCurvatureMove() throws {
        let s = session()
        s.setActiveTool(.freeformPen)
        let tool = s.activeTool
        let first = p(10, 32)
        tool.mouseDown(ToolEvent(location: first), s)
        for x in 11...49 {
            let y = 32 - 16 * sin(CGFloat(x - 10) * .pi / 40)
            tool.mouseDragged(ToolEvent(location: p(CGFloat(x), y)), s)
        }
        tool.mouseUp(ToolEvent(location: p(50, 32)), s)
        let fitted = try #require(s.document.workPath?.subpaths.first?.anchors)
        #expect((2...8).contains(fitted.count))
        #expect(fitted.first?.point == first && fitted.last?.point == p(50, 32))
        #expect(fitted.first?.hasOutHandle == true)
        s.setActiveTool(.curvaturePen)
        click(p(14, 58), in: s)
        click(p(34, 46), in: s)
        click(p(57, 56), in: s)
        #expect(s.document.workPath?.subpaths.last?.anchors[1].kind == .smooth)
        drag(p(34, 46), p(36, 51), in: s)
        #expect(s.document.workPath?.subpaths.last?.anchors[1].point == p(36, 51))
        click(p(36, 51), in: s, count: 2)
        #expect(s.document.workPath?.subpaths.last?.anchors[1] == PathAnchor(p(36, 51)))
    }

    @Test func componentSelectionAndCommandInterruption() async throws {
        let first = rectangle(10, 10, 16, 12), second = rectangle(42, 15, 16, 12)
        let s = session(path: VectorPath(name: "Work Path", subpaths: [first, second]))
        s.setActiveTool(.pathSelection)
        click(p(18, 16), in: s)
        click(p(50, 21), in: s, modifiers: .shift)
        drag(p(18, 16), p(18, 37), in: s, modifiers: .option)
        #expect(s.document.workPath?.subpaths.count == 4)
        #expect(s.document.workPath?.subpaths[2].anchors[0].point == p(10, 31))
        #expect(s.activeTool.keyDown(.delete, modifiers: [], s))
        #expect(s.document.workPath?.subpaths == [first, second])
        s.setActiveTool(.directSelection)
        drag(p(7, 7), p(29, 25), in: s)
        drag(p(10, 10), p(14, 12), in: s)
        #expect(s.document.workPath?.subpaths[0].anchors[2].point == p(30, 24))
        #expect(s.document.workPath?.subpaths[1] == second)
        let path = s.document.workPath
        let tool = s.activeTool
        let down = ToolEvent(location: p(14, 12)), moved = ToolEvent(location: p(8, 8))
        for command in [
            { s.undo() },
            { s.newLayer() },
            { s.convertMode(to: .grayscale, depth: .sixteen) },
            { s.setActiveTool(.brush) }
        ] {
            s.setActiveTool(.directSelection)
            tool.mouseDown(down, s)
            tool.mouseDragged(moved, s)
            #expect(tool.hasPendingState)
            command()
            tool.mouseUp(moved, s)
            #expect(!tool.hasPendingState)
            try await waitForDocumentConversion(s)
            #expect(s.document.workPath == path && s.committedDocument.workPath == path)
        }
    }

    @Test func pathCommandsWindingAndClippedFill() throws {
        var hole = rectangle(22, 22, 20, 20)
        hole.anchors.reverse()
        let path = VectorPath(name: "Work Path", subpaths: [rectangle(9, 9, 54, 50), hole])
        let s = session(path: path)
        s.savePath(name: "Silhouette")
        s.duplicatePath(path.id)
        let duplicate = try #require(s.document.activePathID)
        #expect(duplicate != path.id)
        s.renamePath(duplicate, to: "Copy")
        #expect(s.document.activePath?.name == "Copy")
        s.deletePath(duplicate)
        s.selectPath(path.id)
        s.makeSelection(fromPath: path.id, feather: 0, antiAlias: false, mode: .replace)
        let made = try #require(s.document.selection)
        #expect(made.coverage(18, 18) == 1)
        #expect(made.coverage(29, 29) == 0)
        s.makeWorkPath(tolerance: 0.3)
        #expect(s.document.selection == nil)
        s.makeSelection(fromPath: s.document.activePathID, feather: 0, antiAlias: false, mode: .replace)
        #expect(s.document.selection?.coverage(29, 29) == 0)
        #expect(s.document.selection?.coverage(18, 18) == 1)
        s.selectPath(path.id)
        s.setSelection(Selection(rect: IntRect(x: 2, y: 10, width: 20, height: 20), canvas: Self.size), name: "Clip")
        let oldSelection = s.document.selection
        let index = s.history.currentIndex
        s.fillPath(color: .black, opacity: 0.5)
        let raster = try #require(s.document.activeLayer?.raster)
        #expect((0.49...0.51).contains(raster.pixel(atDocument: IntPoint(x: 14, y: 15)).w))
        #expect(raster.pixel(atDocument: IntPoint(x: 37, y: 15)).w == 0)
        #expect(s.document.selection == oldSelection)
        #expect(s.history.currentIndex == index + 1)
    }

    @Test func pathSelectionFeatherAndModes() throws {
        let path = VectorPath(name: "Work Path", subpaths: [rectangle(16, 16, 22, 22)])
        let base = Selection(rect: IntRect(x: 8, y: 10, width: 21, height: 21), canvas: Self.size)
        let feathered = try #require(PathOps.selection(from: path, canvas: Self.size, feather: 6, antiAlias: true,
                                                       combining: nil, mode: .replace))
        #expect((0..<1).contains(feathered.coverage(14, 26)))
        #expect(feathered.coverage(14, 26) > 0)
        let subtract = PathOps.selection(from: path, canvas: Self.size, feather: 0, antiAlias: false,
                                         combining: base, mode: .subtract)
        #expect(subtract?.coverage(12, 22) == 1)
        #expect(subtract?.coverage(22, 22) == 0)
        let intersect = PathOps.selection(from: path, canvas: Self.size, feather: 0, antiAlias: false,
                                          combining: base, mode: .intersect)
        #expect(intersect?.bounds == IntRect(x: 16, y: 16, width: 13, height: 15))
    }

    @Test func maskTargetAndLockedPathPaint() throws {
        let path = VectorPath(name: "Work Path", subpaths: [rectangle(14, 14, 40, 38)])
        let s = session(path: path)
        let layerID = try #require(s.document.activeLayerID)
        s.perform("Add Mask") { $0.updateLayer(layerID) { $0.mask = LayerMask(size: Self.size, fill: 255) } }
        s.paintTarget = .mask
        s.foregroundColor = .black
        s.options.paint.pencil.diameter = 6
        s.strokePath(with: .pencil)
        let layer = try #require(s.document.layer(layerID))
        #expect(layer.mask?.value(atDocument: IntPoint(x: 34, y: 14)) == 0)
        #expect(layer.mask?.value(atDocument: IntPoint(x: 34, y: 33)) == 255)
        #expect(layer.raster?.contentBounds() == nil)
        s.perform("Lock Pixels") { $0.updateLayer(layerID) { $0.locks.insert(.pixels) } }
        let index = s.history.currentIndex
        s.strokePath(with: .pencil)
        s.fillPath(color: .black)
        #expect(s.history.currentIndex == index)
        #expect(s.statusMessage?.contains("locked") == true)
    }

    @Test(arguments: [BitDepth.eight, .sixteen, .thirtyTwo])
    func strokeKeepsNativeDepthAndCommitsOnce(_ depth: BitDepth) throws {
        let subpaths = [Subpath(anchors: [PathAnchor(p(8, 15)), PathAnchor(p(28, 15))]),
                        Subpath(anchors: [PathAnchor(p(8, 38)), PathAnchor(p(28, 38))])]
        let s = session(path: VectorPath(name: "Work Path", subpaths: subpaths), format: depth.pixelFormat)
        s.foregroundColor = RGBA(r: 0.1234567, g: 0.31, b: 0.65)
        s.options.paint.pencil.diameter = 4
        s.strokePath(with: .pencil)
        let raster = try #require(s.document.activeLayer?.raster)
        #expect(raster.surface.format == depth.pixelFormat)
        for y in [15, 38] {
            let pixel = raster.pixel(atDocument: IntPoint(x: 12, y: y))
            #expect(pixel.w > 0.99)
            #expect(abs(pixel.x - 0.1234567) < (depth == .thirtyTwo ? 0.000001 : 0.004))
        }
        #expect(raster.pixel(atDocument: IntPoint(x: 24, y: 26)).w == 0)
        #expect(s.history.currentIndex == 1)
        s.undo()
        #expect(s.document.activeLayer?.raster?.contentBounds() == nil)
    }

    private var crossingContours: [Subpath] {
        [Subpath(anchors: [PathAnchor(p(14.5, 29.5)), PathAnchor(p(54.5, 29.5))]),
         Subpath(anchors: [PathAnchor(p(34.5, 22.5)), PathAnchor(p(34.5, 57.5))])]
    }

    private func samplingSession(_ contours: [Subpath], depth: BitDepth, sampleAllLayers: Bool = true,
                                 size: IntSize = Self.size) -> EditorSession {
        let format = depth.pixelFormat
        var backdrop = Layer.pixels("Backdrop", format: format)
        backdrop.withPixels { raster in
            raster.surface.fill(premultiplied: RGBA(r: 0.19, g: 0.42, b: 0.73).premultiplied, in: IntRect(size: size))
            raster.surface.fill(premultiplied: RGBA(r: 0.82, g: 0.31, b: 0.12).premultiplied,
                                in: IntRect(x: 27, y: 0, width: 10, height: size.height))
        }
        var foreground = Layer.pixels("Retouch", format: format)
        foreground.withPixels { raster in
            raster.surface.fill(premultiplied: RGBA(r: 0.29, g: 0.74, b: 0.37, a: 0.8).premultiplied,
                                in: IntRect(x: 22, y: 27, width: 27, height: 8))
            raster.surface.fill(premultiplied: RGBA(r: 0.6, g: 0.35, b: 0.22, a: 0.8).premultiplied,
                                in: IntRect(x: 31, y: 27, width: 8, height: 8))
        }
        var document = Document(size: size, pixelFormat: format, layers: [backdrop, foreground])
        document.paths = [VectorPath(name: "Combined", subpaths: contours)] + contours.enumerated().map { index, contour in
            VectorPath(name: "Contour \(index)", subpaths: [contour])
        }
        document.activePathID = document.paths.first?.id
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("path-sampling")), files: [])
        let editor = EditorSession(document: document, name: "Path Sampling", app: app)
        var tip = BrushSettings(diameter: 11, hardness: 0.75)
        tip.opacity = 0.78
        tip.spacing = 0.29
        editor.options.paint.retouch = tip
        editor.options.paint.retouchStrength = 0.78
        editor.options.paint.healing = tip
        editor.options.paint.retouchSampleAllLayers = sampleAllLayers
        editor.options.paint.healingSampleAllLayers = sampleAllLayers
        return editor
    }

    private func pixelBytes(_ session: EditorSession) throws -> [TileCoord: Data] {
        let raster = try #require(session.document.activeLayer?.raster)
        return raster.surface.tiles.mapValues { $0.withUnsafeBytes { Data($0) } }
    }

    @Test(arguments: [ToolID.spotHealing, .blur, .sharpen, .smudge],
          [BitDepth.eight, .sixteen, .thirtyTwo])
    func crossingSubpathsSampleEarlierPaint(_ tool: ToolID, _ depth: BitDepth) throws {
        for sampleAllLayers in [true, false] {
            let combined = samplingSession(crossingContours, depth: depth, sampleAllLayers: sampleAllLayers)
            let separate = samplingSession(crossingContours, depth: depth, sampleAllLayers: sampleAllLayers)
            let before = try pixelBytes(combined)

            combined.strokePath(with: tool)
            for path in separate.document.paths.dropFirst() {
                separate.selectPath(path.id)
                separate.strokePath(with: tool)
            }

            let after = try pixelBytes(combined)
            let expected = try pixelBytes(separate)
            #expect(after != before, "The stroke must actually paint")
            #expect(after == expected, "\(tool), \(depth), Sample All Layers \(sampleAllLayers)")
            #expect(combined.history.currentIndex == 1)
            #expect(combined.history.current.name == "Stroke Path")
            combined.undo()
            #expect(try pixelBytes(combined) == before)
            combined.redo()
            #expect(try pixelBytes(combined) == after)
        }
    }

    @Test(arguments: [BitDepth.eight, .sixteen, .thirtyTwo])
    func oneSubpathSamplesAnUnderlyingLayer(_ depth: BitDepth) throws {
        let contour = Subpath(anchors: [PathAnchor(p(12.5, 50.5))])
        let merged = samplingSession([contour], depth: depth)
        let local = samplingSession([contour], depth: depth, sampleAllLayers: false)
        let byHand = samplingSession([contour], depth: depth)
        merged.strokePath(with: .blur)
        local.strokePath(with: .blur)
        byHand.setActiveTool(.blur)
        click(p(12.5, 50.5), in: byHand)
        byHand.endPendingToolEdits()
        #expect(try pixelBytes(merged) == pixelBytes(byHand))

        let point = IntPoint(x: 12, y: 50)
        let painted = try #require(merged.document.activeLayer?.raster).pixel(atDocument: point)
        let backdrop = try #require(merged.document.layers.first?.raster).pixel(atDocument: point)
        #expect(painted.w > 0.5)
        #expect(abs(painted.z / painted.w - backdrop.z) < 0.01)
        #expect(local.document.activeLayer?.raster?.pixel(atDocument: point) == .zero)
    }

    @Test(arguments: ColorMode.allCases.flatMap { mode in mode.supportedDepths.map { (mode, $0) } })
    func geometryAndSelectionsInEveryMode(_ mode: ColorMode, _ depth: BitDepth) throws {
        var document: Document
        if mode == .cmyk {
            document = Document(size: Self.size, inkFormat: depth == .eight ? .cmyk8 : .cmyk16, profile: try .generic())
        } else {
            document = Document(size: Self.size, pixelFormat: depth.pixelFormat, background: .clear)
            document.convertColorMode(to: mode, depth: depth)
        }
        let s = EditorSession(document: document, name: "Path modes", app: AppModel())
        for id in ToolID.built where PathTools.contains(id) {
            s.setActiveTool(id)
            #expect(s.activeToolID == id)
            #expect(!(s.activeTool is PlaceholderTool))
        }
        s.setActiveTool(.pen)
        for point in [p(8, 8), p(56, 8), p(56, 56), p(8, 8)] { click(point, in: s) }
        #expect(s.document.workPath?.subpaths[0].isClosed == true)
        s.makeSelection()
        #expect(s.document.selection?.coverage(44, 20) == 1)
        if mode == .cmyk {
            let before = s.history.currentIndex
            s.fillPath(color: .black)
            s.strokePath(with: .brush)
            #expect(s.history.currentIndex == before)
            #expect(s.statusMessage?.contains("CMYK") == true)
        }
    }

    @Test func canvasGeometryMapsPathsAndHandles() throws {
        let anchor = PathAnchor(p(10, 15), in: p(7, 9), out: p(13, 21), kind: .smooth)
        let saved = VectorPath(name: "Saved", subpaths: [Subpath(anchors: [anchor])])
        var doc = Document(size: Self.size)
        doc.paths = [saved]
        doc.editPath(VectorPath(name: "Work Path", subpaths: [Subpath(anchors: [anchor])]))
        let cropped = ImageOps.crop(doc, to: IntRect(x: 4, y: 5, width: 60, height: 55))
        #expect(cropped.paths[0].subpaths[0].anchors[0].inHandle == p(3, 4))
        #expect(cropped.activePathID == doc.activePathID)
        let expanded = ImageOps.resizeCanvas(cropped, to: Self.size, anchor: .bottomRight, fill: nil)
        #expect(expanded.workPath?.subpaths[0].anchors[0].outHandle == p(29, 33))
        let resized = ImageOps.resizeImage(doc, to: IntSize(width: 160, height: 36), interpolation: .nearestNeighbor)
        #expect(resized.activePath?.subpaths[0].anchors[0].point == p(20, 7.5))
        let reflected = ImageOps.flipCanvas(doc, horizontal: true)
        #expect(reflected.activePath?.subpaths[0].anchors[0].inHandle == p(73, 9))
        let rotated = ImageOps.rotateCanvas(doc, .clockwise90)
        #expect(rotated.activePath?.subpaths[0].anchors[0].outHandle == p(51, 13))
    }
}
