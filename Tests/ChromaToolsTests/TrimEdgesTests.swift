import ChromaCore
@testable import ChromaTools
import Synchronization
import Testing

/// Trim reads inward from the edges of the image instead of every pixel.
@Suite struct TrimEdgesTests {
    private static func bruteForce(_ area: IntRect, _ isContent: (IntPoint) -> Bool) -> IntRect? {
        var result: IntRect?
        for y in area.minY..<area.maxY {
            for x in area.minX..<area.maxX where isContent(IntPoint(x: x, y: y)) {
                result = result.union(IntRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return result
    }

    @Test func edgesMatchReadingEveryPixel() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let area = IntRect(x: .random(in: -9...9, using: &random), y: .random(in: -9...9, using: &random),
                               width: .random(in: 1...90, using: &random), height: .random(in: 1...90, using: &random))
            let points = Set((0..<Int.random(in: 0...6, using: &random)).map { _ in
                IntPoint(x: .random(in: area.minX..<area.maxX, using: &random), y: .random(in: area.minY..<area.maxY, using: &random))
            })
            #expect(TrimComposite.edges(in: area) { points.contains($0) } == Self.bruteForce(area) { points.contains($0) })
        }
        #expect(TrimComposite.edges(in: .zero) { _ in true } == nil)
    }

    @Test func aFullImageCostsItsMarginsOnly() {
        let area = IntRect(x: 0, y: 0, width: 2000, height: 2000), content = area.insetBy(dx: 5, dy: 3)
        let reads = Atomic(0)
        #expect(TrimComposite.edges(in: area) { reads.add(1, ordering: .relaxed); return content.contains($0) } == content)
        #expect(reads.load(ordering: .relaxed) < area.area / 10)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f])
    func sparseTrimKeepsTheOriginalComparisonPrecision(_ format: PixelFormat) {
        let image = PixelBuffer(width: 3, height: 2, fill: .white)
        var faint = Layer.pixels("Faint", buffer: image, at: IntPoint(x: 10, y: 1), format: format)
        faint.opacity = 1e-9 // Visible in the Float32 composite, zero in the legacy Float16 buffer.
        let ink = Layer.pixels("Ink", buffer: image, at: IntPoint(x: 30, y: 1), format: format)
        let doc = Document(size: IntSize(width: 1024, height: 1024), pixelFormat: format, layers: [faint, ink])
        for transparent in [false, true] {
            let result = ImageOps.trim(doc, transparent: transparent)
            #expect(result.size == IntSize(width: format == .rgba16u ? 23 : 3, height: 2))
            #expect(result.layers.last?.raster?.pixel(atDocument: IntPoint(x: result.size.width - 1, y: 1)).w == 1)
        }
    }

    @Test func trimByOpaqueCornerIncludesClearSpaceOutsideTheTiles() {
        let first = Layer.pixels("Corner", buffer: PixelBuffer(width: 10, height: 2, fill: .white), format: .rgba8)
        let doc = Document(size: IntSize(width: 600, height: 2), pixelFormat: .rgba8, layers: [first])
        #expect(ImageOps.trim(doc, transparent: false).size == IntSize(width: 590, height: 2))
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u])
    func backgroundTrimOfDeepGroups(_ format: PixelFormat) async {
        let image = PixelBuffer(width: 3, height: 2, fill: .white)
        var layer = Layer.pixels("Ink", buffer: image, at: IntPoint(x: 1, y: 1), format: format)
        for _ in 0..<255 { layer = .group("Group", children: [layer]) }
        let doc = Document(size: IntSize(width: 5, height: 4), pixelFormat: format, layers: [layer])
        let trimmed = await Task.detached { ImageOps.trim(doc) }.value
        #expect(trimmed.size == image.size)
        #expect(trimmed.allLayers.count == 256)
        #expect(trimmed.allLayers.last?.raster?.pixel(atDocument: .zero).w == 1)
    }

    /// Only layers with pixels can cover anything, wherever they sit in the tree.
    @Test func transparentTrimMatchesTheComposite() {
        func dot(_ x: Int, _ y: Int, _ color: RGBA = selectionRed) -> Layer {
            .pixels("Dot", buffer: PixelBuffer(width: 9, height: 7, fill: color), at: IntPoint(x: x, y: y), format: .rgba16u)
        }
        var hidden = dot(2, 2)
        hidden.isVisible = false
        var clipped = dot(40, 5, selectionBlue)
        clipped.isClippingMask = true
        var masked = dot(100, 60)
        masked.mask = LayerMask(size: IntSize(width: 4, height: 4), origin: IntPoint(x: 102, y: 62))
        var faint = dot(150, 90)
        faint.opacity = 0.001
        let size = IntSize(width: 200, height: 130)
        let stacks: [[Layer]] = [
            [dot(50, 30)], [hidden, dot(60, 40)], [dot(36, 3), clipped], [masked, dot(20, 20)], [dot(30, 30), faint],
            [.group("Group", children: [dot(-4, 50), .group("Inner", children: [dot(195, 80)])])], [hidden], [],
        ]
        for (n, layers) in stacks.enumerated() {
            let doc = Document(size: size, pixelFormat: .rgba16u, layers: layers)
            let composite = CPUComposite(doc)
            let expected = Self.bruteForce(doc.bounds) { composite.pixel(at: $0).w > 0 }
            #expect(TrimComposite.bounds(doc, transparent: true, serial: false) == expected, "stack \(n)")
            let corner = composite.pixel(at: .zero)
            #expect(TrimComposite.bounds(doc, transparent: false, serial: false)
                    == Self.bruteForce(doc.bounds) { composite.pixel(at: $0) != corner }, "stack \(n) by color")
        }
    }
}
