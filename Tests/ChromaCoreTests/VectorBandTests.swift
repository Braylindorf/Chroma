@testable import ChromaCore
import CoreGraphics
import Foundation
import Testing

/// Large text and shapes are drawn in bands. The pixels are the ones a single drawing gives.
@Suite struct VectorBandTests {
    @Test(arguments: [IntSize(width: 20_000, height: 256), IntSize(width: 256, height: 20_000), IntSize(width: 3000, height: 2000)],
          [PixelFormat.rgba8, .rgba16f])
    func bandsMatchOneDrawing(size: IntSize, format: PixelFormat) throws {
        var shape = ShapeContent(kind: .ellipse, rect: CGRect(x: -31.3, y: 17.6, width: Double(size.width) - 0.4, height: Double(size.height) - 0.7))
        shape.fill = RGBA(r: 0.8, g: 0.3, b: 0.1, a: 0.7)
        shape.stroke = RGBA(r: 0, g: 0.2, b: 0.9)
        shape.strokeWidth = 7.5
        let space = ColorProfile.sRGB.cgColorSpace
        let drawing = try #require(ShapeRenderer.drawing(shape, colorSpace: space))
        let area = try #require(drawing.rasterBounds(padding: 1))
        let whole = RasterContent(buffer: try #require(drawing.pixels(in: area, colorSpace: space)), at: area.origin, format: format)
        let banded = ShapeRenderer.render(shape, colorSpace: space, format: format)
        #expect(banded.offset == whole.offset && Set(banded.surface.tiles.keys) == Set(whole.surface.tiles.keys))
        // Quartz rounds edge coverage a little differently in each drawing, so a few edge pixels may be two codes apart.
        let actual = banded.read(documentRect: area).data
        let expected = whole.read(documentRect: area).data
        try #require(actual.count == expected.count)
        // Compare every component directly. In a debug test, advancing two generic iterators dominates the drawing.
        var worst: Float = 0, different = 0
        actual.withUnsafeBufferPointer { a in
            expected.withUnsafeBufferPointer { b in
                var i = 0
                while i < a.count {
                    if a[i] != b[i] {
                        worst = max(worst, abs(Float(a[i]) - Float(b[i])))
                        different += 1
                    }
                    i += 1
                }
            }
        }
        #expect(worst <= 2.5 / 255 && different < 1000, "\(different) samples differ by up to \(worst)")
    }

    /// Bands cover the area once, in whole tile rows, and none needs much memory.
    @Test(arguments: [IntSize(width: 20_000, height: 256), IntSize(width: 256, height: 20_000), IntSize(width: 30_000, height: 30_000)])
    func bandsAreBounded(size: IntSize) {
        let area = IntRect(x: -7, y: 11, width: size.width, height: size.height)
        let bands = VectorDrawing.bands(of: area, bytesPerPixel: 8)
        #expect(bands.allSatisfy { $0.x == area.x && $0.width == area.width && $0.area * 8 <= 16 << 20 })
        #expect(bands.first?.minY == area.minY && bands.last?.maxY == area.maxY)
        #expect(zip(bands, bands.dropFirst()).allSatisfy { $0.maxY == $1.minY })
        #expect(bands.count == 1 || bands[0].height < Tile.size || bands[0].height % Tile.size == 0)
    }

    @Test func textMatchesOneDrawing() throws {
        var text = TextContent(string: "Quartz glyphs\nacross bands", origin: CGPoint(x: 12.4, y: -8.2))
        text.fontSize = 900
        let space = ColorProfile.sRGB.cgColorSpace
        let drawing = try #require(TextRenderer.drawing(text, colorSpace: space))
        let area = try #require(drawing.rasterBounds(padding: TextRenderer.pad))
        #expect(area.width * area.height * 8 > 16 << 20, "larger than one band")
        let whole = RasterContent(buffer: try #require(drawing.pixels(in: area, colorSpace: space)), at: area.origin, format: .rgba8)
        #expect(TextRenderer.render(text, colorSpace: space, format: .rgba8).read(documentRect: area) == whole.read(documentRect: area))
    }
}
