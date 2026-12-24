import ChromaCore
@testable import ChromaRender
import Testing

@Suite struct NestedRenderingTests {
    @Test(arguments: [4, 25, 255])
    func backgroundPanelsAndSampledEditsKeepTheNestedPixels(depth: Int) async throws {
        try await Task.detached {
            let image = PixelBuffer(width: 8, height: 8, fill: .white)
            func document(_ format: PixelFormat) -> Document {
                var layer = Layer.pixels("Ink", buffer: image, format: format)
                for _ in 0..<depth { layer = .group("Group", children: [layer]) }
                return Document(size: image.size, pixelFormat: format, layers: [layer])
            }
            let renderer = Compositor()
            let doc = document(.rgba8)
            let panel = try renderer.panelPreview(doc, maxDimension: 4)
            #expect(panel.encoded.pixel(0, 0).w == 1)
            let second = try renderer.panelPreview(doc, maxDimension: 4)
            #expect(second.encoded == panel.encoded)
            let guide = try renderer.foregroundAnalysisImage(doc, in: doc.bounds, maxDimension: 4)
            #expect(guide.image.width == 4 && guide.region == doc.bounds)
            let sample = try renderer.samplePrecise(document(.rgba32f), in: doc.bounds)
            #expect(sample.colors.first == SIMD4<Float>(repeating: 1))
            let exact = try renderer.rasterizingExact16(document(.rgba16u))
            #expect(exact.pixel(atDocument: .zero).w == 1)
        }.value
    }
}
