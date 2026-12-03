import ChromaCore
import ChromaRender
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16DesaturateTests {
    @Test func desaturateUsesStraightLightnessAndRetainsNativeAlpha() throws {
        let size = IntSize(width: 540, height: 12)
        let point = IntPoint(x: 7, y: 4)
        let neighbor = IntPoint(x: 8, y: 4)
        let hiddenPoint = IntPoint(x: 9, y: 4)
        let far = IntPoint(x: 300, y: 4)
        let sample = SIMD4<UInt16>(20171, 64093, 42031, 1)
        let hidden = SIMD4<UInt16>(61233, 27351, 16913, 0)
        var raster = RasterContent(format: .rgba16u)
        for p in [point, neighbor, hiddenPoint, far] {
            raster.editExact16(in: IntRect(origin: p, size: IntSize(width: 1, height: 1))) { _, _ in
                p == hiddenPoint ? hidden : sample
            }
        }
        let coord = TileCoord(x: 1, y: 0)
        let original = try #require(raster.surface.tiles[coord])
        let half = Layer.pixels("Half", format: .rgba16f)
        let exact = Layer(name: "Exact", content: .pixels(raster))
        var document = Document(size: size, pixelFormat: .rgba16f, layers: [half, exact])
        var mask = GrayBuffer(size: size)
        mask[point.x, point.y] = 183
        mask[hiddenPoint.x, hiddenPoint.y] = 255
        document.selection = Selection(mask: mask)
        document.setActiveLayer(exact.id)
        let session = EditorSession(document: document, name: "Desaturate", app: AppModel())
        #expect(session.adjustmentReason(.desaturate, observed: true) == nil)
        session.runAdjustment(.desaturate)
        let result = try #require(session.document.activeLayer?.raster)
        let actual = try #require(result.exact16Pixel(at: point))
        let lightness = (Double(sample.x) + Double(sample.y)) * 0.5
        for channel in 0..<3 {
            let value = Double(sample[channel])
            let expected = value + (lightness - value) * (183.0 / 255)
            #expect(abs(Int(actual[channel]) - Int(expected.rounded())) <= 1)
        }
        #expect(actual.w == sample.w)
        #expect(result.exact16Pixel(at: neighbor) == sample)
        #expect(result.exact16Pixel(at: hiddenPoint) == hidden)
        #expect(result.surface.tiles[coord]?.storage === original.storage)
        #expect(result.surface.tiles[coord]?.version == original.version)
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: point) == sample)
    }
}
