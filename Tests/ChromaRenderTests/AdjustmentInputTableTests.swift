import ChromaCore
import simd
import Testing
@testable import ChromaRender

/// `Document.inputOfAdjustment` against what the compositor feeds the adjustment, for every way a group can hold it.
@Suite struct AdjustmentInputTableTests {
    enum Outer: String, CaseIterable, Sendable {
        case none, passing, isolated, cutting, styled, clipped, clippedReduced, clippedCutting, clippedIsolated, clippedStyled
        case board, boardIsolated, boardReduced, boardClipped

        var isClipped: Bool { rawValue.hasPrefix("clipped") || self == .boardClipped }
        var isOnBoard: Bool { rawValue.hasPrefix("board") }
    }

    enum Surroundings: String, CaseIterable, Sendable {
        case plain, translucentBase, clippedLayerAbove, unseenLayerAbove, hiddenLayerAbove, clippedAdjustment
    }

    private struct Case {
        var isClipped = false, blend = BlendMode.passThrough, knockout = LayerKnockout.none, inner = LayerKnockout.none, fill: Float = 1
        var hasEffects = false

        static let all: [Case] = [false, true].flatMap { isClipped in
            [BlendMode.passThrough, .normal].flatMap { blend in
                [LayerKnockout.none, .shallow, .deep].flatMap { knockout in
                    [LayerKnockout.none, .shallow, .deep].flatMap { inner in
                        [Float(1), 0.5, 0].map { Case(isClipped: isClipped, blend: blend, knockout: knockout, inner: inner, fill: $0) }
                    }
                }
            }
        }
        /// Effects isolate a group and keep it from cutting.
        static let styled: [Case] = all.filter { $0.blend == .passThrough && $0.knockout != .shallow }.map {
            var item = $0
            item.hasEffects = true
            return item
        }
    }

    private static let size = IntSize(width: 2, height: 1), canvas = IntRect(origin: .zero, size: size)
    /// The left pixel of the picture.
    private static let board = IntRect(origin: .zero, size: IntSize(width: 1, height: 1))
    /// An effect that leaves the picture as it is.
    private static let effects: LayerStyle = {
        var style = LayerStyle(), overlay = ColorOverlayEffect()
        overlay.opacity = 0
        style.colorOverlay = overlay
        return style
    }()

    private static func paint(_ name: String, _ color: RGBA, _ format: PixelFormat) -> Layer {
        .pixels(name, buffer: PixelBuffer(width: size.width, height: size.height, fill: color), format: format)
    }

    /// The document with `top` as the last layer of the group.
    private static func document(_ item: Case, _ outer: Outer, _ around: Surroundings, _ format: PixelFormat, top: Layer?) -> Document {
        var background = paint("Background", RGBA(r: 0.1, g: 0.2, b: 0.7), format)
        background.locks = .position
        let base = paint("Base", RGBA(r: 0.9, g: 0.6, b: 0.3, a: around == .translucentBase ? 0.5 : 1), format)
        var child = paint("Child", RGBA(r: 0.5, g: 0.4, b: 0.9, a: 0.6), format)
        child.blendMode = .multiply
        var cut = paint("Cut", RGBA(r: 0, g: 0, b: 0, a: 0.5), format)
        (cut.fillOpacity, cut.knockout) = (0, item.inner)
        var children = [child, cut]
        if var top {
            top.isClippingMask = around == .clippedAdjustment
            children = (top.isClippingMask ? [cut, child] : children) + [top]
        } else if around == .clippedAdjustment { children = [cut, child] }
        var group = Layer.group("Group", children: children)
        (group.isClippingMask, group.blendMode, group.knockout, group.fillOpacity) = (item.isClipped, item.blend, item.knockout, item.fill)
        if item.hasEffects { group.style = effects }
        var inside = [group]
        if [.clippedLayerAbove, .unseenLayerAbove, .hiddenLayerAbove].contains(around) {
            var above = paint("Above", RGBA(r: 0.3, g: 0.9, b: 0.5, a: 0.4), format)
            above.isClippingMask = true
            if around == .unseenLayerAbove { above.opacity = 0 }
            above.isVisible = around != .hiddenLayerAbove
            inside.append(above)
        }
        if outer.isOnBoard {
            let ground = paint("Ground", RGBA(r: 0.7, g: 0.3, b: 0.4, a: 0.8), format)
            if outer != .board {
                var holder = Layer.group("Holder", children: [paint("Near", RGBA(r: 0.2, g: 0.8, b: 0.4, a: 0.7), format)] + inside)
                if outer == .boardIsolated { holder.blendMode = .normal }
                if outer == .boardReduced { holder.fillOpacity = 0.5 }
                holder.isClippingMask = outer == .boardClipped
                inside = [holder]
            }
            let color = RGBA(r: 0.4, g: 0.5, b: 0.6, a: 0.5)
            inside = [.artboard("Board", Artboard(rect: board, background: .color(color)), children: [ground] + inside)]
        } else if outer != .none {
            var holder = Layer.group("Outer", children: [paint("Near", RGBA(r: 0.2, g: 0.8, b: 0.4, a: 0.7), format)] + inside)
            holder.isClippingMask = outer.isClipped
            if outer == .isolated || outer == .clippedIsolated { holder.blendMode = .normal }
            if outer == .clippedReduced { holder.fillOpacity = 0.5 }
            if outer == .cutting { holder.knockout = .shallow }
            if outer == .clippedCutting { holder.knockout = .deep }
            if outer == .styled || outer == .clippedStyled { holder.style = effects }
            inside = [holder]
        }
        return Document(size: size, pixelFormat: format, layers: [background, base] + inside)
    }

