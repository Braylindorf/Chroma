import ChromaCore
import CoreGraphics
import Foundation
import Testing

@Suite struct CubicShapeTests {
    @Test func decodesThePersistedPolylineCase() throws {
        let old = Data(#"{"path":{"_0":[[2,3],[4,7],[9,2]],"closed":true}}"#.utf8)
        #expect(try JSONDecoder().decode(ShapeKind.self, from: old) ==
                .path([CGPoint(x: 2, y: 3), CGPoint(x: 4, y: 7), CGPoint(x: 9, y: 2)], closed: true))
    }

    @Test func decodesCubicGeometry() throws {
        let json = Data(#"{"cubicPath":{"_0":[{"anchors":[{"point":[4,20],"inHandle":[4,20],"outHandle":[8,4],"kind":"corner"},{"point":[28,20],"inHandle":[24,4],"outHandle":[28,20],"kind":"corner"}],"isClosed":false}]}}"#.utf8)
        let kind = try JSONDecoder().decode(ShapeKind.self, from: json)
        let shape = ShapeContent(kind: kind, rect: .zero)
        let bounds = ShapeRenderer.path(of: shape).boundingBoxOfPath
        #expect(bounds == CGRect(x: 4, y: 8, width: 24, height: 12))
    }

    private func ring() -> [Subpath] {
        let outside = [
            PathAnchor(CGPoint(x: 8, y: 8), out: CGPoint(x: 15, y: 1)),
            PathAnchor(CGPoint(x: 42, y: 8), in: CGPoint(x: 32, y: 5)),
            PathAnchor(CGPoint(x: 42, y: 42)), PathAnchor(CGPoint(x: 8, y: 42))
        ]
        let hole = [
            CGPoint(x: 18, y: 18), CGPoint(x: 18, y: 32),
            CGPoint(x: 32, y: 32), CGPoint(x: 32, y: 18)
        ].map { PathAnchor($0) }
        return [Subpath(anchors: outside, isClosed: true), Subpath(anchors: hole, isClosed: true)]
    }

    private func openCurve() -> Subpath {
        Subpath(anchors: [PathAnchor(CGPoint(x: 9, y: 61), out: CGPoint(x: 19, y: 45)),
                          PathAnchor(CGPoint(x: 41, y: 61), in: CGPoint(x: 31, y: 45))])
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], [false, true])
    func fillMatchesDirectQuartzWinding(format: PixelFormat, antiAlias: Bool) throws {
        // A same-winding overlap stays filled, an opposite-winding hole clears, and the open curve closes for fill.
        // Without antialiasing a pixel the outline crosses is all in or all out.
        let overlap = [
            CGPoint(x: 11, y: 14), CGPoint(x: 16, y: 14),
            CGPoint(x: 16, y: 24), CGPoint(x: 11, y: 24)
        ].map { PathAnchor($0) }
        let isolated = Subpath(anchors: [PathAnchor(CGPoint(x: 100_000, y: 100_000))])
        let path = VectorPath(name: "Ring and curve",
                              subpaths: ring() + [Subpath(anchors: overlap, isClosed: true), openCurve(), isolated])
        let outline = try #require(CubicOutline(subpaths: path.subpaths))
        var shape = ShapeContent(kind: .cubicPath(outline), rect: .zero, fill: .white)
        shape.antialiased = antiAlias
        let space = CGColorSpaceCreateDeviceRGB()
        let raster = ShapeRenderer.render(shape, colorSpace: space, format: format)
        let size = 64
        var coverage = [UInt8](repeating: 0, count: size * size)
        try coverage.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                                  bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            context.translateBy(x: 0, y: Double(size))
            context.scaleBy(x: 1, y: -1)
            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)
            context.addPath(path.cgPath)
            context.setFillColor(gray: 1, alpha: 1)
            context.fillPath(using: .winding)
        }
        var maxError: Float = 0
        for y in 0..<size {
            for x in 0..<size {
                let actual = raster.pixel(atDocument: IntPoint(x: x, y: y)).w
                let covered = Float(coverage[y * size + x]) / 255
                let expected = antiAlias || covered == 0 || covered == 1 ? covered : actual.rounded()
                maxError = max(maxError, abs(actual - expected))
            }
        }
        #expect(maxError <= 2.0 / 255, "Largest alpha error: \(maxError)")
        #expect(raster.pixel(atDocument: IntPoint(x: 13, y: 18)).w == 1)
        #expect(raster.pixel(atDocument: IntPoint(x: 25, y: 25)).w == 0)
        #expect(raster.pixel(atDocument: IntPoint(x: 25, y: 54)).w == 1)
        #expect(coverage.contains { $0 > 0 && $0 < 255 })
    }

    @Test(arguments: StrokeAlignment.allCases)
    func mixedStrokeAlignmentHonorsHoleAndKeepsTheOpenContourCentered(alignment: StrokeAlignment) throws {
        let outline = try #require(CubicOutline(subpaths: ring() + [openCurve()]))
        var shape = ShapeContent(kind: .cubicPath(outline), rect: .zero, fill: nil, stroke: .black, strokeWidth: 4)
        shape.antialiased = false
        shape.strokeAlignment = alignment
        let raster = ShapeRenderer.render(shape, colorSpace: CGColorSpaceCreateDeviceRGB(), format: .rgba8)
        func covered(_ x: Int, _ y: Int) -> Bool { raster.pixel(atDocument: IntPoint(x: x, y: y)).w == 1 }
        #expect(covered(25, 42) == (alignment != .inside))
        #expect(covered(25, 41) == (alignment != .outside))
        #expect(covered(18, 25) == (alignment != .inside))
        #expect(covered(17, 25) == (alignment != .outside))
        #expect(!covered(25, 25))
        #expect(covered(25, 48))
        #expect(covered(25, 50))
        #expect(!covered(25, 46) && !covered(25, 52), "no wider than its stroke on either side")
        #expect(!covered(25, 60), "the open stroke has no closing segment")
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func applyingAnAffineProducesThePixelsOfTheMappedGeometry(format: PixelFormat) throws {
        let path = VectorPath(name: "Ring", subpaths: ring())
        let outline = try #require(CubicOutline(subpaths: path.subpaths))
        let transform = CGAffineTransform(scaleX: 2, y: 2).concatenating(CGAffineTransform(translationX: 7, y: -3))
        let mapped = try #require(CubicOutline(subpaths: path.applying(transform).subpaths))
        var source = ShapeContent(kind: .cubicPath(outline), rect: .zero)
        source.transform = transform
        let expected = ShapeContent(kind: .cubicPath(mapped), rect: .zero)
        let space = CGColorSpaceCreateDeviceRGB()
        let a = ShapeRenderer.render(source, colorSpace: space, format: format)
        let b = ShapeRenderer.render(expected, colorSpace: space, format: format)
        #expect(a.contentBounds() == b.contentBounds())
        let region = try #require(a.contentBounds())
        let matches = (region.minY..<region.maxY).allSatisfy { y in
            (region.minX..<region.maxX).allSatisfy { x in
                let point = IntPoint(x: x, y: y)
                return a.pixel(atDocument: point) == b.pixel(atDocument: point)
            }
        }
        #expect(matches)
    }
}
