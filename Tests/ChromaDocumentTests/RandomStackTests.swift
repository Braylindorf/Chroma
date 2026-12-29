import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
@testable import ChromaUI
import simd
import Testing

/// Layer stacks from a seed: runs with clipped layers, groups in groups and artboards, with every blend mode, reduced Fill and
/// opacity, knockouts, empty and hidden layers. They find the combinations that nobody thought of.
private struct RandomStack {
    static let size = IntSize(width: 8, height: 2)
    private var state: UInt64
    init(_ seed: Int) { state = UInt64(seed) &* 0x9e37_79b9_7f4a_7c15 }

    private mutating func roll(_ sides: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(sides))
    }
    private mutating func chance(_ percent: Int) -> Bool { roll(100) < percent }
    private mutating func pick<T>(_ values: [T]) -> T { values[roll(values.count)] }

    private static let modes = BlendMode.allCases.filter { $0 != .passThrough }
    /// Seldom the same color twice. Darker Color chooses between a color and another of the same luminosity by rounding.
    private mutating func color() -> RGBA {
        switch roll(5) {
        case 0: .black
        case 1: .white
        default: RGBA(r: 0.1 + Float(roll(800)) / 1000, g: 0.1 + Float(roll(800)) / 1000, b: 0.1 + Float(roll(800)) / 1000)
        }
    }

    mutating func document() -> Document {
        var layers = list(depth: 0)
        // A Background, which deep knockouts reach.
        if chance(30), layers[0].kind == .pixels { layers[0].locks = .position }
        return Document(size: Self.size, pixelFormat: .rgba32f, layers: layers)
    }

    private mutating func list(depth: Int) -> [Layer] {
        var result: [Layer] = []
        for _ in 0...roll(3) {
            switch roll(10) {
            case 0..<3: result.append(varied(pixels()))
            case 3: result.append(varied(adjustment()))
            case 4..<8: result += run(depth: depth)
            default: result.append(depth < 3 ? group(depth: depth) : varied(pixels()))
            }
        }
        return result
    }

    private mutating func pixels() -> Layer {
        var buffer = PixelBuffer(size: Self.size)
        let color = color(), shape = roll(5)
        if shape == 0 { return named(.pixels("Empty", format: .rgba32f)) }
        for y in 0..<Self.size.height {
            for x in 0..<Self.size.width {
                let alpha: Float = switch shape {
                case 1: x < 5 ? 1 : 0
                case 2: x < 3 ? 0 : 0.4
                default: 1
                }
                if alpha > 0 { buffer.setPixel(x, y, RGBA(r: color.r, g: color.g, b: color.b, a: alpha).premultiplied) }
            }
        }
        return named(.pixels("Paint", buffer: buffer, format: .rgba32f))
    }

    private mutating func adjustment() -> Layer {
        named(Layer(name: "Adjustment", content: .adjustment(pick([.invert, .invert, Self.levels]))))
    }
    private static let levels: Adjustment = {
        var levels = LevelsParams()
        (levels.rgb.gamma, levels.rgb.outputBlack) = (0.7, 0.1)
        return .levels(levels)
    }()

    /// Fixed Dissolve speckles.
    private mutating func named(_ layer: Layer) -> Layer {
        var layer = layer
        layer.id = LayerID(patternSeed: UInt32(roll(1 << 30)) + 1)
        return layer
    }

    private mutating func varied(_ layer: Layer) -> Layer {
        var layer = layer
        layer.isVisible = !chance(8)
        layer.opacity = pick([1, 1, 1, 1, 0.6, 0.25, 0])
        layer.fillOpacity = pick([1, 1, 1, 0.4, 0.2, 0]) // Half an Invert would be a gray that Saturation has no hue for.
        if chance(50) { layer.blendMode = pick(Self.modes) }
        // A color and its inverse make the same value of any color in these modes, a quotient or sum that rounding decides.
        if case .adjustment(.invert) = layer.content, [.hardMix, .vividLight, .colorDodge, .colorBurn, .linearDodge, .linearBurn].contains(layer.blendMode) {
            layer.content = .adjustment(Self.levels)
        }
        if chance(25) { layer.knockout = pick([.shallow, .deep]) }
        if chance(10), layer.kind != .adjustment {
            let color = color()
            var overlay = PatternOverlayEffect(pattern: Pattern(name: "Flat", width: 1, height: 1, rgba8: .init([color.r, color.g, color.b, 1].map { UInt8($0 * 255) })))
            (overlay.blendMode, overlay.opacity) = (pick(Self.modes), pick([1, 0.5]))
            layer.style = LayerStyle()
            layer.style?.patternOverlay = overlay
            layer.blendsInteriorEffectsAsGroup = chance(50)
        }
        return layer
    }

    private mutating func run(depth: Int) -> [Layer] {
        var base = chance(15) && depth < 3 ? group(depth: depth) : varied(pixels())
        base.blendsClippedLayersAsGroup = chance(25)
        return [base] + (0...roll(3)).map { _ in
            var clip = switch roll(6) {
            case 0..<2: varied(pixels())
            case 2..<4: varied(adjustment())
            default: depth < 3 ? group(depth: depth) : varied(adjustment())
            }
            clip.isClippingMask = true
            // Without effect while the layer is clipped. Read without a roll, so that every seed keeps its stack.
            clip.blendsClippedLayersAsGroup = (state >> 40) % 3 != 0
            return clip
        }
    }

    private mutating func group(depth: Int) -> Layer {
        let children = list(depth: depth + 1)
        if depth == 0, chance(20) {
            return .artboard("Board", Artboard(rect: IntRect(x: 0, y: 0, width: pick([8, 6]), height: 2), background: .color(chance(20) ? .clear : color())), children: children)
        }
        var group = varied(named(.group("Group", children: children)))
        if chance(70) { group.blendMode = .passThrough }
        return group
    }
}

