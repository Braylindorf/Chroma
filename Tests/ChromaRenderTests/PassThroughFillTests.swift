import ChromaCore
import simd
import Testing
@testable import ChromaRender

/// Pass Through groups with Fill below 100%.
@Suite struct PassThroughFillTests {
    private static let size = IntSize(width: 8, height: 2)

    private func paint(_ name: String, _ color: RGBA, in columns: Range<Int> = 0..<8, _ format: PixelFormat = .rgba16f) -> Layer {
        var buffer = PixelBuffer(size: Self.size)
        for y in 0..<Self.size.height { for x in columns { buffer.setPixel(x, y, color.premultiplied) } }
        return .pixels(name, buffer: buffer, format: format)
    }

    /// Both renderers, which have to agree.
    private func pixels(_ document: Document, _ note: String) -> [SIMD4<Float>] {
        let metal = Compositor().flatten(document), cpu = CPUComposite(document)
        return (0..<Self.size.width).map { x in
            let color = metal.pixel(x, 1), reference = cpu.pixel(at: IntPoint(x: x, y: 1))
            #expect(simd_reduce_max(simd_abs(color - reference)) <= 1.5 / 255, "\(note), column \(x): \(color) on Metal, \(reference) on the CPU")
            return color
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f])
    func anAdjustmentChangesOnlyTheGroupsOwnPixels(_ format: PixelFormat) {
        let ground = paint("Ground", RGBA(r: 0.8, g: 0.6, b: 0.4), format), child = paint("Child", RGBA(r: 0.2, g: 0.9, b: 0.5), in: 0..<4, format)
        var group = Layer.group("Group", children: [child, Layer(name: "Invert", content: .adjustment(.invert))])
        (group.opacity, group.fillOpacity) = (0.5, 0.4)
        var mask = LayerMask(size: Self.size)
        for y in 0..<Self.size.height { mask.buffer[0, y] = 0; mask.buffer[1, y] = 128 }
        group.mask = mask
        for mode in [ColorMode.rgb, .grayscale] {
            var document = Document(size: Self.size, pixelFormat: format, layers: [ground, group])
            document.colorMode = mode
            let result = pixels(document, "\(format) \(mode)")
            for x in 0..<Self.size.width {
                let below = SIMD4<Float>(0.8, 0.6, 0.4, 1), adjusted = SIMD4<Float>(0.8, 0.1, 0.5, 1)
                let weight: Float = x >= 4 || x == 0 ? 0 : x == 1 ? 0.2 * 128 / 255 : 0.2
                var expected = below + (adjusted - below) * weight
                if mode == .grayscale { let l = simd_dot(expected, SIMD4(0.299, 0.587, 0.114, 0)); expected = SIMD4(l, l, l, 1) }
                #expect(simd_reduce_max(simd_abs(result[x] - expected)) <= 1.5 / 255, "\(format) \(mode), column \(x): \(result[x])")
            }
        }
    }

    @Test func anAdjustmentAloneInTheGroupLeavesTheImage() {
        var exposure = ExposureParams()
        exposure.exposure = -3.5
        var group = Layer.group("Group", children: [Layer(name: "Darken", content: .adjustment(.exposure(exposure)))])
        group.fillOpacity = 0.4
        let result = pixels(Document(size: Self.size, layers: [paint("Ground", RGBA(r: 0.8, g: 0.6, b: 0.4)), group]), "adjustment")
        #expect(simd_reduce_max(simd_abs(result[3] - SIMD4(0.8, 0.6, 0.4, 1))) < 1 / 255, "\(result[3])")
    }

    /// A soft child in Lighter Color, over a backdrop that wins the comparison in the first two samples and loses in the third.
    @Test func aBlendModeSeesTheBackdropInProportionToFill() {
        let samples: [(alpha: Float, backdrop: SIMD3<Float>, expected: SIMD3<Float>)] = [
            (65, SIMD3(255, 190, 190), SIMD3(242, 193, 193)),
            (109, SIMD3(255, 146, 146), SIMD3(237, 154, 154)),
            (199, SIMD3(255, 56, 56), SIMD3(161, 129, 129)),
        ]
        for sample in samples {
            let b = sample.backdrop / 255
            var child = paint("Child", RGBA(r: 0, g: 254.0 / 255, b: 1, a: sample.alpha / 255))
            child.blendMode = .lighterColor
            var group = Layer.group("Group", children: [child])
            group.fillOpacity = 120.0 / 255
            let result = pixels(Document(size: Self.size, layers: [paint("Ground", RGBA(r: b.x, g: b.y, b: b.z)), group]), "\(sample.alpha)")[2]
            let color = SIMD3(result.x, result.y, result.z) * 255
            #expect(simd_reduce_max(simd_abs(color - sample.expected)) <= 1.25, "\(sample.alpha): \(color)")
        }
    }

    @Test func renderersAgreeOnNestedAndClippedContent() {
        let ground = paint("Ground", RGBA(r: 0.7, g: 0.5, b: 0.3, a: 0.75))
        for mode in BlendMode.allCases where mode != .passThrough && mode != .dissolve {
            var soft = paint("Soft", RGBA(r: 0.3, g: 0.8, b: 0.55, a: 0.6), in: 0..<5)
            (soft.blendMode, soft.fillOpacity) = (mode, 0.7)
            var clip = paint("Clip", RGBA(r: 0.9, g: 0.2, b: 0.4, a: 0.5), in: 2..<8)
            clip.isClippingMask = true
            var top = paint("Top", RGBA(r: 0.4, g: 0.6, b: 0.2), in: 3..<7)
            (top.blendMode, top.opacity) = (mode, 0.5)
            var inner = Layer.group("Inner", children: [top])
            inner.opacity = 0.6
            for fill in [Float(0.3), 0.9] {
                var group = Layer.group("Group", children: [soft, clip, inner])
                group.fillOpacity = fill
                _ = pixels(Document(size: Self.size, layers: [ground, group]), "\(mode) at \(fill)")
            }
        }
    }

    @Test func aFullGroupStillAdjustsTheImage() {
        var group = Layer.group("Group", children: [Layer(name: "Invert", content: .adjustment(.invert))])
        group.opacity = 0.5
        let result = pixels(Document(size: Self.size, layers: [paint("Ground", RGBA(r: 0.8, g: 0.6, b: 0.4)), group]), "opacity")
        #expect(simd_reduce_max(simd_abs(result[3] - SIMD4(0.5, 0.5, 0.5, 1))) < 1 / 255, "\(result[3])")
    }
}
