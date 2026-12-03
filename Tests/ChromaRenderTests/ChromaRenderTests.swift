import Testing
@testable import ChromaRender
import ChromaCore

@Suite struct MetalSmokeTests {
    @Test func shadersCompileAndCanvasPipelineBuilds() throws {
        let ctx = try MetalContext()
        _ = try ctx.renderPipeline(vertex: "chroma_quad_vertex", fragment: "chroma_canvas_region_fragment", pixelFormat: .rgba16Float)
        _ = try ctx.renderPipeline(vertex: "chroma_quad_vertex", fragment: "chroma_canvas_ants_fragment", pixelFormat: .bgra8Unorm)
    }

    @Test func textureRoundTrip() throws {
        let ctx = MetalContext.shared
        let buf = PixelBuffer(width: 37, height: 19, fill: RGBA(r: 0.2, g: 0.4, b: 0.6, a: 1))
        let tex = try ctx.makeTexture(buf)
        #expect(ctx.readback(tex) == buf)
    }
}
