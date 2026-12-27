import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite struct CMYKMoveWorkflowTests {
    private let size = IntSize(width: 160, height: 120)

    private func layer(_ format: CMYKFormat, x: Int = 20, y: Int = 20) -> Layer {
        let origin = IntPoint(x: x, y: y)
        var raster = CMYKRaster(format: format, at: origin)
        raster.fill(IntRect(x: x, y: y, width: 12, height: 8),
                    with: CMYKSample(ink: [17, 71, format.maximum - 6, 33], alpha: format.maximum - 1))
        raster.edit(IntRect(x: x - 1, y: y, width: 1, height: 1)) { _, _ in
            CMYKSample(ink: [1, 2, 3, format.maximum], alpha: 0)
        }
        return Layer(name: "Plates", content: .inks(raster))
    }

    private func document(_ layers: [Layer], _ format: CMYKFormat) throws -> Document {
        var doc = Document(size: size, inkFormat: format, profile: try .generic())
        doc.layers = layers
        doc.setActiveLayer(layers.first?.id)
        return doc
    }

    private func session(_ doc: Document) -> EditorSession {
        let s = EditorSession(document: doc, name: "Move plates", app: AppModel(), viewDefaults: TestDefaults.make("ink-move"))
        s.setActiveTool(.move)
        s.options.selection.autoSelectLayer = false
        return s
    }

    private func event(_ x: Int, _ y: Int, snapping: Bool = false) -> ToolEvent {
        ToolEvent(location: CGPoint(x: x, y: y), modifiers: snapping ? [] : .control)
    }

    private func expectPlacement(_ s: EditorSession, _ original: Layer, _ delta: IntPoint,
                                 sourceLocation: SourceLocation = #_sourceLocation) throws {
        let baseline = try #require(original.inkRaster)
        let moved = try #require(s.document.layer(original.id)?.inkRaster)
        #expect(moved.offset == baseline.offset + delta, sourceLocation: sourceLocation)
        #expect(moved.revision == baseline.revision, sourceLocation: sourceLocation)
        #expect(moved.tiles.count == baseline.tiles.count, sourceLocation: sourceLocation)
        for (coord, tile) in baseline.tiles {
            #expect(moved.tiles[coord]?.storage === tile.storage, sourceLocation: sourceLocation)
        }
    }

    @Test(arguments: CMYKFormat.allCases)
    func movesGroupAndMultiSelectionInOneStep(format: CMYKFormat) throws {
        var a = layer(format)
        a.mask = LayerMask(size: size)
        var locked = layer(format, x: 60)
        locked.locks = .position
        var b = layer(format, x: 40)
        b.mask = LayerMask(size: size)
        b.mask?.isLinked = false
        b.vectorMask = VectorMask(path: rectangle(x: 40))
        let group = Layer.group("Group", children: [b, locked])
        var doc = try document([a, group], format)
        doc.selectedLayerIDs = [a.id, group.id]
        let s = session(doc)
        let tool = s.activeTool
        tool.mouseDown(event(20, 20), s)
        tool.mouseDragged(event(25, 21), s)
        let swatch = CMYKSample(ink: [1, 37, 14, format.maximum], alpha: format.maximum)
        s.setSampledInk(swatch, background: false)
        tool.mouseDragged(event(29, 24), s)
        #expect(s.document.foregroundInk == swatch)
        let delta = IntPoint(x: 9, y: 4)
        try expectPlacement(s, a, delta)
        try expectPlacement(s, b, delta)
        try expectPlacement(s, locked, .zero)
        #expect(s.history.entries.count == 1)
        tool.mouseUp(event(29, 24), s)
        #expect(s.history.entries.count == 2)
        #expect(s.document.layer(a.id)?.mask?.origin == delta)
        #expect(s.document.layer(b.id)?.mask?.origin == .zero)
        #expect(s.document.layer(b.id)?.vectorMask?.bounds.minX == 49)
        s.undo()
        try expectPlacement(s, a, .zero)
        try expectPlacement(s, b, .zero)
        s.redo()
        try expectPlacement(s, b, delta)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.writeNative(s.document, to: url)
        let reopened = try DocumentIO.read(from: url)
        let actual = try #require(reopened.layer(b.id)?.inkRaster)
        let expected = try #require(s.document.layer(b.id)?.inkRaster)
        #expect(actual.offset == expected.offset)
        #expect(actual.tiles.keys == expected.tiles.keys)
        for (coord, tile) in expected.tiles {
            #expect(actual.tiles[coord]?.storage.withBytes { Data($0) } == tile.storage.withBytes { Data($0) })
        }
    }

    @Test(arguments: CMYKFormat.allCases)
    func autoSelectUsesCoverageAndGroupVisibility(format: CMYKFormat) throws {
        let bottom = layer(format)
        var top = layer(format)
        top.vectorMask = VectorMask(path: rectangle(x: 24))
        var group = Layer.group("Group", children: [top])
        var hidden = layer(format)
        hidden.isVisible = false
        var faded = layer(format)
        faded.fillOpacity = 0
        group.mask = LayerMask(size: size)
        group.mask?.buffer[25, 20] = 0
        let s = session(try document([bottom, group, hidden, faded], format))
        s.options.selection.autoSelectLayer = true
        func click(_ x: Int, _ expected: LayerID) {
            s.activeTool.mouseDown(event(x, 20), s)
            s.activeTool.mouseUp(event(x, 20), s)
            #expect(s.document.activeLayerID == expected)
        }
        click(24, top.id)
        click(25, bottom.id)
        click(20, bottom.id)
        s.options.selection.autoSelectTarget = .group
        click(26, group.id)
        #expect(s.history.entries.count == 1)
        #expect(MoveTargeting.target(in: [bottom], at: IntPoint(x: 19, y: 20), mode: .layer) == nil)
    }

    @Test(arguments: CMYKFormat.allCases, ["guide", "edge", "layer"])
    func snapsAndCancels(format: CMYKFormat, target: String) throws {
        let moving = layer(format)
        let peer = layer(format, x: 97, y: 20)
        var doc = try document([moving, peer], format)
        doc.guides = [Guide(orientation: .vertical, position: 65)]
        let s = session(doc)
        s.snapPreferences.settings = SnapSettings(toGuides: target == "guide", toLayers: target == "layer",
                                                  toDocumentBounds: target == "edge")
        let tool = s.activeTool
        let start = event(20, 20, snapping: true)
        let edge = target == "edge" ? 0 : (target == "guide" ? 65 : 97)
        let end = event(edge + 1, 20, snapping: true)
        tool.mouseDown(start, s)
        tool.mouseUp(start, s)
        try expectPlacement(s, moving, .zero)
        #expect(s.history.entries.count == 1)
        tool.mouseDown(start, s)
        let scansAtPress = SnapBoundsCache.scans
        tool.mouseDragged(end, s)
        #expect(SnapBoundsCache.scans == scansAtPress)
        try expectPlacement(s, moving, IntPoint(x: edge - 20, y: 0))
        #expect((tool as? any SnapFeedbackProviding)?.snapFeedback?.lines.contains {
            $0.from.x == CGFloat(edge) && $0.to.x == CGFloat(edge)
        } == true)
        #expect(tool.keyDown(.escape, modifiers: [], s))
        tool.mouseUp(end, s)
        try expectPlacement(s, moving, .zero)
        #expect(s.history.entries.count == 1)
        #expect(tool.keyDown(.down, modifiers: .shift, s))
        try expectPlacement(s, moving, IntPoint(x: 0, y: 10))
        #expect(s.history.entries.count == 2)
    }

    @Test(arguments: CMYKFormat.allCases, [UInt8(128), 255])
    func movesSelectedInkWithExactNativeCoverage(format: CMYKFormat, weight: UInt8) throws {
        let original = layer(format)
        let source = IntPoint(x: 20, y: 20)
        let dest = IntPoint(x: 21, y: 20)
        var doc = try document([original], format)
        var mask = GrayBuffer(size: size)
        mask[source.x, source.y] = weight
        doc.selection = Selection(mask: mask)
        let s = session(doc)
        let raster = try #require(original.inkRaster)
        let sample = raster.sample(at: source)
        let amount = Float(weight) / 255
        let remainder = sample.painted(with: .clear, coverage: amount, format: format, locked: false, erase: true)
        let result = raster.sample(at: dest).painted(with: sample, coverage: amount, format: format, locked: false, erase: false)
        #expect(s.activeTool.keyDown(.right, modifiers: [], s))
        #expect(s.document.activeLayer?.inkRaster?.sample(at: source) == remainder)
        #expect(s.document.activeLayer?.inkRaster?.sample(at: dest) == result)
        #expect(s.document.selection?.mask[dest.x, dest.y] == weight)
        #expect(s.history.entries.count == 2)
        s.undo()
        try expectPlacement(s, original, .zero)
        #expect(s.document.selection == doc.selection)
        s.redo()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: dest) == result)
    }

    /// Selected ink moves when the drag ends. Until then a dashed outline shows where it will land.
    @Test(arguments: CMYKFormat.allCases)
    func aDragOfSelectedInkShowsItsOutlineAndMovesOnRelease(format: CMYKFormat) throws {
        let original = layer(format)
        var doc = try document([original], format)
        let picked = IntRect(x: 19, y: 20, width: 6, height: 4)
        doc.selection = Selection(rect: picked, canvas: size)
        let s = session(doc)
        let tool = s.activeTool
        tool.mouseDown(event(22, 22), s)
        tool.mouseDragged(event(62, 42), s)
        guard case .rect(let outline, .dashed)? = tool.overlay(s).first else { Issue.record("Expected an outline"); return }
        #expect(outline == picked.offset(by: IntPoint(x: 40, y: 20)).cgRect)
        try expectPlacement(s, original, .zero)
        #expect(s.history.entries.count == 1)
        tool.mouseUp(event(62, 42), s)
        #expect(s.history.current.name == "Move Selection")
        let raster = try #require(original.inkRaster), moved = try #require(s.document.activeLayer?.inkRaster)
        for x in 19..<25 {
            // The first column is hidden ink. It goes along onto the empty plates.
            #expect(moved.sample(at: IntPoint(x: x + 40, y: 40)) == raster.sample(at: IntPoint(x: x, y: 20)))
            #expect(moved.sample(at: IntPoint(x: x, y: 20)).alpha == 0)
        }
        #expect(moved.sample(at: IntPoint(x: 25, y: 21)) == raster.sample(at: IntPoint(x: 25, y: 21)))
    }

    @Test(arguments: CMYKFormat.allCases)
    func hiddenInkAloneStillMoves(format: CMYKFormat) throws {
        var raster = CMYKRaster(format: format, at: IntPoint(x: 20, y: 20))
        raster.fill(IntRect(x: 20, y: 20, width: 3, height: 3), with: CMYKSample(ink: [9, 8, 7, 6], alpha: 0))
        let original = Layer(name: "Hidden ink", content: .inks(raster))
        let s = session(try document([original], format))
        #expect(s.activeTool.keyDown(.right, modifiers: [], s))
        try expectPlacement(s, original, IntPoint(x: 1, y: 0))
        #expect(s.history.entries.count == 2)
    }

    /// The stroke before the move may still be painting. It finishes first and goes along.
    @Test(arguments: [false, true])
    func aReleasedStrokeMovesWithItsLayer(nudging: Bool) async throws {
        let s = session(try document([Layer(name: "Plates", content: .inks(CMYKRaster(format: .cmyk16)))], .cmyk16))
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = 60
        s.options.paint.brush.hardness = 1
        s.activeTool.mouseDown(event(50, 50), s)
        s.activeTool.mouseUp(event(50, 50), s)
        let move = s.tool(for: .move)
        let delta = nudging ? IntPoint(x: 1, y: 0) : IntPoint(x: 40, y: 20)
        if nudging {
            #expect(move.keyDown(.right, modifiers: [], s))
        } else {
            move.mouseDown(event(50, 50), s)
            move.mouseDragged(event(90, 70), s)
            move.mouseUp(event(90, 70), s)
        }
        await s.waitForPendingToolEdits()
        let raster = try #require(s.document.activeLayer?.inkRaster)
        #expect(raster.offset == delta)
        #expect(raster.sample(at: IntPoint(x: 50, y: 50) + delta).alpha == CMYKFormat.cmyk16.maximum)
        #expect(s.history.entries.count == 3)
        #expect(s.history.current.name == ToolID.move.displayName)
        s.undo()
        #expect(s.document.activeLayer?.inkRaster?.offset == .zero)
        #expect(s.document.activeLayer?.inkRaster?.sample(at: IntPoint(x: 50, y: 50)).alpha == CMYKFormat.cmyk16.maximum)
    }

    @Test(arguments: CMYKFormat.allCases)
    func hiddenAndLockedLayersRefuseMoveAndTransformHandlesStayOff(format: CMYKFormat) throws {
        var original = layer(format)
        original.isVisible = false
        let s = session(try document([original], format))
        let tool = s.activeTool
        tool.mouseDown(event(25, 23), s)
        tool.mouseUp(event(41, 37), s)
        try expectPlacement(s, original, .zero)
        #expect(s.history.entries.count == 1)
        s.perform("Show and lock") { doc in
            doc.updateLayer(original.id) { $0.isVisible = true; $0.locks = .position }
        }
        #expect(tool.keyDown(.right, modifiers: [], s))
        try expectPlacement(s, original, .zero)
        #expect(s.history.entries.count == 2)
        s.perform("Unlock") { doc in doc.updateLayer(original.id) { $0.locks = [] } }
        s.options.selection.showTransformControls = true
        #expect(tool.overlay(s).isEmpty)
        s.beginLayerTransform()
        #expect(s.statusMessage == s.layerTransformReason())
        SelectionTools.beginFreeTransform(s)
        #expect(!s.isFreeTransforming && !tool.hasPendingState)
        tool.mouseDown(event(20, 20), s)
        tool.mouseUp(event(30, 30), s)
        try expectPlacement(s, original, IntPoint(x: 10, y: 10))
        #expect(s.history.entries.count == 4)
    }

    private func rectangle(x: Int) -> VectorPath {
        VectorPath(name: "Reveal", subpaths: [Subpath(anchors: [
            CGPoint(x: x, y: 19), CGPoint(x: x + 20, y: 19),
            CGPoint(x: x + 20, y: 39), CGPoint(x: x, y: 39)
        ].map { PathAnchor($0) }, isClosed: true)])
    }
}
