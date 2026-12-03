import AppKit
import ChromaCore
import ChromaTools
@testable import ChromaUI
import Testing

@MainActor
@Suite(.serialized) struct SelectAndMaskWorkflowTests {
    private let size = IntSize(width: 80, height: 60)

    private func session(selection: Bool = true) -> (EditorSession, LayerID) {
        let layer = Layer.pixels("Photo", buffer: PixelBuffer(width: 80, height: 60, fill: .white), at: .zero, format: .rgba8)
        var document = Document(size: size, pixelFormat: .rgba8, layers: [layer])
        document.setActiveLayer(layer.id)
        if selection { document.selection = Selection(rect: IntRect(x: 20, y: 15, width: 40, height: 30), canvas: size) }
        return (makeSession(document), layer.id)
    }

    private func makeSession(_ document: Document) -> EditorSession {
        _ = NSApplication.shared
        let app = AppModel()
        let defaults = TestDefaults.make("select-and-mask")
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        return EditorSession(document: document, name: "Select and Mask", app: app)
    }

    private let refinement = SelectionRefinement(feather: 4)

    @Test func everyOutputNeedsASelection() {
        let (s, _) = session(selection: false)
        for output in SelectAndMaskOutput.allCases {
            #expect(s.selectAndMaskReason(output, in: s.document) == "Make a selection first.")
        }
        s.applySelectAndMask(refinement, output: .selection)
        #expect(s.document.selection == nil)
        #expect(!s.history.canUndo)
    }

    @Test func outputToSelectionIsOneUndoableStep() {
        let (s, _) = session()
        let before = s.document.selection
        s.applySelectAndMask(refinement, output: .selection)
        let refined = try! #require(s.document.selection)
        #expect(!refined.isHardEdged)
        s.undo()
        #expect(s.document.selection == before)
    }

    @Test func outputToLayerMaskReplacesTheMaskAndDeselects() {
        let (s, id) = session()
        s.applySelectAndMask(refinement, output: .layerMask)
        let mask = try! #require(s.document.layer(id)?.mask)
        #expect(mask.coverage(atDocument: IntPoint(x: 40, y: 30)) == 1)
        #expect(mask.coverage(atDocument: IntPoint(x: 2, y: 2)) == 0)
        #expect(s.document.selection == nil)
        s.undo()
        #expect(s.document.layer(id)?.mask == nil)
        #expect(s.document.selection != nil)
    }

