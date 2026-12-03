import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

@MainActor
@Suite struct ArtboardWorkflowTests {
    private let size = IntSize(width: 100, height: 80)
    private let rect = IntRect(x: 15, y: 15, width: 30, height: 25)

    private func session(_ document: Document) -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        return EditorSession(document: document, name: "Boards", app: app)
    }

    private func drag(_ tool: any Tool, in s: EditorSession, from start: IntPoint, by delta: IntPoint) {
        tool.mouseDown(ToolEvent(location: start.cgPoint), s)
        let end = ToolEvent(location: (start + delta).cgPoint, modifiers: .control)
        tool.mouseDragged(end, s)
        tool.mouseUp(end, s)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale, .lab, .bitmap])
    func createMoveResizeAndUndo(mode: ColorMode) throws {
        for depth in mode.supportedDepths {
            let pixels = Layer.pixels("Selected", buffer: PixelBuffer(width: 32, height: 28, fill: .black),
                                      at: IntPoint(x: 23, y: 18), format: depth.pixelFormat)
            let outside = Layer.pixels("Outside", buffer: PixelBuffer(width: 10, height: 10, fill: .white),
                                       at: IntPoint(x: 65, y: 65), format: depth.pixelFormat)
            let hidden = Layer.group("Untouched")
            var doc = Document(size: size, pixelFormat: depth.pixelFormat, layers: [hidden, pixels, outside])
            doc.convertColorMode(to: mode, depth: depth)
            doc.selection = Selection.all(doc.size)
            doc.activeLayerID = pixels.id
            doc.selectedLayerIDs = [pixels.id, outside.id]
            let s = session(doc)
            s.setActiveTool(.artboard)
            s.viewport = Viewport(zoom: 1, center: .zero)
            s.options.artboard.background = .white
            let tool = s.activeTool
            let count = s.history.entries.count
            drag(tool, in: s, from: rect.origin, by: IntPoint(x: rect.width, y: rect.height))
            let board = try #require(s.document.activeLayer)
            #expect(board.artboard?.rect == rect)
            #expect(board.children?.map(\.id) == [pixels.id])
            #expect(s.document.layers.map(\.id) == [hidden.id, outside.id, board.id])
            #expect(s.document.selection?.bounds == doc.bounds)
            #expect(s.history.entries.count == count + 1)
            #expect(CPUComposite(s.document).pixel(at: IntPoint(x: 21, y: 20)) == .one)
            #expect(CPUComposite(s.document).pixel(at: IntPoint(x: 46, y: 20)) == .zero)
            #expect(CPUComposite(s.document).pixel(at: IntPoint(x: 24, y: 20)) == SIMD4(0, 0, 0, 1))
            let composite = try s.compositor.sample(s.document, in: s.document.bounds)
            #expect(composite.pixel(21, 20) == .one)
            #expect(composite.pixel(46, 20) == .zero)
            #expect(composite.pixel(24, 20) == SIMD4(0, 0, 0, 1))

            let delta = IntPoint(x: 8, y: 9)
            drag(tool, in: s, from: IntPoint(x: 31, y: 27), by: delta)
            let moved = rect.offset(by: delta)
            #expect(s.document.layer(board.id)?.artboard?.rect == moved)
            let afterMove = pixels.raster.map { $0.offset + delta }
            #expect(s.document.layer(pixels.id)?.raster?.offset == afterMove)

            // Test the crossed-outside edge using document coordinates at 1:1 zoom.
            s.viewport = Viewport(zoom: 1, center: .zero)
            drag(tool, in: s, from: IntPoint(x: moved.maxX, y: moved.maxY), by: IntPoint(x: 12, y: 10))
            let resized = IntRect(origin: moved.origin, size: IntSize(width: moved.width + 12, height: moved.height + 10))
            #expect(s.document.layer(board.id)?.artboard?.rect == resized)
            #expect(s.document.layer(pixels.id)?.raster?.offset == afterMove)
            #expect(s.history.entries.count == count + 3)
            s.undo()
            #expect(s.document.layer(board.id)?.artboard?.rect == moved)
            s.undo()
            #expect(s.document.layer(board.id)?.artboard?.rect == rect)
            s.undo()
            #expect(s.document.layer(board.id) == nil)
            #expect(s.document.parentID(of: pixels.id) == nil)
            s.redo()
            #expect(s.document.parentID(of: pixels.id) == board.id)
        }
    }

    @Test func moveToolMovesBoardAndEvenLockedChildrenWithoutResampling() throws {
        let mode = PixelFormat.rgba32f
        let precise = SIMD4<Float>(0.246802, 1.234567, -0.12571, 1)
        let mark = IntRect(x: 25, y: 22, width: 1, height: 1)
        var layer = Layer.pixels("Locked child", format: mode)
        layer.withPixels { $0.writeFloatPixels([precise], in: mark, selection: nil) }
        layer.mask = LayerMask(size: size)
        layer.mask?.isLinked = false
        layer.locks = .all
        let board = Layer.artboard("Board", Artboard(rect: rect), children: [.group("Subgroup", children: [layer])])
        let s = session(Document(size: size, pixelFormat: mode, layers: [board]))
        s.setActiveTool(.move)
        let start = IntPoint(x: 25, y: 22)
        let delta = IntPoint(x: 11, y: 7)
        drag(s.activeTool, in: s, from: start, by: delta)
        let moved = try #require(s.document.layer(layer.id))
        #expect(s.document.layers.first?.artboard?.rect == rect.offset(by: delta))
        #expect(moved.raster?.pixel(atDocument: start + delta) == precise)
        #expect(moved.mask?.origin == delta)
        #expect(moved.raster?.surface.storageRevision == layer.raster?.surface.storageRevision)
        // At the edge, the board and its descendants share the clamped travel.
        drag(s.activeTool, in: s, from: start + delta, by: IntPoint(x: 200, y: 200))
        #expect(s.document.layers.first?.artboard?.rect.maxX == size.width)
        #expect(s.document.layers.first?.artboard?.rect.maxY == size.height)
    }

    @Test func pendingDragIsDiscardedBeforeCommandsAndHistory() async throws {
        let child = Layer.pixels("Child", buffer: PixelBuffer(width: 12, height: 13, fill: .black), at: rect.origin)
        let board = Layer.artboard("Board", Artboard(rect: rect), children: [child])
        let s = session(Document(size: size, layers: [.pixels("Background"), board]))
        s.setActiveTool(.artboard)
        s.viewport = Viewport(zoom: 1, center: .zero)
        let tool = s.activeTool
        let start = ToolEvent(location: CGPoint(x: 28, y: 26))
        let end = ToolEvent(location: CGPoint(x: 44, y: 52))
        func begin() {
            tool.mouseDown(start, s)
            tool.mouseDragged(end, s)
            #expect(tool.hasPendingState)
            #expect(s.document.layer(board.id)?.artboard?.rect != rect)
        }

        begin()
        s.undo()
        tool.mouseUp(end, s)
        #expect(s.document.layer(board.id)?.artboard?.rect == rect)
        begin()
        s.setActiveTool(.brush)
        tool.mouseUp(end, s)
        #expect(s.document.layer(child.id)?.raster?.offset == rect.origin)
        s.setActiveTool(.artboard)
        begin()
        s.convertMode(to: .grayscale, depth: .sixteen)
        tool.mouseUp(end, s)
        try await waitForDocumentConversion(s)
        #expect(s.document.colorMode == .grayscale)
        #expect(s.document.layer(board.id)?.artboard?.rect == rect)

        begin()
        s.setGroupDisclosure(board.id, expanded: false)
        tool.mouseUp(end, s)
        guard case .group(let group) = try #require(s.document.activeLayer).content else { return }
        #expect(!group.isExpanded && group.artboard?.rect == rect)

        begin()
        s.deleteLayers([board.id])
        tool.mouseUp(end, s)
        #expect(s.document.layer(board.id) == nil)
        #expect(s.document.layer(child.id) == nil && !tool.hasPendingState)
    }

    @Test func optionsRespectLocksAndNewContentGoesIntoBoard() throws {
        let s = session(Document(size: size, background: nil))
        s.addArtboard(size: IntSize(width: 34, height: 20), background: .transparent)
        let id = try #require(s.document.activeLayerID)
        s.setArtboardBackground(id, to: .black)
        s.resizeArtboard(id, to: IntSize(width: 24, height: 30))
        #expect(s.document.layer(id)?.artboard == Artboard(rect: IntRect(x: 0, y: 0, width: 24, height: 30), background: .black))
        s.perform("Lock Artboard") { $0.updateLayer(id) { $0.locks = .position } }
        let before = s.history.entries.count
        s.resizeArtboard(id, to: size)
        s.setActiveTool(.artboard)
        s.viewport = Viewport(zoom: 1, center: .zero)
        drag(s.activeTool, in: s, from: IntPoint(x: 12, y: 15), by: IntPoint(x: 10, y: 9))
        #expect(s.history.entries.count == before)
        s.newLayer()
        #expect(s.document.activeLayerID.flatMap { s.document.parentID(of: $0) } == id)
        let childID = try #require(s.document.activeLayerID)
        s.newGroup()
        let group = try #require(s.document.activeLayerID)
        s.moveLayer(id, toParent: group, index: 0)
        #expect(s.document.parentID(of: id) == nil)
        #expect(s.document.parentID(of: childID) == id)
    }

    @Test func nativeCMYKRefusesArtboardsAndLayeredConversion() throws {
        let profile = try CMYKProfile.generic()
        let rgb = Document(size: size, layers: [.artboard("Board", Artboard(rect: rect))])
        #expect(throws: CMYKDocumentError.self) { try rgb.convertedInks(profile: profile, format: .cmyk8) }
        let ink = try Document(size: size, background: nil).convertedInks(profile: profile, format: .cmyk8)
        let s = session(ink)
        s.setActiveTool(.move)
        s.setActiveTool(.artboard)
        #expect(s.activeToolID == .move)
        #expect(s.statusMessage == ToolID.artboard.unavailableReason(mode: .cmyk, depth: .eight))
        s.addArtboard(size: rect.size, background: .white)
        #expect(s.document.layers.allSatisfy { $0.artboard == nil })
        #expect(ArtboardExport.unavailableReason(in: s.document) != nil)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale, .lab, .bitmap])
    func batchExportKeepsEachBoardIndependentAndNamesUnique(mode: ColorMode) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let child = Layer.pixels("Child", buffer: PixelBuffer(width: 3, height: 3, fill: .black), at: rect.origin)
        let one = Layer.artboard("Home/Screen", Artboard(rect: rect, background: .white), children: [child])
        let two = Layer.artboard("home:screen", Artboard(rect: rect, background: .transparent))
        var hidden = Layer.artboard("Hidden", Artboard(rect: rect, background: .black))
        hidden.isVisible = false
        let neighbor = Layer(name: "Not in boards", content: .solidColor(.black))
        var doc = Document(size: size, layers: [neighbor, one, two, hidden])
        doc.convertColorMode(to: mode, depth: mode.clampedDepth(.eight))

        let urls = try ArtboardExport.write(doc, baseName: ".Draft", format: .png, to: folder)
        #expect(urls.count == 2 && Set(urls.map { $0.lastPathComponent.lowercased() }).count == 2)
        #expect(urls.allSatisfy { $0.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL })
        let transparent = try DocumentIO.read(from: urls[0])
        let opaque = try DocumentIO.read(from: urls[1])
        #expect(transparent.size == rect.size && opaque.size == rect.size)
        #expect(transparent.activeLayer?.raster?.pixel(atDocument: .zero) == .zero)
        #expect(opaque.activeLayer?.raster?.pixel(atDocument: .zero) == SIMD4(0, 0, 0, 1))
        #expect(opaque.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 10, y: 10)) == .one)
        let jpgs = try ArtboardExport.write(doc, baseName: "JPEG", format: .jpeg, to: folder)
        #expect(jpgs.count == 2)
        #expect(try DocumentIO.read(from: jpgs[1]).size == rect.size)
    }
}