    private struct Fed {
        var color: SIMD3<Float>, alpha: Float
    }

    /// The straight color and alpha that reach the top of the group at each pixel, read off the picture. An adjustment that
    /// gives one color everywhere shows how much of its result arrives, and an opaque layer in its place shows how much could.
    /// Nil where that is nothing.
    private static func fed(_ draw: (Layer?) throws -> [SIMD4<Float>]) throws -> [Fed?] {
        let whites = try draw(Layer(name: "White", content: .adjustment(.threshold(level: 0)))), blacks = try draw(Layer(name: "Black", content: .adjustment(.threshold(level: 2))))
        let light = try draw(Layer(name: "Solid", content: .solidColor(.white))), dark = try draw(Layer(name: "Solid", content: .solidColor(.black)))
        let plain = try draw(nil)
        return plain.indices.map { i in
            let shown = whites[i] - blacks[i], covered = light[i].x - dark[i].x
            guard covered > 1e-4 else { return nil }
            guard shown.x > 1e-5 else { return Fed(color: .zero, alpha: 0) }
            let color = (plain[i] - blacks[i]) / shown // By channel, because the layers around it can blend.
            return Fed(color: SIMD3(color.x, color.y, color.z), alpha: shown.x / covered)
        }
    }

    private static func reference(_ document: Document) -> [SIMD4<Float>] {
        let composite = CPUComposite(document)
        return (0..<size.width).map { composite.pixel(at: IntPoint(x: $0, y: 0)) }
    }

    private func check(_ cases: [Case], _ outer: Outer, _ around: Surroundings, _ format: PixelFormat) throws {
        let compositor = Compositor(), adjustment = Layer(name: "Invert", content: .adjustment(.invert))
        for item in cases {
            // At 0% nothing arrives in the picture. The colors come close to those at almost 0%, which takes 32 bits to read.
            var shown = item, depth = format
            if item.fill == 0 { (shown.fill, depth) = (0.01, .rgba32f) }
            let name = "\(item) \(outer) \(around)"
            let metal = try Self.fed { try compositor.samplePrecise(Self.document(shown, outer, around, depth, top: $0), in: Self.canvas).colors }
            let reference = try Self.fed { Self.reference(Self.document(shown, outer, around, depth, top: $0)) }
            let input = try #require(Self.document(item, outer, around, format, top: adjustment).inputOfAdjustment(adjustment.id))
            let inputs = [("Metal", try compositor.samplePrecise(input, in: Self.canvas).colors), ("CPU", Self.reference(input))]
            // A clipping stack is opaque inside, but its input has the coverage of the base.
            let comparesAlpha = around != .clippedAdjustment && !(item.isClipped && (outer != .none || around == .translucentBase))
                && !(outer.isClipped && (around == .translucentBase || outer.isOnBoard))
            let tolerance: Float = item.fill == 0 ? 0.02 : 0.005
            for x in 0..<Self.size.width {
                // An artboard crops the input as it crops the picture.
                guard !outer.isOnBoard || Self.board.contains(IntPoint(x: x, y: 0)) else {
                    #expect(metal[x] == nil && reference[x] == nil, "\(name) at \(x)")
                    for (source, colors) in inputs { #expect(colors[x].w == 0, "\(name) \(source) at \(x): \(colors[x])") }
                    continue
                }
                let fed = try #require(metal[x], "\(name) at \(x)"), cpu = try #require(reference[x], "\(name) at \(x)")
                #expect(simd_reduce_max(simd_abs(cpu.color - fed.color)) < tolerance && abs(cpu.alpha - fed.alpha) < tolerance,
                        "\(name) reference at \(x): \(cpu) for \(fed)")
                for (source, colors) in inputs {
                    let color = colors[x]
                    #expect((color.w > 0.001) == (fed.alpha > 0.001), "\(name) \(source) at \(x): \(color) for \(fed)")
                    guard color.w > 0.001, fed.alpha > 0.001 else { continue }
                    let straight = SIMD3(color.x, color.y, color.z) / color.w
                    #expect(simd_reduce_max(simd_abs(straight - fed.color)) < tolerance, "\(name) \(source) at \(x): \(straight) for \(fed)")
                    if comparesAlpha { #expect(abs(color.w - fed.alpha) < tolerance, "\(name) \(source) at \(x): \(color.w) for \(fed)") }
                }
            }
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f]) func aGroupGivesWhatTheCompositorFeeds(format: PixelFormat) throws {
        #expect(Case.all.count == 108 && Case.styled.count == 36)
        try check(Case.all + Case.styled, .none, .plain, format)
        try check([Case()], .boardClipped, .plain, format)
    }

    @Test(arguments: Outer.allCases, Surroundings.allCases)
    func aNestedGroupGivesWhatTheCompositorFeeds(outer: Outer, around: Surroundings) throws {
        try check(Case.all + Case.styled, outer, around, .rgba32f)
    }
}