    @Test func newLayerOutputsHideTheSourceInOneStep() {
        for output in [SelectAndMaskOutput.newLayer, .newLayerWithMask] {
            let (s, id) = session()
            let count = s.document.layers.count
            s.applySelectAndMask(refinement, output: output)
            #expect(s.document.layers.count == count + 1)
            #expect(s.document.layer(id)?.isVisible == false)
            #expect(s.document.activeLayerID != id)
            #expect(s.document.selection == nil)
            if output == .newLayerWithMask { #expect(s.document.activeLayer?.mask != nil) }
            s.undo()
            #expect(s.document.layers.count == count)
            #expect(s.document.layer(id)?.isVisible == true)
        }
    }

    @Test(arguments: [ColorMode.rgb, .grayscale, .lab])
    func exact16NewLayerMatchesLayerViaCopy(mode: ColorMode) throws {
        let full = IntPoint(x: 7, y: 5)
        let partial = IntPoint(x: 8, y: 5)
        let hidden = IntPoint(x: 9, y: 5)
        let words: SIMD4<UInt16> = mode == .grayscale ? SIMD4(14839, 14839, 14839, 30215) :
            SIMD4(14839, 62713, 951, 30215)
        var raster = RasterContent(format: .rgba16u, at: IntPoint(x: 8, y: 5))
        raster.editExact16(in: IntRect(x: 7, y: 5, width: 3, height: 1)) { point, _ in
            point == hidden ? SIMD4(words.x, words.y, words.z, 0) : words
        }
        let layer = Layer(name: "Exact", content: .pixels(raster))
        let profile: WorkingColorProfile = mode == .grayscale ? .genericGray() : .sRGB
        var document = Document(size: size, workingProfile: profile, pixelFormat: .rgba16u, layers: [layer])
        document.colorMode = mode
        var mask = GrayBuffer(size: size)
        mask[full.x, full.y] = 255
        mask[partial.x, partial.y] = 111
        mask[hidden.x, hidden.y] = 255
        let original = Selection(mask: mask)
        let adjustment = SelectionRefinement(shiftEdge: 0.25)
        let refined = SelectionOps.refine(original, adjustment)
        let coverage = refined.mask[partial.x, partial.y]
        try #require(coverage > 0 && coverage < 255 && coverage != 111)

        document.selection = refined
        let viaCopy = makeSession(document)
        viaCopy.layerVia(cut: false)
        let reference = try #require(viaCopy.document.activeLayer?.raster)
        #expect(reference.exact16Pixel(at: full) == words)
        #expect(reference.exact16Pixel(at: partial) ==
                SIMD4(words.x, words.y, words.z, UInt16((UInt32(words.w) * UInt32(coverage) + 127) / 255)))
        #expect(reference.exact16Pixel(at: hidden) == SIMD4(words.x, words.y, words.z, 0))

        document.selection = original
        let s = makeSession(document)
        try #require(s.selectAndMaskReason(.newLayer, in: s.document) == nil)
        s.applySelectAndMask(adjustment, output: .newLayer)
        let result = try #require(s.document.activeLayer?.raster)
        #expect(result.surface.format == .rgba16u)
        #expect(result.offset == reference.offset)
        #expect(Set(result.surface.tiles.keys) == Set(reference.surface.tiles.keys))
        for (coordinate, tile) in reference.surface.tiles {
            let copy = try #require(result.surface.tiles[coordinate])
            #expect(tile.withUnsafeBytes { expected in copy.withUnsafeBytes { $0.elementsEqual(expected) } })
        }
        #expect(s.document.activeLayerID != layer.id)
        #expect(s.document.layer(layer.id)?.isVisible == false)
        #expect(s.document.selection == nil)
        s.undo()
        #expect(s.history.currentIndex == 0)
        #expect(s.document.activeLayerID == layer.id)
        #expect(s.document.layer(layer.id)?.isVisible == true)
        #expect(s.document.selection == original)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale], [false, true])
    func float32LayerViaCopyKeepsPixelBits(mode: ColorMode, selected: Bool) throws {
        let (s, layer, pixel) = float32Session(mode: mode, selected: selected)
        s.layerVia(cut: false)
        try checkFloat32Copy(in: s, source: layer, pixel: pixel, selected: selected)
        #expect(s.document.layer(layer.id)?.isVisible == true)
        #expect((s.document.selection != nil) == selected)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale])
    func float32NewLayerKeepsRefinedPixelBits(mode: ColorMode) throws {
        let (s, layer, pixel) = float32Session(mode: mode, selected: true)
        let original = try #require(s.document.selection)
        let adjustment = SelectionRefinement(shiftEdge: 0.25)
        let coverage = SelectionOps.refine(original, adjustment).mask[8, 5]
        s.applySelectAndMask(adjustment, output: .newLayer)
        try checkFloat32Copy(in: s, source: layer, pixel: pixel, selected: true, coverage: coverage)
        #expect(s.document.layer(layer.id)?.isVisible == false)
        #expect(s.document.selection == nil)
        s.undo()
        #expect(s.history.currentIndex == 0)
        #expect(s.document.activeLayerID == layer.id)
        #expect(s.document.layer(layer.id)?.isVisible == true)
        #expect(s.document.selection == original)
    }

    @Test func float32LayerViaCutClearsTheSelectedSourceAndUndoes() throws {
        let (s, layer, pixel) = float32Session(mode: .rgb, selected: true)
        s.layerVia(cut: true)
        try checkFloat32Copy(in: s, source: layer, pixel: pixel, selected: true)
        let remaining = try #require(s.document.layer(layer.id)?.raster)
        #expect(remaining.pixel(atDocument: IntPoint(x: 7, y: 5)) == .zero)
        #expect(bits(remaining.pixel(atDocument: IntPoint(x: 8, y: 5))) == bits(pixel * (1 - Float(111) / 255)))
        #expect(bits(remaining.pixel(atDocument: IntPoint(x: 9, y: 5))) == bits(pixel))
        s.undo()
        #expect(s.history.currentIndex == 0)
        let restored = try #require(s.document.activeLayer?.raster)
        #expect(bits(restored.pixel(atDocument: IntPoint(x: 7, y: 5))) == bits(pixel))
        #expect(bits(restored.pixel(atDocument: IntPoint(x: 8, y: 5))) == bits(pixel))
    }

    @Test func emptyRefinementKeepsTheSourceAndReportsNoPixels() {
        let (s, layer, _) = float32Session(mode: .rgb, selected: false)
        var mask = GrayBuffer(size: size)
        mask[7, 5] = 1
        let original = Selection(mask: mask)
        s.setSelection(original, name: "Select")
        s.applySelectAndMask(SelectionRefinement(contrast: 1), output: .newLayer)
        #expect(s.statusMessage == "The refined selection holds no pixels of “Extended”.")
        #expect(s.history.currentIndex == 1)
        #expect(s.document.selection == original)
        #expect(s.document.activeLayerID == layer.id)
        #expect(s.document.activeLayer?.isVisible == true)
    }

    @Test func nativeCMYKRefusesNewLayerWithItsReason() throws {
        var document = Document(size: size, inkFormat: .cmyk16, profile: try CMYKProfile.generic())
        document.selection = Selection.all(size)
        let s = makeSession(document)
        let reason = "Clipboard image editing is unavailable for native CMYK plates."
        #expect(s.selectAndMaskReason(.newLayer, in: s.document) == reason)
        s.applySelectAndMask(refinement, output: .newLayer)
        #expect(s.statusMessage == reason)
        #expect(!s.history.canUndo)
    }

    @Test func float32CopySharesWholeTilesAndLeavesTransparentTilesEmpty() throws {
        let canvas = IntSize(width: 800, height: 256)
        let visible: SIMD4<Float> = SIMD4(100001.125, -0.314159, 2.183471, 0.871231)
        var raster = RasterContent(format: .rgba32f, at: IntPoint(x: 12, y: 0))
        raster.surface.fill(premultiplied: visible, in: IntRect(x: 0, y: 0, width: Tile.size, height: Tile.size))
        raster.surface.fill(premultiplied: SIMD4(2, 3, 4, 0), in: IntRect(x: 600, y: 0, width: 1, height: 1))
        let source = Layer(name: "Sparse", content: .pixels(raster))
        var document = Document(size: canvas, pixelFormat: .rgba32f, layers: [source])
        document.selection = Selection.all(canvas)
        let s = makeSession(document)
        s.layerVia(cut: false)
        let result = try #require(s.document.activeLayer?.raster)
        #expect(result.surface.tiles.count == 1)
        #expect(result.offset == raster.offset)
        let coord = TileCoord(x: 0, y: 0)
        let shared = try #require(result.surface.tiles[coord]?.storage)
        #expect(shared === raster.surface.tiles[coord]?.storage)
        #expect(bits(result.pixel(atDocument: IntPoint(x: 612, y: 0))) == .zero)
    }

    @Test func float32DocumentWidensAnEightBitLayerDirectly() throws {
        let area = IntRect(x: 6, y: 7, width: 1, height: 1)
        var raster = RasterContent(format: .rgba8)
        raster.surface.fill(premultiplied: SIMD4(0.07, 0.12, 0.001, 0.19), in: area)
        let layer = Layer(name: "8-bit", content: .pixels(raster))
        var document = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
        document.selection = Selection(rect: area, canvas: size)
        let s = makeSession(document)
        s.layerVia(cut: false)
        let result = try #require(s.document.activeLayer?.raster)
        #expect(result.surface.format == .rgba32f)
        #expect(bits(result.pixel(atDocument: area.origin)) == bits(raster.pixel(atDocument: area.origin)))
    }

    @Test func float32CopyWithoutSelectionLeavesATransparentLayerSparse() throws {
        var raster = RasterContent(format: .rgba32f)
        raster.surface.fill(premultiplied: SIMD4(2, 3, 4, 0), in: IntRect(x: 0, y: 0, width: 1, height: 1))
        let source = Layer(name: "Transparent", content: .pixels(raster))
        let s = makeSession(Document(size: size, pixelFormat: .rgba32f, layers: [source]))
        s.layerVia(cut: false)
        let result = try #require(s.document.activeLayer?.raster)
        #expect(s.document.activeLayerID != source.id)
        #expect(result.surface.isEmpty)
    }

    @Test func eightBitNewLayerMatchesTheLegacyBufferByteForByte() throws {
        let origin = IntPoint(x: 6, y: 8)
        var raster = RasterContent(format: .rgba8, at: origin)
        let local = IntRect(x: 0, y: 0, width: 25, height: 25)
        raster.surface.fill(premultiplied: SIMD4(0.07, 0.12, 0.001, 0.19), in: local)
        let layer = Layer(name: "8-bit", content: .pixels(raster))
        let selection = Selection(rect: IntRect(x: 4, y: 6, width: 28, height: 26), canvas: size)
        let refined = SelectionOps.refine(selection, refinement)
        let legacy = try #require(PixelOps.copy(raster, canvas: size, selection: refined))
        let expected = RasterContent(buffer: legacy.buffer, at: legacy.origin, format: .rgba8)
        var document = Document(size: size, pixelFormat: .rgba8, layers: [layer])
        document.selection = selection
        let s = makeSession(document)
        s.applySelectAndMask(refinement, output: .newLayer)
        let result = try #require(s.document.activeLayer?.raster)
        #expect(result.surface.format == expected.surface.format)
        #expect(result.offset == expected.offset)
        #expect(Set(result.surface.tiles.keys) == Set(expected.surface.tiles.keys))
        for (coordinate, tile) in expected.surface.tiles {
            let copy = try #require(result.surface.tiles[coordinate])
            #expect(tile.withUnsafeBytes { expected in copy.withUnsafeBytes { $0.elementsEqual(expected) } })
        }
    }

    private func float32Session(mode: ColorMode, selected: Bool) -> (EditorSession, Layer, SIMD4<Float>) {
        let value: Float = 100001.125
        let pixel = mode == .grayscale ? SIMD4(value, value, value, 0.871231) :
            SIMD4(value, -0.314159, 2.183471, 0.871231)
        var raster = RasterContent(format: .rgba32f, at: IntPoint(x: 8, y: 5))
        raster.surface.fill(premultiplied: pixel, in: IntRect(x: -1, y: 0, width: 3, height: 1))
        let layer = Layer(name: "Extended", content: .pixels(raster))
        var document = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
        document.colorMode = mode
        if selected {
            var mask = GrayBuffer(size: size)
            mask[7, 5] = 255
            mask[8, 5] = 111
            mask[70, 50] = 255
            document.selection = Selection(mask: mask)
        }
        return (makeSession(document), layer, pixel)
    }

    private func checkFloat32Copy(in s: EditorSession, source: Layer, pixel: SIMD4<Float>,
                                  selected: Bool, coverage: UInt8 = 111) throws {
        #expect(s.document.activeLayerID != source.id)
        #expect(s.history.currentIndex == 1)
        let result = try #require(s.document.activeLayer?.raster)
        #expect(result.surface.format == .rgba32f)
        #expect(bits(result.pixel(atDocument: IntPoint(x: 7, y: 5))) == bits(pixel))
        let weighted = selected ? pixel * (Float(coverage) / 255) : pixel
        #expect(bits(result.pixel(atDocument: IntPoint(x: 8, y: 5))) == bits(weighted))
        #expect(bits(result.pixel(atDocument: IntPoint(x: 9, y: 5))) == bits(selected ? .zero : pixel))
        #expect(bits(result.pixel(atDocument: IntPoint(x: 70, y: 50))) == .zero)
    }

    private func bits(_ pixel: SIMD4<Float>) -> SIMD4<UInt32> {
        SIMD4(pixel.x.bitPattern, pixel.y.bitPattern, pixel.z.bitPattern, pixel.w.bitPattern)
    }

    @Test func freeTransformCheckboxFollowsThePendingTransform() {
        let (s, _) = session(selection: false)
        #expect(!s.isFreeTransforming)
        SelectionTools.beginFreeTransform(s)
        #expect(s.isFreeTransforming)
        s.endPendingToolEdits()
        #expect(!s.isFreeTransforming)
        SelectionTools.beginFreeTransform(s)
        #expect(s.isFreeTransforming)
        s.activeTool.cancelPending(s)
        #expect(!s.isFreeTransforming)
    }
}
