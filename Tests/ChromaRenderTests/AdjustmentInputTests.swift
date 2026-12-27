import ChromaCore
import simd
import Testing
@testable import ChromaRender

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

        var faded = Layer.group("Faded", children: [paint("Inside", orange, format), invert])
        faded.fillOpacity = 0.5
        let input = try color(try #require(Document(size: Self.size, pixelFormat: format, layers: [ground, faded]).inputOfAdjustment(invert.id)))
        #expect(abs(input.r - orange.r) < 1 / 250 && abs(input.b - orange.b) < 1 / 250, "in a pass-through group with reduced Fill")

        let chain = [ground, paint("Base", orange, format), clipped(half(paint("Clipped", green, format))), clipped(invert)]
        try check(chain, invert.id, format, "clipped")
        try check([ground, clipped(invert)], invert.id, format, "clipped to the bottom layer")
    }

    /// A Pass Through group with reduced Fill hands an adjustment its own pixels, which blended with part of the backdrop.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func inputOfAReducedGroupBlendsWithPartOfTheBackdrop(format: PixelFormat) throws {
        let ground = paint("Ground", RGBA(r: 0.8, g: 0.5, b: 0.2), format)
        let invert = Layer(name: "Invert", content: .adjustment(.invert))
        var child = paint("Child", RGBA(r: 0.5, g: 0.4, b: 0.9, a: 0.6), format)
        child.blendMode = .multiply
        func document(_ fill: Float, _ wrap: (Layer) -> [Layer]) -> Document {
            var group = Layer.group("Faded", children: [child, invert])
            group.fillOpacity = fill
            return Document(size: Self.size, pixelFormat: format, layers: wrap(group))
        }
        let places: [(String, (Layer) -> [Layer])] = [
            ("at the top", { [ground, $0] }),
            ("in a full group", { [ground, .group("Outer", children: [$0])] }),
            ("in another reduced group", { inner in
                var outer = Layer.group("Outer", children: [inner])
                outer.fillOpacity = 0.7
                return [ground, outer]
            }),
            ("clipped", { inner in
                var inner = inner
                inner.isClippingMask = true
                return [self.paint("Under", .white, format), ground, inner]
            }),
        ]
        for (name, wrap) in places {
            for fill in [Float(0.01), 0.4, 0.9] {
                let document = document(fill, wrap)
                let input = try #require(document.inputOfAdjustment(invert.id))
                let own = try color(input), reference = CPUComposite(input).pixel(at: Self.point)
                #expect(abs(own.a - 0.6) < 1 / 250, "\(name) at \(fill): \(own)")
                #expect(simd_reduce_max(simd_abs(own.premultiplied - reference)) < 1 / 250, "\(name) at \(fill), CPU: \(reference)")
                // The group shows its inverted pixels over what is below it.
                let shown = name == "in another reduced group" ? 0.7 * fill : fill
                let inverted = SIMD3(1 - own.r, 1 - own.g, 1 - own.b), below = SIMD3<Float>(0.8, 0.5, 0.2)
                let expected = below + (inverted - below) * 0.6 * shown, result = try color(document)
                let distance = simd_reduce_max(simd_abs(SIMD3(result.r, result.g, result.b) - expected))
                #expect(distance < 1 / 200, "\(name) at \(fill): \(result) from \(own)")
            }
        }
        // Fill 0 shows nothing, but the adjustment still has an input.
        let hidden = try color(try #require(document(0, { [ground, $0] }).inputOfAdjustment(invert.id)))
        #expect(abs(hidden.a - 0.6) < 1 / 250 && abs(hidden.b - 0.9 * (1 - 0.375) - 0.18 * 0.375) < 1 / 120, "\(hidden)")
    }

    @Test func aGroupThatCutsKeepsTheBackdropOutOfTheInput() throws {
        let ground = paint("Ground", RGBA(r: 0.1, g: 0.2, b: 0.7), .rgba8), invert = Layer(name: "Invert", content: .adjustment(.invert))
        var group = Layer.group("Cut", children: [paint("Inside", RGBA(r: 0.8, g: 0.4, b: 0.2, a: 0.5), .rgba8), invert])
        group.knockout = .shallow
        let input = try color(try #require(Document(size: Self.size, layers: [ground, group]).inputOfAdjustment(invert.id)))
        #expect(abs(input.r - 0.8) < 1 / 100 && abs(input.a - 0.5) < 1 / 100, "\(input)")
    }

    /// The colors of a clipping stack are opaque and ignore knockouts, down through the Pass Through groups in it.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], [LayerKnockout.shallow, .deep])
    func aClippedGroupGivesTheColorsOfItsStack(format: PixelFormat, knockout: LayerKnockout) throws {
        let invert = Layer(name: "Invert", content: .adjustment(.invert))
        var cut = paint("Cut", .black, format)
        (cut.fillOpacity, cut.knockout) = (0, knockout)
        func group(_ fill: Float, _ children: [Layer]) -> Layer {
            var group = Layer.group("Group", children: children)
            group.fillOpacity = fill
            return group
        }
        func check(_ group: Layer, _ expected: SIMD4<Float>, over base: Layer? = nil, _ name: String) throws {
            var group = group
            group.isClippingMask = true
            let document = Document(size: Self.size, pixelFormat: format, layers: [base ?? paint("Base", .white, format), group])
            let input = try #require(document.inputOfAdjustment(invert.id))
            let shown = try color(input).premultiplied, reference = CPUComposite(input).pixel(at: Self.point)
            #expect(simd_reduce_max(simd_abs(shown - expected)) < 1 / 200, "\(name): \(shown)")
            #expect(simd_reduce_max(simd_abs(reference - expected)) < 1 / 200, "\(name), CPU: \(reference)")
        }
        let content = [paint("White", .white, format), cut, invert]
        for fill in [Float(1), 0.5, 0] {
            try check(group(fill, content), SIMD4(1, 1, 1, 1), "at \(fill)")
            for inner in [Float(1), 0.5] {
                try check(group(fill, [group(inner, content)]), SIMD4(1, 1, 1, 1), "\(inner) in \(fill)")
            }
        }
        // An isolated group in the stack still cuts what it holds.
        var isolated = group(1, content)
        isolated.blendMode = .normal
        try check(isolated, .zero, "isolated")
        try check(group(0.5, [paint("White", .white, format), isolated]), .zero, "isolated in a reduced group")

        // Content that blends meets the straight color of a translucent base, as it does in the picture.
        var child = paint("Child", RGBA(r: 0.5, g: 0.4, b: 0.9, a: 0.6), format)
        child.blendMode = .multiply
        let faint = paint("Faint", RGBA(r: 0.8, g: 0.5, b: 0.2, a: 0.5), format), reduced = group(0.4, [child, invert])
        let opaque = Document(size: Self.size, pixelFormat: format, layers: [paint("Orange", RGBA(r: 0.8, g: 0.5, b: 0.2), format), reduced])
        let own = try color(try #require(opaque.inputOfAdjustment(invert.id))).premultiplied
        #expect(abs(own.w - 0.6) < 1 / 250)
        try check(reduced, own, over: faint, "over a translucent base")
        // A full group around a reduced one doesn't fill in what the inner one leaves transparent.
        try check(group(1, [reduced]), own, over: faint, "in a full group")
    }

    @Test func aClippedGroupShowsTheAdjustmentOfItsInput() throws {
        let invert = Layer(name: "Invert", content: .adjustment(.invert))
        var cut = paint("Cut", .black, .rgba8)
        (cut.fillOpacity, cut.knockout) = (0, .deep)
        for fill in [Float(1), 0.5] {
            var group = Layer.group("Clip", children: [paint("White", .white, .rgba8), cut, invert])
            (group.isClippingMask, group.fillOpacity) = (true, fill)
            try check([paint("Base", .white, .rgba8), group], invert.id, .rgba8, over: fill, "clipped at \(fill)")
        }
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

    /// One reader keeps its last histogram, so everything that changes the input has to count when it compares two.
    @Test func histogramReaderTellsInputsApart() throws {
        let levels = Layer(name: "Levels", content: .adjustment(.levels(LevelsParams())))
        let base = paint("Base", RGBA(r: 0.5, g: 0.5, b: 0.5, a: 0.5), .rgba32f)
        var multiply = paint("Multiply", .white, .rgba32f)
        multiply.blendMode = .multiply
        var group = Layer.group("Group", children: [multiply, levels])
        group.fillOpacity = 0.5
        let document = Document(size: Self.size, pixelFormat: .rgba32f, layers: [base, group])
        let input = try #require(document.inputOfAdjustment(levels.id)), measured = try #require(input.layers.last)
        func content(_ edit: @escaping (inout GroupContent) -> Void) -> (inout Layer) -> Void {
            { layer in
                guard case .group(var group) = layer.content else { return }
                edit(&group)
                layer.content = .group(group)
            }
        }
        var other = input, cuts = input
        other.updateLayer(measured.id, content { $0.showsOnlyItself.toggle() })
        try expectOneReaderTellsApart(input, other, "shows only itself")
        cuts.updateLayer(multiply.id) { $0.knockout = .deep }
        other = cuts
        other.updateLayer(measured.id, content { $0.isMeasuredClipped.toggle() })
        try expectOneReaderTellsApart(cuts, other, "measured clipped")
        // The layer on top shows how opaque each of them is. The documents share it, so that nothing but the mode differs.
        var stacks = [input, input, input], top = paint("Top", RGBA(r: 0.2, g: 0.4, b: 0.8), .rgba32f)
        top.blendMode = .multiply
        for (index, stack) in [nil, MeasuredStack.withCoverage, .atFullCoverage].enumerated() {
            stacks[index].layers = [base, top]
            stacks[index].updateLayer(base.id) { ($0.opacity, $0.fillOpacity, $0.blendsClippedLayersAsGroup, $0.measuredStack) = (0.6, 0.25, false, stack) }
        }
        for pair in [(0, 1), (1, 2), (0, 2)] { try expectOneReaderTellsApart(stacks[pair.0], stacks[pair.1], "measured stack \(pair)") }
        var cutting = input, cut = Layer.pixels("Cut", buffer: PixelBuffer(width: 2, height: 4, fill: .black), format: .rgba32f)
        cut.fillOpacity = 0
        cutting.layers = [base, cut]
        var deep = cutting
        deep.updateLayer(cut.id) { $0.knockout = .deep }
        try expectOneReaderTellsApart(cutting, deep, "knockout")
        var clipped = document
        clipped.updateLayer(group.id) { $0.isClippingMask = true }
        try expectOneReaderTellsApart(input, try #require(clipped.inputOfAdjustment(levels.id)), "clipped group")
    }

    private func expectOneReaderTellsApart(_ first: Document, _ second: Document, _ name: String) throws {
        let reader = HistogramReader(), before = try reader.read(first, maxDimension: 512)
        let after = try reader.read(second, maxDimension: 512)
        #expect(try after == HistogramReader().read(second, maxDimension: 512), "\(name)")
        #expect(after != before, "\(name)")
        #expect(try reader.read(first, maxDimension: 512) == before, "\(name)")
        // Picking a point reads the input with one compositor in the same way.
        let compositor = Compositor(), pixel = IntRect(x: 1, y: 2, width: 1, height: 1)
        _ = try compositor.samplePrecise(first, in: pixel)
        #expect(try compositor.samplePrecise(second, in: pixel).colors == Compositor().samplePrecise(second, in: pixel).colors, "\(name)")
    }
}
