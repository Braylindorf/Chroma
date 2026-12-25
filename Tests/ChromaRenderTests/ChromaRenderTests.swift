import Foundation
import Metal
import Testing
@testable import ChromaRender
import ChromaCore

@Suite struct MetalSmokeTests {
    @Test func shadersCompileAndCanvasPipelineBuilds() throws {
        let ctx = try MetalContext()
        _ = try ctx.renderPipeline(vertex: "chroma_quad_vertex", fragment: "chroma_canvas_region_fragment", pixelFormat: .rgba16Float)
        _ = try ctx.renderPipeline(vertex: "chroma_quad_vertex", fragment: "chroma_canvas_ants_fragment", pixelFormat: .bgra8Unorm)
    }

    @Test func repeatedContextsReuseCompiledLibrary() throws {
        let first = try MetalContext(frameBackend: "legacy")
        let second = try MetalContext(frameBackend: "legacy")
        #expect(first.library === second.library)
    }

    @Test func bundledLibraryRejectsStaleOrCorruptedManifest() throws {
        let ctx = MetalContext.shared
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-shader-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        // Missing files return nil.
        #expect(MetalContext.bundledLibrary(device: ctx.device, source: ShaderSources.complete, resources: temp) == nil)

        // Mismatched source digest or invalid metallib bytes are rejected rather than loaded.
        try "00000000\n00000000\n".write(to: temp.appendingPathComponent("ChromaShaders.sha256"), atomically: true, encoding: .utf8)
        try Data("not-a-metallib".utf8).write(to: temp.appendingPathComponent("ChromaShaders.metallib"))
        #expect(MetalContext.bundledLibrary(device: ctx.device, source: ShaderSources.complete, resources: temp) == nil)
    }

    @Test func textureRoundTrip() throws {
        let ctx = MetalContext.shared
        let buf = PixelBuffer(width: 37, height: 19, fill: RGBA(r: 0.2, g: 0.4, b: 0.6, a: 1))
        let tex = try ctx.makeTexture(buf)
        #expect(ctx.readback(tex) == buf)
    }
}
