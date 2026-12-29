import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16MergeTests {
    @Test(arguments: [ColorMode.rgb, .lab], [false, true])
    func mergeCompositesOnlyTheChangedCoverageAndRetainsTheDestination(mode: ColorMode, visible: Bool) throws {
        let size = IntSize(width: 540, height: 7)
        let edit = IntPoint(x: 11, y: 2)
        let neighbor = IntPoint(x: 12, y: 2)
        let hidden = IntPoint(x: 13, y: 2)
        let outside = IntPoint(x: 301, y: 2)
        let behind = SIMD4<UInt16>(41903, 63137, 8131, 12737)
        let low = SIMD4<UInt16>(11981, 62287, 2751, 1)
        let clear = SIMD4<UInt16>(56117, 52331, 9337, 0)
        let front = SIMD4<UInt16>(64001, 9181, 55113, 31137)
        let one = IntSize(width: 1, height: 1)
        var lower = RasterContent(format: .rgba16u, at: IntPoint(x: -7, y: 0))
        for (p, w) in [(edit, behind), (neighbor, low), (hidden, clear), (outside, low)] {
            lower.editExact16(in: IntRect(origin: p, size: one)) { _, _ in w }
        }
        var upper = RasterContent(format: .rgba16u)
        upper.editExact16(in: IntRect(origin: edit, size: one)) { _, _ in front }
        let base = Layer(name: "Base", content: .pixels(lower))
        var top = Layer(name: "Top", content: .pixels(upper))
        top.opacity = 0.69327
        var document = Document(size: size, pixelFormat: .rgba16f, layers: [base, top])
        document.colorMode = mode
        document.setActiveLayer(top.id)
        let defaults = TestDefaults.make(#function)
        let session = EditorSession(document: document, name: "Merge", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
        if visible {
            #expect(session.availability.mergeVisible == nil)
            session.mergeVisible()
        } else {
            #expect(session.availability.mergeDown == nil)
            session.mergeDown()
        }
        #expect(session.document.layers.count == 1)
        #expect(session.document.activeLayerID == base.id)
        let merged = try #require(session.document.activeLayer?.raster)
        let alpha = Double(front.w) / 65535 * Double(top.opacity)
        let retained = Double(behind.w) / 65535 * (1 - alpha)
        let actual = try #require(merged.exact16Pixel(at: edit))
        for c in 0..<3 {
            let expected = (Double(front[c]) * alpha + Double(behind[c]) * retained) / (alpha + retained)
            #expect(abs(Int(actual[c]) - Int(expected.rounded())) <= 1)
        }
        #expect(abs(Int(actual.w) - Int(((alpha + retained) * 65535).rounded())) <= 1)
        #expect(merged.exact16Pixel(at: neighbor) == low)
        #expect(merged.exact16Pixel(at: hidden) == clear)
        let tile = TileCoord(x: 1, y: 0)
        #expect(merged.surface.tiles[tile]?.storage === lower.surface.tiles[tile]?.storage)
        #expect(merged.surface.tiles[tile]?.version == lower.surface.tiles[tile]?.version)
        session.undo()
        #expect(session.document.layer(base.id)?.raster?.exact16Pixel(at: edit) == behind)
        #expect(session.document.layer(top.id)?.raster?.exact16Pixel(at: edit) == front)
    }
}
