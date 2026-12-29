import ChromaCore
import Foundation
import Metal
import Testing
@testable import ChromaRender

@Suite struct AdjustmentGPUParityTests {
    @Test(arguments: PixelFormat.allCases)
    func hueRangesMatchCPUAcrossRasterFormats(format: PixelFormat) throws {
        let result = try expectCPU(rangedHue(), format)
        #expect(result.pixel(atDocument: .zero) == SIMD4(0, 1, 0, 1))
    }

    @Test(arguments: PixelFormat.allCases)
    func changedFormulasMatchCPUAcrossRasterFormats(format: PixelFormat) throws {
        for adjustment in try hueVariants() + toneCurves + inkVariants { _ = try expectCPU(adjustment, format) }
    }

    /// Applies an adjustment to two ramps and compares every pixel with the CPU.
    private func expectCPU(_ adjustment: Adjustment, _ format: PixelFormat) throws -> RasterContent {
        var pixels = PixelBuffer(width: 256, height: 2)
        for x in 0..<pixels.width {
            let t = Float(x) / 255
            pixels.setPixel(x, 0, SIMD4(1, t, 0, 1))
            pixels.setPixel(x, 1, SIMD4(0.5, 0, 0.5 * t, 0.5))
        }
        let before = RasterContent(buffer: pixels, format: format)
        var after = before
        try FilterEngine().applyAdjustment(adjustment, to: &after, canvas: pixels.size, selection: nil)
        for y in 0..<pixels.height {
            for x in 0..<pixels.width {
                let point = IntPoint(x: x, y: y)
                if format == .rgba16u {
                    let original = try #require(before.exact16Pixel(at: point))
                    let result = try #require(after.exact16Pixel(at: point))
                    let expected = AdjustmentMath.apply(adjustment, to: SIMD4<Float>(original) / 65535)
                    #expect(result.w == original.w)
                    for i in 0..<3 { #expect(abs(Int(result[i]) - Int((expected[i] * 65535).rounded())) <= 1) }
                } else {
                    let original = before.pixel(atDocument: point)
                    let result = after.pixel(atDocument: point)
                    let alpha = original.w
                    let straight = SIMD4(original.x / alpha, original.y / alpha, original.z / alpha, 1)
                    let expected = AdjustmentMath.apply(adjustment, to: straight) * alpha
                    let tolerance: Float = format == .rgba32f ? 2e-6 : 1 / 255
                    for i in 0..<4 { #expect(abs(result[i] - expected[i]) <= tolerance) }
                }
            }
        }
        return after
    }

    @Test(arguments: [Float(0), 89, 147, 274, 358])
    func exact16NarrowOverlappingRangesAgreeWithCPU(degree: Float) throws {
        let size = IntSize(width: 512, height: 1)
        var params = HueSaturationParams()
        for range in [HueSaturationRange.reds, .blues] {
            params[range].boundaries = SIMD4(degree - 1, degree, degree + 1, degree + 2)
            params[range].hue = 177
            params[range].saturation = 83
            params[range].lightness = -23
        }
        let adjustment = Adjustment.hueSaturation(params)
        var before = RasterContent(format: .rgba16u)
        before.editExact16(in: IntRect(size: size)) { point, _ in
            let hue = degree - 1.25 + 3.5 * Float(point.x) / Float(size.width - 1)
            let c = RGBA(h: hue, s: 0.84, b: 0.92)
            return SIMD4(UInt16((c.r * 65535).rounded()), UInt16((c.g * 65535).rounded()),
                         UInt16((c.b * 65535).rounded()), 38503)
        }
        var after = before
        try FilterEngine().applyAdjustment(adjustment, to: &after, canvas: size, selection: nil)
        var maxError = 0
        for x in 0..<size.width {
            let point = IntPoint(x: x, y: 0)
            let original = try #require(before.exact16Pixel(at: point))
            let result = try #require(after.exact16Pixel(at: point))
            let expected = AdjustmentMath.apply(adjustment, to: SIMD4<Float>(original) / 65535)
            for i in 0..<3 {
                maxError = max(maxError, abs(Int(result[i]) - Int((expected[i] * 65535).rounded())))
            }
        }
        #expect(maxError <= 1)
    }

    /// An adjustment reads only the pixel it changes, so the tiles large layers are split into leave no trace.
    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f], [false, true])
    func tiledAdjustmentsMatchWholeOnes(format: PixelFormat, selected: Bool) throws {
        let size = IntSize(width: 300, height: 170)
        var pixels = PixelBuffer(size: size)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let alpha = Float((x + y) % 5) / 4
                pixels.setPixel(x, y, SIMD4(Float(x) / 299 * alpha, Float(y) / 169 * alpha, Float(x * y % 97) / 96 * alpha, alpha))
            }
        }
        var coverage = GrayBuffer(size: size)
        for i in coverage.data.indices { coverage.data[i] = UInt8(i % 256) }
        let selection = selected ? Selection(mask: coverage) : nil
        var map = GradientMapParams()
        map.dither = true
        let source = RasterContent(buffer: pixels, at: IntPoint(x: -20, y: 7), format: format)
        let whole = FilterEngine(), tiled = FilterEngine(tileLimit: 64)
        for adjustment in [Adjustment.invert, .gradientMap(map)] {
            for document in [format, .rgba8] {
                var expected = source, actual = source
                try whole.applyDocumentAdjustment(adjustment, to: &expected, canvas: size, selection: selection, mode: .rgb, pixelFormat: document)
                try tiled.applyDocumentAdjustment(adjustment, to: &actual, canvas: size, selection: selection, mode: .rgb, pixelFormat: document)
                let area = IntRect(x: -20, y: 7, width: size.width, height: size.height)
                #expect(actual.readFloatPixels(in: area) == expected.readFloatPixels(in: area))
                #expect(actual.readFloatPixels(in: area) != source.readFloatPixels(in: area))
            }
        }
        var mask = LayerMask(size: size, fill: 255), expectedMask = mask
        mask.buffer = coverage
        expectedMask.buffer = coverage
        #expect(try whole.applyAdjustment(.invert, to: &expectedMask, canvas: size, selection: selection))
        #expect(try tiled.applyAdjustment(.invert, to: &mask, canvas: size, selection: selection))
        #expect(mask.buffer.data == expectedMask.buffer.data && mask.buffer.data != coverage.data)
    }

    /// A mask stores only part of the canvas, and one tile can cover exactly that part after an earlier tile made the
    /// mask larger.
    @Test(arguments: [IntPoint(x: 128, y: 0), IntPoint(x: 64, y: 64), .zero])
    func tiledMaskEditsMatchWholeOnesAroundTheStoredPart(origin: IntPoint) throws {
        let canvas = IntSize(width: 192, height: 128)
        var mask = LayerMask(size: IntSize(width: 64, height: 64), fill: 255)
        mask.origin = origin
        for i in mask.buffer.data.indices { mask.buffer.data[i] = UInt8(i * 7 % 256) }
        let whole = FilterEngine(), tiled = FilterEngine(tileLimit: 64)
        func codes(_ mask: LayerMask) -> [UInt8] {
            (0..<canvas.area).map { mask.value(atDocument: IntPoint(x: $0 % canvas.width, y: $0 / canvas.width)) }
        }
        var expected = mask, actual = mask
        #expect(try whole.applyAdjustment(.invert, to: &expected, canvas: canvas, selection: nil))
        #expect(try tiled.applyAdjustment(.invert, to: &actual, canvas: canvas, selection: nil))
        #expect(codes(actual) == codes(expected))
        #expect(codes(actual) == codes(mask).map { 255 - $0 })
        expected = mask; actual = mask
        #expect(try whole.apply(.addNoise(amount: 40, gaussian: false, monochromatic: true, seed: 3), to: &expected, canvas: canvas, selection: nil))
        #expect(try tiled.apply(.addNoise(amount: 40, gaussian: false, monochromatic: true, seed: 3), to: &actual, canvas: canvas, selection: nil))
        #expect(codes(actual) == codes(expected))
    }

    /// Wider than a Metal texture can be.
    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func adjustmentsReachPastTheTextureLimit(format: PixelFormat) throws {
        let size = IntSize(width: 16_385, height: 3)
        var raster = RasterContent(buffer: PixelBuffer(width: size.width, height: size.height, fill: .white), format: format)
        let engine = FilterEngine()
        try engine.applyAdjustment(.invert, to: &raster, canvas: size, selection: nil)
        for x in [0, 4096, 16_384] { #expect(raster.pixel(atDocument: IntPoint(x: x, y: 2)) == SIMD4(0, 0, 0, 1)) }
        var mask = LayerMask(size: size, fill: 255)
        #expect(try engine.applyAdjustment(.invert, to: &mask, canvas: size, selection: nil))
        #expect(mask.buffer.data.allSatisfy { $0 == 0 })
        var empty = RasterContent(format: format)
        #expect(throws: FilterError.self) { try engine.applyAdjustment(.invert, to: &empty, canvas: size, selection: nil) }
    }

    @Test func everyAdjustmentMatchesCPU() throws {
        let context = MetalContext.shared
        let gpu = AdjustmentGPU(context: context)
        var pixels = PixelBuffer(width: 256, height: 17)
        for y in 0..<pixels.height {
            for x in 0..<pixels.width {
                let color = RGBA(r: Float(x) / 255, g: Float((x * 3 + 17 * y) % 256) / 255,
                                 b: Float((x * 7 + 47 * y) % 256) / 255, a: Float(y) / 16)
                pixels.setPixel(x, y, color.premultiplied)
            }
        }
        let source = try context.makeTexture(pixels)
        let out = try context.makeTexture(width: pixels.width, height: pixels.height)
        let variants = AdjustmentKind.allCases.map(\.defaultValue) + configuredAdjustments() + toneCurves + inkVariants + (try hueVariants())
        for adjustment in variants {
            var expected = pixels
            AdjustmentMath.apply(adjustment, to: &expected)
            let command = try context.makeFrameCommand(label: "Adjustment parity")
            try gpu.encode(adjustment, input: source, output: out, origin: .zero, frameCommand: command)
            try command.complete()
            let result = context.readback(out)
            var maxDifference: Float = 0
            for (i, pair) in zip(result.data, expected.data).enumerated() {
                let (actual, reference) = pair
                let alpha = Float(expected.data[i / 4 * 4 + 3])
                let error = abs(Float(actual) - Float(reference))
                maxDifference = max(maxDifference, alpha > 0 && i % 4 != 3 ? error / alpha : error)
            }
            #expect(maxDifference <= 1 / 255, "\(adjustment) had max straight RGB difference \(maxDifference)")
        }
    }

    @Test(arguments: frameBackends)
    func exposureRoundTripsFloat32(_ backend: String) throws {
        let context = try MetalContext(frameBackend: backend)
        if backend == "metal4" { try #require(context.metal4Frames != nil) }
        let values: [Float] = [-4, -0.5, 0, 0.001, 0.5, 1, 4, 100]
        let bounds = IntRect(x: 0, y: 0, width: values.count, height: 1)
        let pixels = values.map { SIMD4<Float>($0, $0, $0, 1) }
        let source = raster(pixels, in: bounds)
        var positive = ExposureParams(), negative = ExposureParams()
        positive.exposure = 1
        negative.exposure = -1
        let layers = [Layer(name: "Paint", content: .pixels(source)),
                      Layer(name: "Brighten", content: .adjustment(.exposure(positive))),
                      Layer(name: "Darken", content: .adjustment(.exposure(negative)))]
        let document = Document(size: bounds.size, pixelFormat: .rgba32f, layers: layers, background: nil)
        let composite = try renderFloat(document, context: context)
        let engine = FilterEngine(context: context)
        var edited = source
        for setting in [positive, negative] {
            try engine.applyAdjustment(Adjustment.exposure(setting).resolved(for: document.colorProfile),
                                       to: &edited, canvas: bounds.size, selection: nil)
        }
        for (expected, pair) in zip(pixels, zip(composite, edited.readFloatPixels(in: bounds))) {
            for actual in [pair.0, pair.1] {
                #expect(abs(actual.x - expected.x) <= expected.x.ulp * 3, "\(backend): \(expected) → \(actual)")
                #expect(actual.w == expected.w)
            }
        }
    }

    @Test(arguments: frameBackends)
    func float32AdjustmentsAgreeWithCPU(_ backend: String) throws {
        let context = try MetalContext(frameBackend: backend)
        if backend == "metal4" { try #require(context.metal4Frames != nil) }
        let engine = FilterEngine(context: context)
        let values: [Float] = [-Float.greatestFiniteMagnitude, -0.5, 0, 1e-4, 0.5, 1, 1.0001, 4, 1000,
                               .greatestFiniteMagnitude]
        var samples: [SIMD4<Float>] = []
        for value in values {
            samples.append(SIMD4(value, value, value, 1))
            samples.append(SIMD4(value * 0.25, 0.11, -0.025, 0.5))
        }
        samples.append(.zero)
        let bounds = IntRect(x: 0, y: 0, width: samples.count, height: 1)
        let source = raster(samples, in: bounds)
        let paint = Layer(name: "Paint", content: .pixels(source))
        var extremeExposure = ExposureParams()
        extremeExposure.exposure = 20
        extremeExposure.offset = -0.5
        extremeExposure.gamma = 0.01
        let identityKinds: [AdjustmentKind] = [.brightnessContrast, .levels, .curves, .exposure, .vibrance,
                                                .hueSaturation, .colorBalance, .channelMixer, .selectiveColor]
        var neutralPhoto = PhotoFilterParams()
        neutralPhoto.density = 0
        var neutralLegacy = BrightnessContrastParams()
        neutralLegacy.useLegacy = true
        let extraIdentities: [Adjustment] = [.photoFilter(neutralPhoto), .brightnessContrast(neutralLegacy)]
        let identities = identityKinds.map(\.defaultValue) + extraIdentities
        let variants = AdjustmentKind.allCases.map(\.defaultValue) + configuredAdjustments() + extraIdentities
            + [.exposure(extremeExposure)] + toneCurves + inkVariants + (try hueVariants())
        for adjustment in variants {
            let identity = identities.contains(adjustment)
            let layer = Layer(name: "Adjustment", content: .adjustment(adjustment))
            let document = Document(size: bounds.size, pixelFormat: .rgba32f, layers: [paint, layer], background: nil)
            let resolved = adjustment.resolved(for: document.colorProfile)
            let composite = try renderFloat(document, context: context)
            var edited = source
            try engine.applyAdjustment(resolved, to: &edited, canvas: bounds.size, selection: nil)
            let destructive = edited.readFloatPixels(in: bounds)
            let cpu = CPUComposite(document)
            for (index, source) in samples.enumerated() {
                let reference = cpu.pixel(at: IntPoint(x: index, y: 0))
                for actual in [composite[index], destructive[index]] {
                    #expect(actual.w == source.w)
                    if source.w == 0 { #expect(actual == .zero) }
                    if identity { #expect(actual == source) }
                    for channel in 0..<3 {
                        #expect(actual[channel].isFinite && reference[channel].isFinite)
                        // Normalized hue and curve arithmetic can differ by a few ulps between CPU and Metal.
                        // Metal flushes subnormal numbers, which a channel becomes when it is divided by a peak near the Float32 limit.
                        let flushed = max(source.x, source.y, source.z) / source.w * Float.leastNormalMagnitude
                        let tolerance = max(abs(reference[channel]) * 3e-5, 3e-6, flushed.isFinite ? flushed : 0)
                        #expect(abs(actual[channel] - reference[channel]) <= tolerance,
                                "\(backend) \(adjustment.kind) on \(source): CPU \(reference), GPU \(actual)")
                    }
                }
            }
        }
    }

    @Test func selectionMixesOppositeFloat32Extremes() throws {
        let bounds = IntRect(x: 0, y: 0, width: 1, height: 1)
        let alpha: Float = 0.75
        let value = Float.greatestFiniteMagnitude * alpha
        var source = raster([SIMD4(value, value, value, alpha)], in: bounds)
        let selection = Selection(mask: GrayBuffer(size: bounds.size, value: 128))
        try FilterEngine().applyAdjustment(.invert, to: &source, canvas: bounds.size, selection: selection)
        let actual = source.pixel(atDocument: .zero)
        let weight: Float = 128 / 255
        let expected = value * (1 - weight) - value * weight
        #expect(actual == SIMD4(expected, expected, expected, alpha))
    }

    @Test func unboundedToneExtensionsKeepTheirEndpoints() {
        let bounds = IntRect(x: 0, y: 0, width: 1, height: 1)
        func evaluate(_ adjustment: Adjustment, _ straight: SIMD4<Float>) -> SIMD4<Float> {
            let associated = SIMD4(straight.x * straight.w, straight.y * straight.w, straight.z * straight.w, straight.w)
            let paint = Layer(name: "Paint", content: .pixels(raster([associated], in: bounds)))
            let edit = Layer(name: "Adjustment", content: .adjustment(adjustment))
            let document = Document(size: bounds.size, pixelFormat: .rgba32f, layers: [paint, edit], background: nil)
            let sample = CPUComposite(document).pixel(at: .zero)
            return SIMD4(sample.x / sample.w, sample.y / sample.w, sample.z / sample.w, sample.w)
        }

        var levels = LevelsParams()
        levels.rgb.outputBlack = 0.25
        levels.rgb.outputWhite = 0.75
        var curves = CurvesParams()
        curves.rgb = [CurvePoint(0.25, 0.375), CurvePoint(0.75, 0.625)]
        for adjustment in [Adjustment.levels(levels), .curves(curves)] {
            let actual = evaluate(adjustment, SIMD4(-0.5, 1, 4, 0.5))
            #expect(actual == SIMD4(0, 0.75, 2.25, 0.5))
        }
        let gray = SIMD4<Float>(1000, 1000, 1000, 1)
        for adjustment in [Adjustment.desaturate, .blackAndWhite(.init())] {
            #expect(evaluate(adjustment, gray) == gray)
        }
    }

    private func raster(_ pixels: [SIMD4<Float>], in bounds: IntRect) -> RasterContent {
        var source = RasterContent(format: .rgba32f)
        pixels.withUnsafeBufferPointer { source.writeFloatPixels($0, stride: bounds.width, in: bounds) }
        return source
    }

    private func renderFloat(_ document: Document, context: MetalContext) throws -> [SIMD4<Float>] {
        let plan = RenderLayer.plan(document)
        let styles = LayerStyleCache(), cache = LayerTextureCache()
        _ = styles.prepare(plan, canvas: document.bounds, light: document.globalLight, scopeChanged: false)
        let command = try context.makeFrameCommand(label: "Float32 adjustment composite")
        let output = try context.makeCompositeTexture(document.size, storage: .shared, format: .rgba32Float)
        try cache.prepare(plan, region: document.bounds, context: context, styleBounds: styles)
        let pass = try CompositePass(context: context, command: command, cache: cache, styles: styles, float32Readback: true)
        try pass.encode(plan, into: CompositePlane(texture: output, origin: .zero), region: document.bounds)
        pass.finish()
        try command.complete()
        var result = [SIMD4<Float>](repeating: .zero, count: document.bounds.area)
        result.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { return }
            output.getBytes(address, bytesPerRow: document.size.width * MemoryLayout<SIMD4<Float>>.stride,
                            from: MTLRegionMake2D(0, 0, document.size.width, document.size.height), mipmapLevel: 0)
        }
        return result
    }

    /// Both formulas of an adjustment.
    private func formulas(_ adjustments: [Adjustment]) -> [Adjustment] {
        adjustments + adjustments.map { adjustment in
            var earlier = adjustment
            earlier.usesEarlierFormula = true
            return earlier
        }
    }

    private var toneCurves: [Adjustment] {
        formulas([(-40, -45), (-150, 100), (150, -50), (150, 100), (23, 70)].map {
            .brightnessContrast(.init(brightness: $0.0, contrast: $0.1))
        })
    }

    /// Selective Color with Black next to other inks, relative and absolute.
    private var inkVariants: [Adjustment] {
        var params = SelectiveColorParams()
        params.ranges = [.reds: SIMD4(-60, 40, 100, 55), .blacks: SIMD4(30, -100, -20, -45), .neutrals: SIMD4(25, -35, 10, 70)]
        var absolute = params
        absolute.absolute = true
        return formulas([.selectiveColor(params), .selectiveColor(absolute)])
    }

    /// Every shader path of Hue/Saturation: Master alone or with ranges, lightness alone or with other shifts, both formulas.
    private func hueVariants() throws -> [Adjustment] {
        guard case .hueSaturation(let ranged) = try rangedHue() else { return [] }
        var master = HueSaturationParams()
        master.lightness = -35
        var lighter = master, mixed = ranged, light = HueSaturationParams()
        (lighter.lightness, lighter.hue, lighter.saturation) = (62, -100, 40)
        (mixed.lightness, mixed.hue, mixed.saturation) = (-28, 21, -15)
        mixed[.blues].lightness = 100
        light[.reds].lightness = -70
        light[.greens].lightness = 100
        light[.cyans].lightness = 45
        var strong = ranged, vivid = HueSaturationParams()
        (strong.saturation, vivid.saturation) = (45, 100)
        strong[.yellows].saturation = 80
        var tint = lighter
        tint.colorize = true
        return formulas([ranged, master, lighter, mixed, light, strong, vivid, tint].map(Adjustment.hueSaturation))
    }

    private func rangedHue() throws -> Adjustment {
        let data = Data(#"""
            {"colorize":false,"hue":0,"saturation":0,"lightness":0,"ranges":{
              "reds":{"hue":120,"saturation":0,"lightness":0,"boundaries":[310,330,25,52]},
              "yellows":{"hue":-38,"saturation":-20,"lightness":15,"boundaries":[11,30,60,85]}
            }}
            """#.utf8)
        return .hueSaturation(try JSONDecoder().decode(HueSaturationParams.self, from: data))
    }

    /// Preserve Luminosity on extended colors: a luminance past black or white has only that color to keep.
    @Test func preservedLuminosityPastTheRangeIsBlackOrWhite() throws {
        let white = SIMD3<Float>(repeating: 1), black = SIMD3<Float>.zero
        let cases: [(color: SIMD3<Float>, expected: SIMD3<Float>?)] = [
            (SIMD3(2, 2, 2), white), (SIMD3(1.01, 1.01, 1.01), white), (SIMD3(64, 64, 64), white),
            (SIMD3(4, 2, 1), white), (SIMD3(0.5, 3, -0.25), white),
            (SIMD3(-0.5, -0.5, -0.5), black), (SIMD3(-0.01, -0.01, -0.01), black),
            (SIMD3(-2, 0.25, 0), black), (SIMD3(0.5, -1, 0.25), black),
            (white, white), (black, black),
            // The luminance is inside the range even though a channel is not, so the color is fitted around it.
            (SIMD3(1.5, 0.25, 0.25), nil), (SIMD3(-0.25, 0.75, 0.5), nil), (SIMD3(0.5, 0.5, 0.5), nil),
        ]
        var balance = ColorBalanceParams()
        balance.shadows = SIMD3(27, 56, -14)
        balance.midtones = SIMD3(-20, -9, 13)
        balance.highlights = SIMD3(-9, 80, -20)
        var photo = PhotoFilterParams()
        photo.density = 55

        let context = MetalContext.shared
        let gpu = AdjustmentGPU(context: context)
        var pixels = PixelBuffer(width: cases.count, height: 1)
        for (x, sample) in cases.enumerated() { pixels.setPixel(x, 0, SIMD4(sample.color, 1)) }
        let source = try context.makeTexture(pixels)
        let out = try context.makeTexture(width: pixels.width, height: 1)
        // Both start from neutral settings too, where only the luminosity step can change a pixel.
        for adjustment in [Adjustment.colorBalance(ColorBalanceParams()), .colorBalance(balance),
                           .photoFilter(PhotoFilterParams()), .photoFilter(photo)] {
            var cpu = pixels
            AdjustmentMath.apply(adjustment, to: &cpu)
            let command = try #require(context.queue.makeCommandBuffer())
            try gpu.encode(adjustment, input: source, output: out, commandBuffer: command)
            command.commit()
            command.waitUntilCompleted()
            try #require(command.status == .completed)
            let rendered = context.readback(out)
            for (x, sample) in cases.enumerated() {
                let onCPU = cpu.pixel(x, 0), onGPU = rendered.pixel(x, 0)
                #expect((onCPU - onGPU).max() <= 1 / 255 && (onGPU - onCPU).max() <= 1 / 255,
                        "\(adjustment) on \(sample.color): CPU \(onCPU), GPU \(onGPU)")
                let weights = SIMD3<Float>(0.299, 0.587, 0.114)
                let luma = { (c: SIMD4<Float>) in c.x * weights.x + c.y * weights.y + c.z * weights.z }
                let wanted = sample.expected ?? SIMD3(repeating: luma(SIMD4(sample.color, 1)))
                for (name, result) in [("CPU", onCPU), ("GPU", onGPU)] {
                    if sample.expected != nil {
                        #expect(abs(result.x - wanted.x) <= 1 / 255 && abs(result.y - wanted.y) <= 1 / 255
                                    && abs(result.z - wanted.z) <= 1 / 255,
                                "\(name) \(adjustment) turned \(sample.color) into \(result)")
                    } else {
                        #expect(abs(luma(result) - wanted.x) <= 1 / 255,
                                "\(name) \(adjustment) moved the luminance of \(sample.color): \(result)")
                    }
                }
            }
        }
    }

    private func configuredAdjustments() -> [Adjustment] {
        let brightness = BrightnessContrastParams(brightness: 105, contrast: 70)
        var legacy = brightness
        legacy.useLegacy = true
        var levels = LevelsParams()
        levels.rgb.gamma = 1.8
        levels.blue.inputBlack = 0.125
        levels.blue.outputWhite = 0.75
        levels.green.inputWhite = 0.72
        var curves = CurvesParams()
        curves.red = [CurvePoint(0, 0.25), CurvePoint(0.25, 0.9), CurvePoint(0.8, 0.25), CurvePoint(1, 0.9)]
        curves.rgb = [CurvePoint(0, 0.15), CurvePoint(0.498, 0.15), CurvePoint(0.5, 0.85), CurvePoint(1, 1)]
        var exposure = ExposureParams()
        exposure.exposure = 2
        exposure.offset = -0.025
        exposure.gamma = 0.7
        var film = exposure
        film.toneGamma = 1.8
        var vibrance = VibranceParams()
        vibrance.vibrance = 82
        vibrance.saturation = -19
        var oldVibrance = vibrance, muted = vibrance
        oldVibrance.usesEarlierFormula = true
        muted.vibrance = -67
        muted.saturation = 25
        var hue = HueSaturationParams()
        hue.hue = 132
        hue.saturation = 72
        hue.lightness = -19
        var colorize = hue
        colorize.colorize = true
        var balance = ColorBalanceParams()
        balance.shadows = SIMD3(27, 56, -14)
        balance.midtones = SIMD3(-20, -9, 13)
        balance.highlights = SIMD3(-9, 80, -20)
        var blackWhite = BlackWhiteParams()
        blackWhite.reds = 60
        blackWhite.cyans = -20
        blackWhite.tint = RGBA(r: 0.7, g: 0.5, b: 0.25, a: 0.9)
        var photo = PhotoFilterParams()
        photo.density = 55
        photo.preserveLuminosity = false
        var mixer = ChannelMixerParams()
        mixer.monochrome = true
        mixer.red = SIMD4(30, -10, 120, 5)
        var selective = SelectiveColorParams()
        for (i, range) in SelectiveColorRange.allCases.enumerated() {
            selective.ranges[range] = SIMD4(Float(i) * 4, -24, 40, 15)
        }
        var absolute = selective
        absolute.absolute = true
        var gradient = GradientMapParams()
        gradient.gradient = Gradient(stops: [
            .init(location: 0, color: RGBA(r: 0, g: 0, b: 1), midpoint: 0.05),
            .init(location: 0.498, color: RGBA(r: 1, g: 0, b: 0)),
            .init(location: 0.5, color: .white),
            .init(location: 1, color: RGBA(r: 0, g: 0.9, b: 0.2)),
        ])
        gradient.reverse = true
        gradient.dither = true
        return [.brightnessContrast(brightness), .brightnessContrast(legacy), .levels(levels), .curves(curves),
                .exposure(exposure), .exposure(film), .vibrance(vibrance), .vibrance(oldVibrance), .vibrance(muted), .hueSaturation(hue), .hueSaturation(colorize),
                .colorBalance(balance), .blackAndWhite(blackWhite), .photoFilter(photo), .channelMixer(mixer),
                .selectiveColor(selective), .selectiveColor(absolute), .gradientMap(gradient), .posterize(levels: 255)]
    }
}
