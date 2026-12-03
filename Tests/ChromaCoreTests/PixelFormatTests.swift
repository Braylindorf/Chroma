import ChromaCore
import Testing

@Suite struct PixelFormatTests {
    @Test func eightBitRoundTripWithinOneLevel() {
        var buf = PixelBuffer(width: 300, height: 20)
        for y in 0..<20 { for x in 0..<300 {
            let a = Float(x % 256) / 255
            buf.setPixel(x, y, SIMD4(0.8 * a, 0.3 * a, Float(y) / 19 * a, a))
        } }
        let s = TiledSurface(buffer: buf, format: .rgba8)
        #expect(s.format == .rgba8)
        #expect(s.tiles.values.allSatisfy { $0.format == .rgba8 })
        let back = s.read(buf.bounds)
        for y in 0..<20 { for x in stride(from: 0, to: 300, by: 7) {
            let a = buf.color(x, y), b = back.color(x, y)
            guard a.a > 0.02 else { continue }   // straight color is undefined near zero alpha
            #expect(abs(a.a - b.a) <= 0.5 / 255 + 1e-3)
            #expect(abs(a.r - b.r) <= 1.0 / 255 + 0.01, "r at \(x),\(y)")
        } }
    }

    @Test func eightBitTilesUseHalfTheMemory() {
        let buf = PixelBuffer(width: 512, height: 512, fill: RGBA(r: 0.2, g: 0.4, b: 0.6))
        var noisy = buf
        noisy.setPixel(3, 3, SIMD4(1, 0, 0, 1)) // defeat uniform sharing
        let s8 = TiledSurface(buffer: noisy, format: .rgba8), s16 = TiledSurface(buffer: noisy, format: .rgba16f)
        #expect(s8.tiles.count == 4 && s16.tiles.count == 4)
        #expect(s8.tiles[TileCoord(x: 0, y: 0)]!.storage.byteCount * 2 == s16.tiles[TileCoord(x: 0, y: 0)]!.storage.byteCount)
        // Three of the four tiles are uniform and share one storage.
        #expect(s8.storageBytes == 2 * 256 * 256 * 4)
    }

    @Test func storageIsPageAlignedForGPUAliasing() {
        let s = TiledSurface(buffer: PixelBuffer(width: 10, height: 10, fill: .black), format: .rgba8)
        let t = s.tiles.values.first!
        #expect(Int(bitPattern: t.storage.baseAddress) % TileStorage.alignment == 0)
        #expect(t.storage.byteCount % TileStorage.alignment == 0)
    }

    @Test func retainedStorageIsNeverMutated() {
        // A GPU cache that aliases a storage keeps a strong reference; writes must copy.
        var s = TiledSurface(buffer: PixelBuffer(width: 4, height: 4, fill: .white), format: .rgba8)
        var noisy = PixelBuffer(width: 256, height: 256, fill: .white); noisy.setPixel(0, 0, SIMD4(0, 0, 0, 1))
        s.write(noisy, at: .zero)
        let retained = s.tiles[TileCoord(x: 0, y: 0)]!.storage
        let before = retained.baseAddress.load(fromByteOffset: 4, as: UInt32.self)
        s.modify(IntRect(x: 1, y: 0, width: 1, height: 1)) { $0.setPixel(0, 0, SIMD4(0, 0, 0, 1)) }
        #expect(s.tiles[TileCoord(x: 0, y: 0)]!.storage !== retained)
        #expect(retained.baseAddress.load(fromByteOffset: 4, as: UInt32.self) == before)
    }

    @Test func modeConversionPreservesPixels() {
        let buf = PixelBuffer(width: 64, height: 64, fill: RGBA(r: 1, g: 0.5, b: 0, a: 0.5))
        let s16 = TiledSurface(buffer: buf, format: .rgba16f)
        let s8 = s16.converted(to: .rgba8)
        #expect(s8.format == .rgba8)
        let p = s8.read(IntRect(x: 5, y: 5, width: 1, height: 1)).color(0, 0)
        #expect(abs(p.g - 0.5) < 0.01 && abs(p.a - 0.5) < 0.01)
        #expect(Document(size: IntSize(width: 8, height: 8)).pixelFormat == .rgba8)
        #expect(Document(size: IntSize(width: 8, height: 8)).layers[0].raster?.surface.format == .rgba8)
    }
}
