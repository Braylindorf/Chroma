// Demanding documents for the responsiveness probe, built with the public model API (same shape as
// ResourceBenchmarks' "complex" project: 24 MP, 31 layers).
import ChromaCore
import ChromaTools
import Foundation

nonisolated enum ProbeDocuments {
    /// A 6000 × 4000 poster: photo, two groups of ten painted layers (masks, clipping, blend modes),
    /// four adjustment layers, two styled type layers, a styled shape and a top paint layer.
    static func poster(format: PixelFormat = .rgba8) -> Document {
        let size = IntSize(width: 6000, height: 4000)
        var d = Document(size: size, pixelFormat: format, layers: [photo(size, format: format)])
        var kids: [Layer] = []
        for i in 0..<10 { kids.append(painted(size, coverage: 0.25, seed: UInt64(100 + i), format: format)) }
        var g1 = Layer.group("Collage A", children: kids)
        g1.mask = LayerMask(size: size)
        d.layers.append(g1)
        var kids2: [Layer] = []
        for i in 0..<10 {
            var l = painted(size, coverage: 0.25, seed: UInt64(200 + i), format: format)
            if i % 3 == 1 { l.isClippingMask = true }
            if i.isMultiple(of: 3) { l.blendMode = [.multiply, .screen, .overlay, .softLight][i / 3] }
            kids2.append(l)
        }
        d.layers.append(Layer.group("Collage B", children: kids2))
        for a in [Adjustment.curves(CurvesParams()), .hueSaturation(HueSaturationParams()), .levels(LevelsParams()),
                  .colorBalance(ColorBalanceParams())] {
            d.layers.append(Layer(name: a.kind.displayName, content: .adjustment(a)))
        }
        d.layers.append(text("NIGHT MARKET", in: d, size: 420, shadow: true))
        d.layers.append(text("Saturday · 7 pm", in: d, size: 160, shadow: false))
        d.layers.append(shape(in: d))
        d.layers.append(painted(size, coverage: 0.2, seed: 300, format: format))
        d.activeLayerID = d.layers.last?.id
        return d
    }

    static func photo(_ size: IntSize, format: PixelFormat) -> Layer {
        var buf = PixelBuffer(size: size)
        var rng = SplitMix64(seed: 7)
        buf.data.withUnsafeMutableBufferPointer { p in
            for y in 0..<size.height {
                let fy = Float(y) / Float(size.height)
                let wave = 0.3 * sinf(fy * 6) * 0.5
                for x in 0..<size.width {
                    let fx = Float(x) / Float(size.width)
                    let n = Float(rng.next() & 0xFF) / 255 * 0.04
                    let i = (y * size.width + x) * 4
                    p[i] = Float16(0.25 + 0.5 * fx + n)
                    p[i + 1] = Float16(0.35 + wave + n)
                    p[i + 2] = Float16(0.6 - 0.3 * fy + n)
                    p[i + 3] = 1
                }
            }
        }
        var l = Layer.pixels("Photo", buffer: buf, format: format)
        l.locks = [.position]
        return l
    }

    static func painted(_ size: IntSize, coverage: Double, seed: UInt64, format: PixelFormat) -> Layer {
        var rng = SplitMix64(seed: seed)
        let w = Int(Double(size.width) * coverage.squareRoot()), h = Int(Double(size.height) * coverage.squareRoot())
        let ox = Int(rng.next() % UInt64(max(1, size.width - w))), oy = Int(rng.next() % UInt64(max(1, size.height - h)))
        var buf = PixelBuffer(width: w, height: h)
        let r = Float(rng.next() & 0xFF) / 255, g = Float(rng.next() & 0xFF) / 255, b = Float(rng.next() & 0xFF) / 255
        buf.data.withUnsafeMutableBufferPointer { p in
            for y in 0..<h {
                for x in 0..<w {
                    let dx = Float(x) / Float(w) - 0.5, dy = Float(y) / Float(h) - 0.5
                    let a = max(0, 1 - (dx * dx + dy * dy) * 4) * (0.85 + Float(rng.next() & 0x1F) / 255)
                    let i = (y * w + x) * 4
                    p[i] = Float16(r * a); p[i + 1] = Float16(g * a); p[i + 2] = Float16(b * a); p[i + 3] = Float16(min(1, a))
                }
            }
        }
        return Layer.pixels("Paint \(seed)", buffer: buf, at: IntPoint(x: ox, y: oy), format: format)
    }

    static func text(_ s: String, in d: Document, size: Double, shadow: Bool) -> Layer {
        var t = TextContent(string: s, fontName: "HelveticaNeue-Bold", fontSize: size, color: .white,
                            origin: CGPoint(x: Double(d.size.width) * 0.08, y: Double(d.size.height) * 0.12))
        t.tracking = 20
        var l = Layer(name: s, content: .text(t, rendered: TextRenderer.render(t, colorSpace: d.colorSpace)))
        if shadow {
            var style = LayerStyle()
            var ds = DropShadowEffect(); ds.distance = size / 10; ds.size = size / 6; style.dropShadow = ds
            var st = StrokeEffect(); st.size = max(2, size / 40); style.stroke = st
            l.style = style
        }
        return l
    }

    static func shape(in d: Document) -> Layer {
        let w = Double(d.size.width), h = Double(d.size.height)
        var s = ShapeContent(kind: .rectangle(cornerRadius: h / 30), rect: CGRect(x: w * 0.55, y: h * 0.6, width: w * 0.35, height: h * 0.25),
                             fill: RGBA(r: 1, g: 0.8, b: 0.1), stroke: .black, strokeWidth: h / 200)
        s.strokeAlignment = .inside
        var l = Layer(name: "Badge", content: .shape(s, rendered: ShapeRenderer.render(s, colorSpace: d.colorSpace)))
        var style = LayerStyle(); var bevel = BevelEmbossEffect(); bevel.size = h / 150; style.bevelEmboss = bevel
        style.dropShadow = DropShadowEffect()
        l.style = style
        return l
    }

    struct SplitMix64 {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }
}
