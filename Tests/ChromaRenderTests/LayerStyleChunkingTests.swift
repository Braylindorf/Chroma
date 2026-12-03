import ChromaCore
@testable import ChromaRender
import Testing

/// Effects must be seamless across the compositor's chunk boundaries (1024 px readback chunks,
/// 2048 px encode chunks) and on canvases larger than one GPU texture.
@Suite struct LayerStyleChunkingTests {
    func styledDocument(width: Int, height: Int, boxX: Int) -> Document {
        var doc = Document(size: IntSize(width: width, height: height), background: .white)
        var layer = Layer.pixels("Box", buffer: PixelBuffer(width: 120, height: 120, fill: RGBA(r: 0, g: 0.4, b: 1)),
                                 at: IntPoint(x: boxX, y: 90))
        var style = LayerStyle()
        var shadow = DropShadowEffect(); shadow.distance = 24; shadow.size = 18; shadow.opacity = 0.8
        style.dropShadow = shadow
        var stroke = StrokeEffect(); stroke.size = 9; stroke.color = RGBA(r: 1, g: 0, b: 0)
        style.stroke = stroke
        var glow = OuterGlowEffect(); glow.size = 30
        style.outerGlow = glow
        layer.style = style
        doc.layers.append(layer)
        return doc
    }

    func maxDifference(_ a: PixelBuffer, _ b: PixelBuffer) -> Float {
        precondition(a.size == b.size)
        var m: Float = 0
        for i in a.data.indices { m = max(m, abs(Float(a.data[i]) - Float(b.data[i]))) }
        return m
    }

    @Test func effectsAreSeamlessAcrossChunkBoundaries() throws {
        // Box straddles x = 1024 (readback chunk) and x = 2048 (encode chunk) boundaries.
        for boxX in [1024 - 60, 2048 - 60] {
            let doc = styledDocument(width: 2600, height: 320, boxX: boxX)
            let compositor = Compositor()
            let flat = compositor.flatten(doc)                         // 1024-px readback chunks
            let display = try Compositor().render(doc)                 // single texture
            MetalContext.shared.queue.makeCommandBuffer().map { $0.commit(); $0.waitUntilCompleted() }
            let viaTexture = MetalContext.shared.readback(display)
            #expect(maxDifference(flat, viaTexture) < 1e-3, "chunked vs single-pass differ near x=\(boxX)")
            // The shadow really is there across the seam.
            let shadowPixel = flat.color(boxX + 60 + 24 / 2, 90 + 120 + 12)
            #expect(shadowPixel.r < 0.95, "drop shadow present below the box near x=\(boxX)")
        }
    }

    @Test func incrementalStyledEditMatchesFullRender() throws {
        var doc = styledDocument(width: 2600, height: 320, boxX: 2048 - 60)
        let compositor = Compositor()
        _ = try compositor.render(doc)
        let id = doc.layers.last!.id
        doc.updateLayer(id) { l in l.withPixels { r in
            r.modify(documentRect: IntRect(x: 2048 - 60, y: 90, width: 30, height: 30)) { $0.fill(.clear) }
        } }
        _ = try compositor.render(doc, dirty: IntRect(x: 2048 - 60, y: 90, width: 30, height: 30))
        let incremental = compositor.flatten(doc)
        let full = Compositor().flatten(doc)
        #expect(maxDifference(incremental, full) < 1e-3)
    }

    @Test func styledLayerOnCanvasBeyondTextureLimit() throws {
        // 17000 px wide: display renders a reduced preview, flatten tiles the composite.
        let doc = styledDocument(width: 17_000, height: 300, boxX: 16_384 - 60)
        let c = Compositor()
        let strip = try c.sample(doc, in: IntRect(x: 16_384 - 200, y: 0, width: 500, height: 300))
        // Strip starts at x = 16184; the box's left edge is at 16324 (strip x 140), so the 9-px
        // outside stroke covers strip x 131…139.
        let p = strip.color(135, 150)
        #expect(strip.color(160, 150).b > 0.9, "box fill inside")
        #expect(p.r > 0.9 && p.g < 0.2, "stroke drawn across the 16384 boundary: \(p)")
        _ = try c.thumbnail(doc, maxDimension: 512)
    }
}