/// Opt-in display timing for a paint layer inside an ordinary group and inside an artboard.
@MainActor
@Suite(.serialized) struct ArtboardDisplayBenchmark {
    @Test(.enabled(if: ResourceBenchmarks.size == "complex"))
    func paintFramesInsideBoard() throws {
        _ = try Bench.warmUpMetal(format: .rgba8)
        var document = ResourceBenchmarks.makeProject("complex")
        let lastLayer = document.layers.popLast()
        let paint = try #require(lastLayer)
        // Preserve the other layers' ordering and paint the same layer on both variants.
        var scope = Layer.group("Paint scope", children: [paint])
        scope.blendMode = .normal
        document.layers.append(scope)
        document.setActiveLayer(paint.id)
        let rect = IntRect(x: 800, y: 600, width: 4500, height: 2800)
        let app = AppModel()
        for run in 1...3 {
            for isArtboard in [false, true] {
                document.updateLayer(scope.id) {
                    $0.artboard = isArtboard ? Artboard(rect: rect, background: .transparent) : nil
                }
                let session = EditorSession(document: document, name: "Artboard timing", app: app)
                let name = isArtboard ? "artboard" : "group"
                for (zoom, atFit) in [("fit", true), ("100pct", false)] {
                    let compositor = Compositor()
                    let context = BenchContext(baseline: 0, session: session, canvas: compositor, paintLayer: paint.id)
                    let viewport = atFit ? context.fit : context.full
                    _ = try compositor.renderViewportFramesUntilRefined(session.document, viewport: viewport,
                                                                        viewSize: context.viewSize, dirty: nil)
                    var times: [Double] = []
                    for index in 0..<40 {
                        times.append(try context.frame(viewport, dirty: context.dab(index)))
                    }
                    Bench.reportFrames("\(name)_\(zoom)_run\(run)_paint_frame", times)
                }
            }
        }
    }
}
