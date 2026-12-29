import ChromaCore
import Testing

@Suite struct UpdateDrawingTests {
    private let size = IntSize(width: 17, height: 17)

    @Test func hiddenLockedGroupAndItsChildren() throws {
        var pattern = PatternFill(pattern: Pattern.builtInPresets[0])
        pattern.placement.usesPixelGrid = nil
        var fill = GradientFill()
        fill.usesCoverageDrawing = nil
        var child = Layer(name: "Linear", content: .gradientFill(fill))
        child.style = LayerStyle()
        child.style?.patternOverlay = PatternOverlayEffect(fill: pattern)
        child.style?.patternOverlay?.isEnabled = false
        child.mask = LayerMask(size: size, fill: 71)
        child.locks = .all
        child.isVisible = false
        let tile = Layer(name: "Pattern", content: .patternFill(pattern))
        var group = Layer.group("Folder", children: [child, tile])
        group.isVisible = false
        group.locks = .all
        group.style = LayerStyle()
        group.style?.usesCoverageDrawing = nil
        group.style?.isEnabled = false
        group.style?.gradientOverlay = GradientOverlayEffect()
        group.style?.gradientOverlay?.style = .angle
        group.style?.stroke = StrokeEffect()
        group.style?.stroke?.gradientStyle = .angle
        var ramp = Gradient.blackWhite
        ramp.stops[0].midpoint = 0.25
        group.style?.stroke?.gradient = ramp
        var current = Layer(name: "Current", content: .gradientFill(GradientFill(style: .angle)))
        current.style = group.style
        current.style?.usesCoverageDrawing = true
        var adjustment = Adjustment.brightnessContrast(.init(brightness: 10))
        adjustment.usesEarlierFormula = true
        let tone = Layer(name: "Tone", content: .adjustment(adjustment))
        var doc = Document(size: size, layers: [group, current, tone])

        let changed = doc.updateEffectsAndFills()
        #expect(changed)
        let style = try #require(doc.layer(group.id)?.style)
        #expect(style.usesCoverageDrawing == true && !style.isEnabled)
        #expect(style.gradientOverlay?.reverse == true)
        let stroke = try #require(style.stroke?.gradient)
        #expect(stroke.color(at: 0.75) == ramp.color(at: 0.25))
        #expect(stroke.color(at: 0) == .white)
        #expect(doc.layer(current.id)?.style == current.style)
        let updated = try #require(doc.layer(child.id))
        #expect(updated.locks == .all && !updated.isVisible)
        #expect(updated.mask?.buffer[0, 0] == 71)
        #expect(updated.style?.patternOverlay?.fill.placement.usesPixelGrid == true)
        #expect(updated.style?.patternOverlay?.isEnabled == false)
        guard case .gradientFill(let linear) = updated.content,
              case .patternFill(let grid) = doc.layer(tile.id)?.content,
              case .adjustment(let same) = doc.layer(tone.id)?.content else {
            Issue.record("Lost a fill or adjustment")
            return
        }
        #expect(linear == GradientFill())
        #expect(grid.placement.usesPixelGrid == true)
        #expect(same == adjustment)
        let again = doc.updateEffectsAndFills()
        #expect(!again)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale, .lab], [false, true])
    func angleDirection(_ mode: ColorMode, reflected: Bool) {
        for depth in mode.supportedDepths {
            var fill = GradientFill(style: .angle, angle: 0)
            fill.usesCoverageDrawing = nil
            fill.reflectedAngle = reflected
            var doc = Document(size: size, layers: [Layer(name: "Angle", content: .gradientFill(fill))])
            doc.convertColorMode(to: mode, depth: depth)
            func turnsClockwise(_ document: Document) -> Bool {
                let image = CPUComposite(document)
                return image.pixel(at: .init(x: 8, y: 2)).x > image.pixel(at: .init(x: 8, y: 14)).x
            }
            #expect(turnsClockwise(doc) == reflected)
            let changed = doc.updateEffectsAndFills()
            #expect(changed)
            #expect(turnsClockwise(doc) == reflected)
        }
    }

    @Test func nativeInksRefuseEvenAnEarlierStyle() throws {
        for format in [CMYKFormat.cmyk8, .cmyk16] {
            var doc = Document(size: size, inkFormat: format, profile: try PressFixtures.profile())
            doc.layers[0].style = LayerStyle()
            doc.layers[0].style?.usesCoverageDrawing = nil
            let changed = doc.updateEffectsAndFills()
            #expect(!changed)
            #expect(doc.layers[0].style?.usesCoverageDrawing == nil)
        }
    }
}