/// `Document.layers` as text, to find a stack again from the message of a failed check.
private func outline(_ layers: [Layer]) -> String {
    layers.map { layer in
        let settings = "\(layer.isClippingMask ? "^" : "")\(layer.name)\(layer.isVisible ? "" : " hidden") \(layer.blendMode) \(layer.opacity)/\(layer.fillOpacity)"
        let more = "\(layer.knockout == .none ? "" : " \(layer.knockout)")\(layer.blendsClippedLayersAsGroup ? "" : " separate")\(layer.style == nil ? "" : " style")\(layer.artboard.map { " \($0.background)" } ?? "")"
        return settings + more + (layer.children.map { " [\(outline($0))]" } ?? "")
    }.joined(separator: ", ")
}

@MainActor @Suite struct RandomStackTests {
    /// Any stacks, and some that showed an error in a longer search.
    private static let seeds = Array(0..<300) + [409, 745, 889, 1153, 1213, 1233, 1234, 1452, 1581, 1691, 2352, 3031, 5328, 6301, 10802, 10884, 11071, 11341, 14454, 16582, 16727, 17513, 18563]

    /// Whether a base whose clipped layers blend on their own is anywhere among the siblings in the range. One that is clipped to
    /// another layer itself isn't a base.
    private func hasSeparateBase(_ siblings: [Layer], in range: ClosedRange<Int>) -> Bool {
        range.contains { index in
            let layer = siblings[index], isBase = index == 0 || !layer.isClippingMask
            return isBase && !layer.blendsClippedLayersAsGroup && index < range.upperBound && siblings[index + 1].isClippingMask
                || layer.children.map { !$0.isEmpty && hasSeparateBase($0, in: 0...($0.count - 1)) } == true
        }
    }

    private func difference(_ first: PixelBuffer, _ second: PixelBuffer) -> Float {
        (0..<RandomStack.size.width).map { simd_reduce_max(simd_abs(first.pixel($0, 1) - second.pixel($0, 1))) }.max() ?? 0
    }

