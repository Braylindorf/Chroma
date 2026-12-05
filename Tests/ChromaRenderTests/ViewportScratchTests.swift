import ChromaCore
import CoreGraphics
import Metal
import Testing
@testable import ChromaRender

@Test(arguments: ["legacy", "metal4"])
func viewportChunksReuseWordEffectScratch(backend: String) throws {
    if backend == "metal4", MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) != true { return }
    let context = try MetalContext(frameBackend: backend)
    #expect((context.metal4Frames != nil) == (backend == "metal4"))

    func measure(width: Int) throws -> Int {
        let size = IntSize(width: width, height: 512)
        let viewSize = CGSize(width: width, height: size.height)
        let pixels = PixelBuffer(width: size.width, height: size.height, fill: .white)
        var paint = Layer.pixels("Paint", buffer: pixels, format: .rgba16u)
        var style = LayerStyle()
        style.dropShadow = DropShadowEffect()
        style.stroke = StrokeEffect()
        paint.style = style
        let document = Document(size: size, pixelFormat: .rgba16u, layers: [paint])
        let renderer = Compositor(context: context)
        let frame = try renderer.measureViewportFrame(document, viewport: .fit(size, in: viewSize),
                                                      viewSize: viewSize, dirty: nil)
        #expect(frame.isFinal)
        return frame.scratchTextureBytes
    }

    // These viewports encode one and two 512×512 chunks with the same scratch shapes.
    let oneChunk = try measure(width: 512)
    let twoChunks = try measure(width: 1024)
    #expect(oneChunk > 0)
    #expect(twoChunks == oneChunk)
}
