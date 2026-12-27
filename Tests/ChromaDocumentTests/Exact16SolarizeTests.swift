import ChromaCore
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16SolarizeTests {
    @Test func solarizeUsesStraightDeviceColorAndKeepsTheOriginalAlpha() throws {
        let size = IntSize(width: 540, height: 16)
        let point = IntPoint(x: 10, y: 4)
        let unselected = IntPoint(x: 11, y: 4)
        let hiddenPoint = IntPoint(x: 12, y: 4)
        let hidden = SIMD4<UInt16>(50111, 60988, 31119, 0)
        let far = IntPoint(x: 300, y: 4)
        let low = SIMD4<UInt16>(49639, 30997, 61031, 3)
        var raster = RasterContent(format: .rgba16u)
        for p in [point, unselected, hiddenPoint, far] {
            raster.editExact16(in: IntRect(origin: p, size: IntSize(width: 1, height: 1))) { _, _ in
                p == hiddenPoint ? hidden : low
            }
        }
        let coord = TileCoord(x: 1, y: 0)
        let tile = try #require(raster.surface.tiles[coord])
        var mask = GrayBuffer(size: size)
        mask[point.x, point.y] = 143
        mask[hiddenPoint.x, hiddenPoint.y] = 255
        var document = Document(size: size, pixelFormat: .rgba16f,
                                layers: [Layer(name: "Exact", content: .pixels(raster))])
        document.selection = Selection(mask: mask)
        let session = EditorSession(document: document, name: "Solarize", app: AppModel())
        #expect(session.filterReason(.solarize, observed: true) == nil)
        session.runFilter(.solarize)
        let result = try #require(session.document.activeLayer?.raster)
        let actual = try #require(result.exact16Pixel(at: point))
        for channel in 0..<3 {
            let original = Double(low[channel])
            let candidate = min(original, 65535 - original)
            let expected = (original + (candidate - original) * (143.0 / 255)).rounded()
            #expect(abs(Int(actual[channel]) - Int(expected)) <= 1)
        }
        #expect(actual.w == low.w)
        #expect(result.exact16Pixel(at: unselected) == low)
        #expect(result.exact16Pixel(at: hiddenPoint) == hidden)
        #expect(result.surface.tiles[coord]?.storage === tile.storage)
        #expect(result.surface.tiles[coord]?.version == tile.version)
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: point) == low)
    }
}
