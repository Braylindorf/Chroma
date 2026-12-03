import ChromaCore
import CoreGraphics
import Testing
@testable import ChromaTools

@Suite struct BrushPreviewTests {
    private func options(_ change: (inout BrushSettings) -> Void) -> PaintOptions {
        var options = PaintOptions()
        for tip in [\PaintOptions.brush, \.pencil, \.eraser] {
            options[keyPath: tip] = BrushSettings(diameter: 30, hardness: 1)
            change(&options[keyPath: tip])
        }
        return options
    }

    private func covered(_ picture: GrayBuffer) -> Int { picture.data.count { $0 > 127 } }

    /// The picture is the dab the Brush paints at that size, pixel for pixel.
    @Test @MainActor func tipIsTheDabTheBrushPaints() throws {
        var options = options { $0.hardness = 0.3; $0.angle = 25; $0.roundness = 0.4 }
        let picture = BrushPreview(options, tool: .brush).tip(side: 64)
        options.brush.diameter = 62
        let ctx = MockToolContext(width: 64, height: 64)
        ctx.options.paint = options
        click(try #require(PaintTools.make(.brush)), paintEvent(32, 32), ctx)
        for y in 0..<64 {
            for x in 0..<64 { #expect(abs(Float(picture[x, y]) / 255 - ctx.pixel(x, y).w) < 0.004) }
        }
        #expect(covered(picture) > 500)
    }

    /// Hard-pixel tips show their real pixels: one for the 1 px Pencil, a plus for 3 px.
    @Test func hardTipsShowTheirPixels() {
        let one = BrushPreview(options { $0.diameter = 1 }, tool: .pencil).tip(side: 32)
        #expect(covered(one) == 900 && one[1, 1] == 255 && one[0, 0] == 0)
        let three = BrushPreview(options { $0.diameter = 3; $0.roundness = 0.3 }, tool: .pencil).tip(side: 32)
        #expect(three[16, 16] == 255 && three[3, 16] == 255 && three[16, 3] == 0)
        var block = options { $0.roundness = 0.2; $0.angle = 45 }
        block.eraserMode = .block
        #expect(covered(BrushPreview(block, tool: .eraser).tip(side: 32)) == 900)
    }

    /// Spacing shows as gaps between dabs.
    @Test func strokeShowsItsSpacing() {
        let size = IntSize(width: 200, height: 40)
        let solid = BrushPreview(options { $0.spacing = 0.1 }, tool: .brush).stroke(size: size, diameter: 16)
        let dots = BrushPreview(options { $0.spacing = 2 }, tool: .brush).stroke(size: size, diameter: 16)
        func gaps(_ picture: GrayBuffer) -> Int {
            let ink = (0..<size.width).map { x in (0..<size.height).contains { picture[x, $0] > 127 } }
            return zip(ink, ink.dropFirst()).count { $0 && !$1 } - 1
        }
        #expect(gaps(solid) == 0)
        #expect(gaps(dots) >= 4)
    }

    /// Brushes that look alike compare equal, whatever else differs.
    @Test func picturesDependOnlyOnTheTip() {
        let plain = BrushPreview(options { _ in }, tool: .brush)
        #expect(plain == BrushPreview(options { $0.diameter = 400; $0.flow = 0.2; $0.opacity = 0.1 }, tool: .brush))
        #expect(plain != BrushPreview(options { $0.angle = 5 }, tool: .brush))
        #expect(plain != BrushPreview(options { $0.spacing = 0.5 }, tool: .brush))
        #expect(BrushPreview(options { $0.diameter = 2 }, tool: .pencil) != BrushPreview(options { $0.diameter = 3 }, tool: .pencil))
    }
}
