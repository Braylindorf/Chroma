import ChromaCore
@testable import ChromaTools
import Testing

@Suite struct Exact16MagneticTraceTests {
    @Test func sobelRetainsAnEdgeBelowOneByteCode() throws {
        let region = IntRect(x: 302, y: 77, width: 16, height: 9)
        var raster = RasterContent(format: .rgba16u, at: region.origin)
        raster.editExact16(in: region) { p, _ in
            let gray: UInt16 = p.x < 310 ? 50001 : 50003
            return SIMD4(gray, gray, gray, .max)
        }
        let edges = try #require(MagneticEdges(raster: raster, region: region, maxDimension: 112))
        let expected = 2.0 / 65535
        for x in 0..<region.width {
            let value = Double(edges.magnitude[4 * region.width + x])
            #expect(abs(value - (x == 7 || x == 8 ? expected : 0)) < 1e-6)
        }
    }
}
