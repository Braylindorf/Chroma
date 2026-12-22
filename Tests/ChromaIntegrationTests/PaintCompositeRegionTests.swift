import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

/// Parts of the visible image composited for a stroke are the same as those parts of the whole image.
@MainActor @Suite(.serialized) struct PaintCompositeRegionTests {
    @Test(arguments: [PixelFormat.rgba8, .rgba16f])
    func regionsMatchTheWholeImage(_ format: PixelFormat) throws {
        let size = IntSize(width: 1400, height: 1100)
        var image = PixelBuffer(width: 700, height: 600)
        for y in 0..<600 {
            for x in 0..<700 { image.setPixel(x, y, SIMD4(Float(x % 90) / 90, Float(y % 70) / 70, 0.25, 1)) }
        }
        var styled = Layer.pixels("Styled", buffer: image, at: IntPoint(x: 300, y: 250), format: format)
        var style = LayerStyle()
        var shadow = DropShadowEffect()
        shadow.size = 40
        shadow.distance = 25
        style.dropShadow = shadow
        styled.style = style
        var glass = Layer.pixels("Glass", buffer: PixelBuffer(width: 900, height: 300, fill: RGBA(r: 0.1, g: 0.7, b: 0.9, a: 0.5)),
                                 at: IntPoint(x: 100, y: 400), format: format)
        glass.blendMode = .multiply
        let document = Document(size: size, pixelFormat: format, layers: [glass, styled], background: .white)
        let s = EditorSession(document: document, name: "Regions", app: AppModel())
        let whole = s.compositeImage()
        let read = s.paintCompositeRegions()
        for rect in [IntRect(x: 0, y: 0, width: 512, height: 512), IntRect(x: 512, y: 512, width: 512, height: 512),
                     IntRect(x: 1024, y: 0, width: 376, height: 1024), IntRect(x: 0, y: 1024, width: 1400, height: 76)] {
            let part = try read(rect)
            #expect(part.size == rect.size)
            var difference: Float = 0
            for y in 0..<rect.height {
                for x in 0..<rect.width {
                    let a = part.pixel(x, y), b = whole.pixel(x + rect.x, y + rect.y)
                    for i in 0..<4 { difference = max(difference, abs(a[i] - b[i])) }
                }
            }
            #expect(difference <= 1 / 512, "\(rect)")
        }
    }

    /// Edits made after the source was captured don't reach it.
    @Test func aStrokeKeepsTheImageItStartedOn() throws {
        let s = EditorSession(document: Document(size: IntSize(width: 600, height: 600), background: .white), name: "Snapshot", app: AppModel())
        let read = s.paintCompositeRegions()
        s.document.layers = []
        #expect(try read(IntRect(x: 0, y: 0, width: 4, height: 4)).pixel(1, 1) == SIMD4(1, 1, 1, 1))
    }
}
