import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Testing

@MainActor @Suite(.serialized) struct WideMaskBakeTests {
    @Test(arguments: VectorMaskFixture.Mode.all)
    private func bakedAlphaMatchesTheWideFeather(_ mode: VectorMaskFixture.Mode) throws {
        typealias Fixture = VectorMaskFixture
        var layer = Fixture.pixels("Subject", mode)
        var mask = LayerMask(size: IntSize(width: 32, height: 48), fill: 255, origin: IntPoint(x: 16, y: 0))
        mask.defaultValue = 0
        mask.adjustments = MaskAdjustments(density: 0.86, feather: 64)
        layer.mask = mask
        let session = Fixture.session(try Fixture.document(mode, [layer]))
        let before = try Fixture.canvas(session)
        session.applyMask(layer.id)
        #expect(session.document.layer(layer.id)?.mask == nil)
        let after = try Fixture.canvas(session)
        for y in stride(from: 1, to: Fixture.size.height, by: 11) {
            for x in stride(from: 1, to: Fixture.size.width, by: 7) {
                #expect(abs(before.pixel(x, y).w - after.pixel(x, y).w) < 0.008)
            }
        }
        session.undo()
        #expect(session.document.layer(layer.id)?.mask?.adjustments == mask.adjustments)
    }

    /// Where the mask ends, its default counts as far as the pixels go.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], [1.0, 0.4])
    func pixelsFarFromTheMaskTakeItsDefault(_ format: PixelFormat, _ density: Double) throws {
        let size = IntSize(width: 900, height: 40)
        var raster = try #require(Layer.pixels("Wide", buffer: PixelBuffer(width: size.width, height: size.height, fill: .white),
                                               at: .zero, format: format).raster)
        var mask = LayerMask(size: IntSize(width: 60, height: 40), fill: 255)
        mask.defaultValue = 0
        mask.adjustments = MaskAdjustments(density: density, feather: 4)
        PixelOps.applyMask(mask, to: &raster, word: format == .rgba16u)
        for (x, alpha) in [(20, 1.0), (300, 1 - density), (890, 1 - density)] {
            #expect(abs(Double(raster.pixel(atDocument: IntPoint(x: x, y: 20)).w) - alpha) < 0.003, "\(x)")
        }
    }
}
