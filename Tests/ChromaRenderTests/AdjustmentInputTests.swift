import ChromaCore
import ChromaRender
import Testing

/// `Document.inputOfAdjustment`: the color it gives at a pixel, run through the adjustment, is what the compositor shows.
@Suite struct AdjustmentInputTests {
    private static let size = IntSize(width: 4, height: 4)
    private static let point = IntPoint(x: 1, y: 2)

    private func paint(_ name: String, _ color: RGBA, _ format: PixelFormat) -> Layer {
        var buffer = PixelBuffer(size: Self.size)
        buffer.fill(color)
        return Layer.pixels(name, buffer: buffer, format: format)
    }

    private func color(_ document: Document) throws -> RGBA {
        try #require(try Compositor().meanCompositeColor(document, in: IntRect(origin: Self.point, size: IntSize(width: 1, height: 1))))
    }

    /// Inverts the input and expects the document's own color, given how much of the result each case lets through.
    private func check(_ layers: [Layer], _ adjustment: LayerID, _ format: PixelFormat, over shown: Float = 1, _ name: String) throws {
        let document = Document(size: Self.size, pixelFormat: format, layers: layers)
        let input = try color(try #require(document.inputOfAdjustment(adjustment)))
        let inverted = AdjustmentMath.apply(.invert, to: input.simd)
        let result = try color(document)
        for channel in 0..<3 {
            let expected = input.simd[channel] + (inverted[channel] - input.simd[channel]) * shown
            #expect(abs(result.simd[channel] - expected) < 1 / 250, "\(name) channel \(channel): \(result) from \(input)")
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func inputIsWhatTheAdjustmentReceives(format: PixelFormat) throws {
        let blue = RGBA(r: 0.1, g: 0.2, b: 0.7), orange = RGBA(r: 0.8, g: 0.5, b: 0.2), green = RGBA(r: 0.2, g: 0.6, b: 0.3)
        let ground = paint("Ground", blue, format)
        let invert = Layer(name: "Invert", content: .adjustment(.invert))
        func half(_ layer: Layer) -> Layer { var layer = layer; layer.opacity = 0.5; return layer }
        func clipped(_ layer: Layer) -> Layer { var layer = layer; layer.isClippingMask = true; return layer }

        try check([ground, half(paint("Over", orange, format)), invert], invert.id, format, "above a mix")
        try check([ground, invert], invert.id, format, "above one layer")
        // Its own opacity and mask decide how much shows, not what goes in.
        try check([ground, half(invert)], invert.id, format, over: 0.5, "half shown")

        let passing = Layer.group("Passing", children: [paint("Inside", orange, format), invert])
        try check([ground, passing], invert.id, format, "in a pass-through group")
        let empty = Layer.group("Passing", children: [invert])
        try check([ground, empty], invert.id, format, "alone in a pass-through group")
        try check([ground, half(empty)], invert.id, format, over: 0.5, "in a half shown pass-through group")
        try check([ground, Layer.group("Outer", children: [half(paint("Over", orange, format)), empty])], invert.id, format,
                  "in nested pass-through groups")

        var isolated = Layer.group("Isolated", children: [paint("Inside", orange, format), invert])
        isolated.blendMode = .normal
        try check([ground, isolated], invert.id, format, "in an isolated group")

        let chain = [ground, paint("Base", orange, format), clipped(half(paint("Clipped", green, format))), clipped(invert)]
        try check(chain, invert.id, format, "clipped")
        try check([ground, clipped(invert)], invert.id, format, "clipped to the bottom layer")
    }

    @Test func inputLeavesOutWhatTheBaseAndTheGroupAddAfterwards() throws {
        let ground = paint("Ground", RGBA(r: 0.1, g: 0.2, b: 0.7), .rgba8)
        let orange = RGBA(r: 0.8, g: 0.4, b: 0.2)
        var base = paint("Base", orange, .rgba8)
        base.opacity = 0.3
        base.blendMode = .multiply
        base.mask = LayerMask(size: Self.size, fill: 60)
        var levels = Layer(name: "Levels", content: .adjustment(.levels(LevelsParams())))
        levels.isClippingMask = true
        levels.isVisible = false
        let clipped = Document(size: Self.size, pixelFormat: .rgba8, layers: [ground, base, levels])
        let input = try color(try #require(clipped.inputOfAdjustment(levels.id)))
        #expect(abs(input.r - 0.8) < 1 / 250 && abs(input.g - 0.4) < 1 / 250 && abs(input.b - 0.2) < 1 / 250)
        #expect(clipped.inputOfAdjustment(base.id) == nil)
        #expect(clipped.inputOfAdjustment(LayerID()) == nil)

        // A hidden adjustment under an isolated, faded group still has the group's content below it, and nothing else.
        levels.isClippingMask = false
        var group = Layer.group("Group", children: [paint("Inside", orange, .rgba8), levels, paint("Above", .white, .rgba8)])
        group.blendMode = .normal
        group.opacity = 0.2
        let grouped = Document(size: Self.size, pixelFormat: .rgba8, layers: [ground, group, paint("Top", .black, .rgba8)])
        let inside = try color(try #require(grouped.inputOfAdjustment(levels.id)))
        #expect(abs(inside.r - 0.8) < 1 / 250 && inside.a == 1)
    }

    @Test func histogramReaderMatchesThePanels() throws {
        var buffer = PixelBuffer(size: IntSize(width: 64, height: 4))
        for y in 0..<4 { for x in 0..<64 { buffer.setPixel(x, y, SIMD4(Float(x) / 63, 0.5, 1 - Float(x) / 63, 1)) } }
        let document = Document(size: buffer.size, pixelFormat: .rgba16f, layers: [Layer.pixels("Ramp", buffer: buffer)])
        let histogram = try HistogramReader().read(document, maxDimension: 512)
        #expect(histogram.pixelCount == 256)
        #expect(try histogram == Compositor().panelPreview(document, maxDimension: 512).histogram)
    }
}