    /// Merged pixels can't blend with a layer outside the merge one by one. The command keeps the picture or refuses, and leaves
    /// merges without such a base alone. Among them are two layers clipped to the same base, which always keep the picture. An
    /// ordinary layer still loses its own blend mode, and clipped layers that stay get their base with its mode, knockout and
    /// effects applied. The setting has no part in either.
    @Test func aMergeWithSeparateClippedLayersKeepsThePictureOrIsRefused() throws {
        let defaults = TestDefaults.make("random-stacks"), app = AppModel(swatchDefaults: defaults), compositor = Compositor()
        var merged = 0, refused = 0, pairs = 0
        for seed in Self.seeds {
            var stack = RandomStack(seed)
            let document = stack.document(), session = EditorSession(document: document, name: "Stack", app: app, viewDefaults: defaults)
            var before: PixelBuffer?
            for id in document.allLayers.map(\.id) {
                guard let (siblings, index) = document.siblings(of: id), index > 0 else { continue }
                let reason = session.availability.mergeDown(for: id), plan = EditorSession.mergeDownPlan(in: siblings, index: index), range = plan.range
                let isSeparate = hasSeparateBase(siblings, in: range), isPair = !isSeparate && plan.keepsClippingMask && siblings[range.lowerBound].separatesClippedLayers
                if !isSeparate {
                    #expect(reason?.contains("change the picture") != true, "seed \(seed), \(range) in \(outline(siblings))")
                    guard isPair else { continue }
                }
                if let reason {
                    if reason.contains("change the picture") { refused += 1 }
                    continue
                }
                let expected = before ?? compositor.flatten(document)
                before = expected
                session.mergeDown(id)
                let change = difference(compositor.flatten(session.document), expected)
                session.undo()
                if isPair {
                    pairs += 1
                    #expect(change < 2 / 255, "seed \(seed): \(change * 255) codes from the pair \(range) of \(outline(siblings))")
                    continue
                }
                merged += 1
                let base = siblings[range.lowerBound], staying = siblings[(range.upperBound + 1)...].prefix { $0.isClippingMask }
                guard change >= 2 / 255, base.blendMode == .normal && base.knockout == .none && base.style == nil || !staying.contains(where: \.isVisible) else { continue }
                var grouped = document
                for layer in Document(size: document.size, layers: Array(siblings[range])).allLayers {
                    grouped.updateLayer(layer.id) { $0.blendsClippedLayersAsGroup = true }
                }
                #expect(difference(compositor.flatten(grouped), expected) == 0,
                        "seed \(seed): \(change * 255) codes from \(range) of \(outline(siblings)) in \(outline(document.layers))")
            }
        }
        #expect(merged > 300 && refused > 300 && pairs >= 10, "\(merged) merged, \(refused) refused, \(pairs) pairs")
    }

    /// What a panel measures and Auto works from. The renderers build it from the same document in different ways.
    @Test func theInputOfAnAdjustmentIsTheSameOnBothRenderers() throws {
        let compositor = Compositor(), reader = HistogramReader()
        var measured = 0
        for seed in Self.seeds {
            var stack = RandomStack(seed)
            let document = stack.document()
            for layer in document.allLayers where layer.kind == .adjustment {
                let input = try #require(document.inputOfAdjustment(layer.id)), metal = compositor.flatten(input), cpu = CPUComposite(input)
                var count = 0, difference: Float = 0
                for y in 0..<RandomStack.size.height {
                    for x in 0..<RandomStack.size.width {
                        let reference = cpu.pixel(at: IntPoint(x: x, y: y))
                        difference = max(difference, simd_reduce_max(simd_abs(metal.pixel(x, y) - reference)))
                        if reference.w > 0 { count += 1 }
                    }
                }
                let note = "seed \(seed), \(layer.id) in \(outline(document.layers))"
                #expect(difference < 2 / 255, "\(difference * 255) codes, \(note)")
                #expect(try reader.read(input, maxDimension: 64).pixelCount == count, "\(note)")
                measured += 1
            }
        }
        #expect(measured > 600, "\(measured) measured")
    }
}
