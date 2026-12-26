import ChromaCore
@testable import ChromaRender
import Testing

@Suite struct NestedRenderingTests {
    @Test func nestedRedrawsTrackGroupEditsAndFollowingSiblings() throws {
        let size = IntSize(width: 8, height: 8)
        let paint = Layer.pixels("Paint", buffer: PixelBuffer(width: 4, height: 4, fill: .white))
        let group = Layer.group("Parent", children: [.group("Inner", children: [paint])])
        var document = Document(size: size, layers: [group, .pixels("Top")])
        let compositor = Compositor()
        func compare() throws {
            let result = try compositor.render(document)
            let fresh = Compositor()
            let expected = try fresh.render(document)
            _ = fresh.flatten(document)
            #expect(compositor.context.readback(result) == fresh.context.readback(expected))
        }
        try compare()
        try compare()
        document.updateLayer(paint.id) {
            $0.withRaster { $0.write(PixelBuffer(width: 1, height: 1, fill: .black), atDocument: .zero) }
        }
        try compare()
        document.layers[0].isVisible = false
        try compare()
        document.updateLayer(paint.id) { $0.opacity = 0.25 }
        document.layers[0].isVisible = true
        try compare()
        document.layers[1] = Layer(name: "Top", content: .solidColor(.black))
        try compare()
        document.layers.removeLast()
        try compare()
        document.layers[0].withChildren { $0.append(Layer(name: "Child", content: .solidColor(.white))) }
        try compare()
    }

    @Test func fullRedrawAcceptsTheGroupLimitAndRefusesOneMore() async throws {
        try await Task.detached {
            let image = PixelBuffer(width: 4, height: 4, fill: .white)
            var layer = Layer.pixels("Ink", buffer: image)
            for _ in 0..<255 { layer = .group("Group", children: [layer]) }
            var document = Document(size: image.size, layers: [layer])
            let compositor = Compositor()
            let texture = try compositor.render(document)
            _ = compositor.flatten(document)
            #expect(compositor.context.readback(texture) == image)
            document.layers = [.group("Outer", children: [layer])]
            #expect(throws: (any Error).self) { try compositor.render(document) }
        }.value
    }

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
