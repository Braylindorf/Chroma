import ChromaCore
import ChromaTools
import CoreGraphics
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16MatchingTests {
    @Test(arguments: [ToolID.paintBucket, .magicEraser, .backgroundEraser], [false, true])
    func paintToolsMatchNativeCodesAndOnlyWriteIntendedWords(tool id: ToolID, merged: Bool) throws {
        let size = IntSize(width: 1500, height: 800)
        let seed = IntPoint(x: 20, y: 12)
        let nearby = IntPoint(x: 21, y: 12)
        let miss = IntPoint(x: 22, y: 12)
        let hiddenPoint = IntPoint(x: 23, y: 12)
        let excluded = IntPoint(x: 20, y: 13)
        let distant = IntPoint(x: 271, y: 12)
        let sample = SIMD4<UInt16>(61991, 1397, 33581, 57331)
        let low = SIMD4<UInt16>(sample.x, sample.y, sample.z, 17)
        let hidden = SIMD4<UInt16>(51179, 29023, 32029, 0)
        let other = SIMD4<UInt16>(sample.x + 1, sample.y, sample.z, sample.w)
        let source = RGBA(r: 0.271, g: 0.681, b: 0.397, a: 0.91)
        let activeMerged = merged && id != .backgroundEraser
        var raster = RasterContent(format: .rgba16u)
        var under = RasterContent(format: .rgba16u)
        for p in [seed, nearby, miss, hiddenPoint, excluded, distant] {
            let words: SIMD4<UInt16> = p == hiddenPoint ? hidden : p == miss ? other
                : p == nearby && (id == .backgroundEraser || activeMerged) ? low : sample
            raster.editExact16(in: one(p)) { _, _ in words }
            // The lower layer makes the composite of the two target pixels share one exact color.
            if activeMerged, p == seed || p == nearby {
                under.editExact16(in: one(p)) { _, _ in SIMD4(sample.x, sample.y, sample.z, .max) }
            }
        }
        let upper = Layer(name: "Exact", content: .pixels(raster))
        var doc = Document(size: size, pixelFormat: .rgba16f,
                           layers: [Layer(name: "Lower", content: .pixels(under)), upper])
        doc.setActiveLayer(upper.id)
        var mask = GrayBuffer(size: size)
        mask[seed.x, seed.y] = 255
        mask[nearby.x, nearby.y] = 149
        mask[miss.x, miss.y] = 255
        mask[hiddenPoint.x, hiddenPoint.y] = 255
        doc.selection = Selection(mask: mask)
        let session = EditorSession(document: doc, name: id.displayName, app: AppModel())
        #expect(session.observedToolUnavailableReason(id) == nil)
        session.foregroundColor = source
        var paint = session.options.paint
        paint.fillTolerance = 0
        paint.fillContiguous = false
        paint.fillAntiAlias = false
        paint.fillOpacity = 0.481
        paint.fillSampleAllLayers = merged
        paint.magicEraserContiguous = false
        paint.magicEraserTolerance = 0
        paint.magicEraserOpacity = 0.481
        paint.magicEraserAntiAlias = false
        paint.magicEraserSampleAllLayers = merged
        paint.backgroundEraser.brush = settings
        paint.backgroundEraser.brush.opacity = 0.481
        paint.backgroundEraser.tolerance = 0
        paint.backgroundEraser.limits = .discontiguous
        session.options.paint = paint
        session.setActiveTool(id)
        let tool = session.activeTool
        let click = event(at: seed)
        if tool.id != .paintBucket || activeMerged {
            tool.mouseDown(click, session)
            try #require(tool.hasPendingState)
            #expect(tool.keyDown(.escape, modifiers: [], session))
            #expect(session.history.entries.count == 1)
        }
        tool.mouseDown(click, session)
        tool.mouseUp(click, session)
        session.endPendingToolEdits()
        let result = try #require(session.document.activeLayer?.raster)
        for p in [seed, nearby] {
            let before = try #require(raster.exact16Pixel(at: p))
            let amount = 0.481 * Double(mask[p.x, p.y]) / 255
            let after = try #require(result.exact16Pixel(at: p))
            if id == .paintBucket {
                let color = SIMD4<Double>(source.simd)
                let front = color.w * amount
                let back = Double(before.w) / 65535 * (1 - front)
                let alpha = front + back
                let rgb = (color * front + SIMD4<Double>(before) * (back / 65535)) / alpha
                let expected = SIMD4(rgb.x, rgb.y, rgb.z, alpha) * 65535
                for c in 0..<4 { #expect(abs(Int(after[c]) - Int(expected[c].rounded())) <= 1) }
            } else {
                #expect(after.x == before.x && after.y == before.y && after.z == before.z)
                #expect(abs(Int(after.w) - Int((Double(before.w) * (1 - amount)).rounded())) <= 1)
            }
        }
        for p in [miss, hiddenPoint, excluded, distant] {
            #expect(result.exact16Pixel(at: p) == raster.exact16Pixel(at: p))
        }
        let coord = TileCoord(x: 1, y: 0)
        #expect(result.surface.tiles[coord]?.storage === raster.surface.tiles[coord]?.storage)
        #expect(result.surface.tiles[coord]?.version == raster.surface.tiles[coord]?.version)
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: seed) == raster.exact16Pixel(at: seed))
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: seed) == result.exact16Pixel(at: seed))
    }

    @Test(arguments: [false, true])
    func wandAndColorRangeDistinguishAdjacentCodes(allLayers: Bool) throws {
        let s = try matchingSession()
        let sample = SIMD4<UInt16>(50137, 23121, 61199, .max)
        s.options.selection.wandTolerance = 0
        s.options.selection.antiAlias = false
        s.options.selection.wandContiguous = false
        s.options.selection.wandSampleAllLayers = allLayers
        let seed = IntPoint(x: 10, y: 20)
        s.setActiveTool(.magicWand)
        s.activeTool.mouseDown(event(at: seed), s)
        #expect(s.document.selection?.mask[10, 20] == 255)
        #expect(s.document.selection?.mask[11, 20] == 0)
        #expect(s.document.selection?.mask[12, 20] == 255)
        s.undo()
        #expect(s.document.selection == nil)
        s.redo()
        #expect(s.document.selection?.mask[12, 20] == 255)
        s.deselect()
        #expect(s.selectColorRange(RGBA(SIMD4<Float>(sample) / 65535), fuzziness: 0))
        #expect(s.document.selection?.mask[10, 20] == 255)
        #expect(s.document.selection?.mask[11, 20] == 0)
        #expect(s.document.selection?.mask[12, 20] == 255)
        s.setSelection(Selection(rect: one(seed), canvas: s.document.size), name: "Seed")
        s.growSelection(similar: true)
        #expect(s.document.selection?.mask[12, 20] == 255)
        #expect(s.document.selection?.mask[11, 20] == 0)
    }

    /// The Eraser keeps the color of a 16-bit pixel under alpha 0. What it erased looks the same everywhere.
    @Test(arguments: [ToolID.magicWand, .quickSelection])
    func anErasedAreaIsSelectedWhateverColorsItHad(_ id: ToolID) throws {
        let size = IntSize(width: 120, height: 40)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { p, _ in p.x < 60 ? SIMD4(.max, 0, 0, .max) : SIMD4(0, 0, .max, .max) }
        let s = session(size, raster: raster)
        s.options.paint.eraser = settings
        s.setActiveTool(.eraser)
        let eraser = s.activeTool
        eraser.mouseDown(event(at: IntPoint(x: 30, y: 20)), s)
        for x in stride(from: 34, through: 90, by: 4) { eraser.mouseDragged(event(at: IntPoint(x: x, y: 20)), s) }
        eraser.mouseUp(event(at: IntPoint(x: 90, y: 20)), s)
        s.endPendingToolEdits()
        let erased = try #require(s.document.activeLayer?.raster)
        #expect(erased.exact16Pixel(at: IntPoint(x: 40, y: 20)) == SIMD4(.max, 0, 0, 0))
        #expect(erased.exact16Pixel(at: IntPoint(x: 80, y: 20)) == SIMD4(0, 0, .max, 0))

        s.options.selection.wandSampleAllLayers = false
        s.options.selection.quickSelectionSampleAllLayers = false
        s.options.selection.quickSelectionDiameter = 2
        s.options.selection.antiAlias = false
        s.setActiveTool(id)
        s.activeTool.mouseDown(event(at: IntPoint(x: 40, y: 20)), s)
        s.activeTool.mouseUp(event(at: IntPoint(x: 40, y: 20)), s)
        let selection = try #require(s.document.selection)
        #expect(selection.mask[40, 20] == 255 && selection.mask[80, 20] == 255)
        #expect(selection.mask[40, 2] == 0 && selection.mask[80, 2] == 0)
    }

    @Test func quickSelectionUsesFullRangeThresholdsAndCancels() throws {
        let size = IntSize(width: 15, height: 4)
        var r = RasterContent(format: .rgba16u)
        r.editExact16(in: IntRect(x: 1, y: 1, width: 3, height: 1)) { p, _ in
            let words: [UInt16] = [19513, 19513 + 24 * 257, 19513 + 48 * 257 + 1]
            return SIMD4(words[p.x - 1], 49141, 33191, 65535)
        }
        let s = session(size, raster: r)
        s.options.selection.quickSelectionDiameter = 1
        s.options.selection.quickSelectionSampleAllLayers = false
        s.setActiveTool(.quickSelection)
        let tool = s.activeTool
        let e = event(at: IntPoint(x: 1, y: 1))
        tool.mouseDown(e, s)
        #expect(s.document.selection?.mask[1, 1] == 255)
        #expect(s.document.selection?.mask[2, 1] == 255)
        #expect(s.document.selection?.mask[3, 1] == 0)
        #expect(tool.keyDown(.escape, modifiers: [], s))
        #expect(s.document.selection == nil)
        tool.mouseDown(e, s)
        tool.mouseUp(e, s)
        s.undo()
        #expect(s.document.selection == nil)
        s.redo()
        #expect(s.document.selection?.mask[2, 1] == 255)
    }

    @Test func exactGrayColorRangeMatchesTheSwatchInTheWorkingProfile() throws {
        let size = IntSize(width: 3, height: 1)
        let profile = WorkingColorProfile.genericGray()
        let swatch = RGBA(r: 0.87, g: 0.29, b: 0.54)
        let code = Exact16.quantize(profile.graySpace?.chromeColor(swatch).r ?? 0)
        try #require(code > 0 && code < .max)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { p, _ in
            let value = p.x == 1 ? code : code - 1
            return SIMD4(value, value, value, .max)
        }
        let layer = Layer(name: "Exact Gray", content: .pixels(raster))
        var document = Document(size: size, pixelFormat: .rgba16u, layers: [layer])
        document.colorMode = .grayscale
        document.colorProfile = profile
        let s = EditorSession(document: document, name: "Exact Gray", app: AppModel())
        #expect(s.selectColorRange(swatch, fuzziness: 0))
        #expect(s.document.selection?.mask.data == [0, 255, 0])
    }

    @Test func selectionToolsDrainReleasedBrushAndKeepItsTile() throws {
        let size = IntSize(width: 1500, height: 800)
        let s = session(size, raster: RasterContent(format: .rgba16u))
        let point = IntPoint(x: 21, y: 29)
        let e = event(at: point)
        s.options.paint.brush = settings
        s.options.selection.wandTolerance = 0
        s.options.selection.wandSampleAllLayers = false
        s.options.selection.antiAlias = false
        s.setActiveTool(.brush)
        let brush = s.activeTool
        brush.mouseDown(e, s)
        brush.mouseUp(e, s)
        try #require(brush.hasPendingState)
        let wand = s.tool(for: .magicWand)
        wand.mouseDown(e, s)
        #expect(!brush.hasPendingState)
        s.endPendingToolEdits()
        #expect(s.history.entries.count == 3)
        #expect(s.document.selection?.mask[point.x, point.y] == 255)
        #expect(s.document.selection?.mask[0, 0] == 0)
        let coord = TileCoord(x: 0, y: 0)
        let tile = try #require(s.document.activeLayer?.raster?.surface.tiles[coord])
        s.deselect()
        s.setActiveTool(.selectionBrush)
        let selection = s.activeTool
        s.options.selection.selectionBrushHardness = 1
        s.options.selection.selectionBrushDiameter = 6
        selection.mouseDown(e, s)
        selection.mouseUp(e, s)
        s.endPendingToolEdits()
        #expect(s.document.selection?.mask[point.x, point.y] == 255)
        #expect(s.document.activeLayer?.raster?.surface.tiles[coord]?.storage === tile.storage)
        #expect(s.document.activeLayer?.raster?.surface.tiles[coord]?.version == tile.version)
        s.undo()
        #expect(s.document.selection == nil)
        s.redo()
        #expect(s.document.selection?.mask[point.x, point.y] == 255)
        s.setActiveTool(.magneticLasso)
        let lasso = s.activeTool
        let previous = s.document.selection?.revision
        lasso.mouseDown(e, s)
        #expect(lasso.hasPendingState)
        lasso.mouseMoved(event(at: IntPoint(x: 25, y: 38)), s)
        #expect(lasso.keyDown(.escape, modifiers: [], s))
        #expect(s.document.selection?.revision == previous)
    }

    private var settings: BrushSettings {
        var b = BrushSettings()
        b.diameter = 16
        b.hardness = 1
        b.opacity = 1
        b.flow = 1
        b.pressureControlsOpacity = false
        b.pressureControlsSize = false
        return b
    }
    private func one(_ p: IntPoint) -> IntRect { IntRect(origin: p, size: IntSize(width: 1, height: 1)) }
    private func event(at p: IntPoint) -> ToolEvent { ToolEvent(location: p.cgPoint + CGPoint(x: 0.5, y: 0.5)) }
    private func session(_ size: IntSize, raster: RasterContent) -> EditorSession {
        EditorSession(document: Document(size: size, pixelFormat: .rgba16f,
                                         layers: [Layer(name: "Exact", content: .pixels(raster))]),
                      name: "Exact matching", app: AppModel())
    }
    private func matchingSession() throws -> EditorSession {
        let size = IntSize(width: 30, height: 40)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(x: 10, y: 20, width: 3, height: 1)) { p, _ in
            SIMD4(p.x == 11 ? 50138 : 50137, 23121, 61199, .max)
        }
        return session(size, raster: raster)
    }
}
