import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

@MainActor @Suite(.serialized) struct Exact16ContentAwareTests {
    private let hole = IntRect(x: 18, y: 18, width: 14, height: 12)
    private let probe = IntPoint(x: 23, y: 23)
    private let hidden = IntPoint(x: 42, y: 23)
    private let lowAlpha = IntPoint(x: 43, y: 23)
    private let donor = SIMD4<UInt16>(15373, 23621, 34987, 65533)
    private let defect = SIMD4<UInt16>(57197, 43327, 36019, 65535)
    private let hiddenWords = SIMD4<UInt16>(92, 311, 65377, 0)
    private let lowAlphaWords = SIMD4<UInt16>(32732, 12467, 55737, 1)

    enum Repair: CaseIterable { case fill, remove, normalPatch, contentAwarePatch }

    @Test(arguments: Repair.allCases)
    func repairBlendsNativeWordsAndPreservesNeighbors(_ repair: Repair) throws {
        // Keep low-alpha samples outside the intended write on the edited tile.
        let s = makeSession(feather: repair == .fill ? 193 : 255, selected: repair != .remove)
        let before = try #require(s.document.activeLayer?.raster)
        let initial = s.history.current.id
        switch repair {
        case .fill:
            s.fillSelectionContentAware()
            #expect(s.contentAwareProgress == "Content-Aware Fill")
        case .remove:
            s.setActiveTool(.remove)
            s.options.contentAware.removeDiameter = 22
            drag(s, from: probe, to: probe)
        case .normalPatch, .contentAwarePatch:
            s.setActiveTool(.patch)
            s.options.contentAware.patchMode = repair == .normalPatch ? .normal : .contentAware
            drag(s, from: probe, to: IntPoint(x: 68, y: probe.y))
        }
        s.endPendingToolEdits()
        #expect(s.history.entries.count == 2, Comment(rawValue: s.statusMessage ?? ""))
        let after = try #require(s.document.activeLayer?.raster)
        let expected = mix(defect, donor, coverage: repair == .fill ? 193.0 / 255 : 1)
        compare(try #require(after.exact16Pixel(at: probe)), expected)
        try checkPreserved(before, after)
        s.undo()
        #expect(s.history.current.id == initial)
        #expect(s.document.activeLayer?.raster?.exact16Pixel(at: probe) == defect)
        s.redo()
        #expect(s.document.activeLayer?.raster?.exact16Pixel(at: probe) == after.exact16Pixel(at: probe))
    }

    @Test func overlappingMoveUsesReconstructedBackdropBeforeAnyEncoding() throws {
        let coverage: UInt8 = 193
        let s = makeSession(feather: coverage)
        s.setActiveTool(.contentAwareMove)
        s.options.contentAware.structure = 7
        let before = try #require(s.document.activeLayer?.raster)
        let shift = IntPoint(x: 7, y: 0)
        drag(s, from: probe, to: probe + shift)
        s.endPendingToolEdits()
        #expect(s.history.entries.count == 2, Comment(rawValue: s.statusMessage ?? ""))
        let after = try #require(s.document.activeLayer?.raster)
        // Probe is inside both rectangles and away from the drop fringe. The subject is
        // composited over the inpainted backdrop and the drop is weighted by the selection.
        let overlapping = IntPoint(x: 28, y: 23)
        let w = Double(coverage) / 255
        let subject = associated(defect)
        let fill = subject * (1 - w) + associated(donor) * w
        let composited = subject + fill * (1 - subject.w)
        compare(try #require(after.exact16Pixel(at: overlapping)), encode(fill * (1 - w) + composited * w))
        compare(try #require(after.exact16Pixel(at: probe)), mix(defect, donor, coverage: w))
        try checkPreserved(before, after)
        s.undo()
        #expect(s.document.activeLayer?.raster?.exact16Pixel(at: overlapping) == defect)
        s.redo()
        #expect(s.document.activeLayer?.raster?.exact16Pixel(at: overlapping) == after.exact16Pixel(at: overlapping))
    }

    @Test func removeWritesOffsetWordMaskAndUndoRestoresTheCodes() throws {
        let s = makeSession(feather: 255, wordMask: true, selected: false)
        let original = try #require(s.document.activeLayer?.mask)
        let raster = try #require(s.document.activeLayer?.raster)
        s.paintTarget = .mask
        s.setActiveTool(.remove)
        s.options.contentAware.removeDiameter = 22
        drag(s, from: probe, to: probe)
        s.endPendingToolEdits()
        let edited = try #require(s.document.activeLayer?.mask)
        #expect(s.history.current.name == "Remove", Comment(rawValue: s.statusMessage ?? ""))
        #expect(edited.origin == original.origin)
        #expect(edited.size == original.size)
        #expect(edited.code(atDocument: probe) == 17943)
        #expect(edited.code(atDocument: hidden) == 17943)
        #expect(edited.revision != original.revision)
        #expect(s.document.activeLayer?.raster?.surface.storageRevision == raster.surface.storageRevision)
        s.undo()
        #expect(s.document.activeLayer?.mask?.code(atDocument: probe) == 53007)
        s.redo()
        #expect(s.document.activeLayer?.mask?.code(atDocument: probe) == 17943)
    }

    @Test func cancellingFillKeepsTheCommittedTiles() throws {
        let s = makeSession(feather: 255)
        let before = try #require(s.document.activeLayer?.raster)
        s.fillSelectionContentAware()
        #expect(ContentAwareTools.cancelFill(in: s))
        s.endPendingToolEdits()
        #expect(s.history.entries.count == 1)
        #expect(s.document.activeLayer?.raster?.surface.storageRevision == before.surface.storageRevision)
    }

    private func makeSession(feather: UInt8, wordMask: Bool = false, selected: Bool = true) -> EditorSession {
        let size = IntSize(width: 544, height: 80)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { point, _ in hole.contains(point) ? defect : donor }
        raster.editExact16(in: IntRect(x: hidden.x, y: hidden.y, width: 2, height: 1)) {
            point, _ in point == hidden ? hiddenWords : lowAlphaWords
        }
        var layer = Layer(name: "Texture", content: .pixels(raster))
        if wordMask {
            let origin = IntPoint(x: 8, y: 6)
            var mask = LayerMask(size: .zero)
            mask.origin = origin
            let size = IntSize(width: 112, height: 55)
            var words = GrayMask16(size: size, value: 17943)
            for y in hole.minY..<hole.maxY {
                for x in hole.minX..<hole.maxX {
                    words.data[(y - origin.y) * size.width + x - origin.x] = 53007
                }
            }
            mask.setWordBuffer(words)
            layer.mask = mask
        }
        // An exact layer can be imported into a document with a half-float default.
        var document = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        document.setActiveLayer(layer.id)
        var mask = GrayBuffer(size: size)
        for y in hole.minY..<hole.maxY {
            for x in hole.minX..<hole.maxX { mask[x, y] = feather }
        }
        if selected { document.selection = Selection(mask: mask, nonZeroWithin: hole) }
        let session = EditorSession(document: document, name: "Exact repair", app: AppModel())
        session.options.contentAware.color = 0
        return session
    }

    private func drag(_ s: EditorSession, from: IntPoint, to: IntPoint) {
        let tool = s.activeTool
        tool.mouseDown(ToolEvent(location: from.cgPoint), s)
        tool.mouseDragged(ToolEvent(location: to.cgPoint), s)
        tool.mouseUp(ToolEvent(location: to.cgPoint), s)
    }

    private func checkPreserved(_ before: RasterContent, _ after: RasterContent) throws {
        #expect(after.exact16Pixel(at: hidden) == hiddenWords)
        #expect(after.exact16Pixel(at: lowAlpha) == lowAlphaWords)
        let tile = TileCoord(x: 1, y: 0)
        let untouched = try #require(before.surface.tiles[tile])
        #expect(after.surface.tiles[tile]?.version == untouched.version)
        #expect(after.surface.tiles[tile]?.storage === untouched.storage)
    }

    private func associated(_ words: SIMD4<UInt16>) -> SIMD4<Double> {
        let c = SIMD4<Double>(words) / 65535
        return c * SIMD4(c.w, c.w, c.w, 1)
    }

    private func encode(_ value: SIMD4<Double>) -> SIMD4<UInt16> {
        let c = value * SIMD4(1 / value.w, 1 / value.w, 1 / value.w, 1)
        return SIMD4<UInt16>(clamping: SIMD4<Int>((c * 65535).rounded(.toNearestOrAwayFromZero)))
    }

    private func mix(_ original: SIMD4<UInt16>, _ donor: SIMD4<UInt16>, coverage: Double) -> SIMD4<UInt16> {
        encode(associated(original) * (1 - coverage) + associated(donor) * coverage)
    }

    private func compare(_ actual: SIMD4<UInt16>, _ expected: SIMD4<UInt16>) {
        for channel in 0..<4 { #expect(abs(Int(actual[channel]) - Int(expected[channel])) <= 1) }
    }
}
