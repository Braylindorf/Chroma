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
            #expect(TrimComposite.exactBounds(doc, transparent: true) == expected, "stack \(n)")
            let corner = composite.pixel(at: .zero)
            #expect(TrimComposite.exactBounds(doc, transparent: false)
                    == Self.bruteForce(doc.bounds) { composite.pixel(at: $0) != corner }, "stack \(n) by color")
        }
    }
}
