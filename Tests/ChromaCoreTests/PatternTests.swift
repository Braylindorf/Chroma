import ChromaCore
import Foundation
import Testing

@Suite struct PatternTests {
    @Test func pixelBufferRoundTripAndWraparoundSampling() {
        var buf = PixelBuffer(width: 2, height: 2)
        buf.setPixel(0, 0, RGBA(r: 1, g: 0, b: 0, a: 1).premultiplied)
        buf.setPixel(1, 0, RGBA(r: 0, g: 1, b: 0, a: 1).premultiplied)
        buf.setPixel(0, 1, RGBA(r: 0, g: 0, b: 1, a: 1).premultiplied)
        buf.setPixel(1, 1, RGBA(r: 1, g: 1, b: 0, a: 0.5).premultiplied)

        let pattern = Pattern(name: "2x2", buffer: buf)
        #expect(pattern.size == IntSize(width: 2, height: 2))
        #expect(!pattern.isEmpty)

        // Exact tiles and positive/negative wraparound
        #expect(pattern.color(atX: 0, y: 0) == RGBA(r: 1, g: 0, b: 0, a: 1))
        #expect(pattern.color(atX: 2, y: 4) == RGBA(r: 1, g: 0, b: 0, a: 1))
        #expect(pattern.color(atX: -2, y: -2) == RGBA(r: 1, g: 0, b: 0, a: 1))
        #expect(pattern.color(atX: -1, y: 0) == RGBA(r: 0, g: 1, b: 0, a: 1))
        #expect(pattern.color(atX: 0, y: -1) == RGBA(r: 0, g: 0, b: 1, a: 1))

        let semi = pattern.color(atX: -1, y: -1)
        #expect(abs(semi.r - 1) < 0.01)
        #expect(abs(semi.g - 1) < 0.01)
        #expect(abs(semi.b - 0) < 0.01)
        #expect(abs(semi.a - 0.5) < 0.01)

        let back = pattern.toPixelBuffer()
        #expect(back.size == buf.size)
        let p = back.pixel(1, 1)
        #expect(abs(p.x - 0.5) < 0.01)
        #expect(abs(p.y - 0.5) < 0.01)
        #expect(abs(p.z - 0) < 0.01)
        #expect(abs(p.w - 0.5) < 0.01)
    }

    @Test func codableRoundTrip() throws {
        let original = Pattern.builtInPresets[0]
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Pattern.self, from: data)
        #expect(decoded == original)
    }

    @Test func builtInPresetsAreValidAndUnique() {
        let presets = Pattern.builtInPresets
        #expect(presets.count >= 8)
        let ids = Set(presets.map(\.id))
        #expect(ids.count == presets.count)
        for p in presets {
            #expect(!p.name.isEmpty)
            #expect(!p.isEmpty)
            #expect(p.makeCGImage() != nil)
        }
    }
}
