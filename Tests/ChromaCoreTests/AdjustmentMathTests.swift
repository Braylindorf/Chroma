import ChromaCore
import Foundation
import Testing

@Suite struct AdjustmentMathTests {
    private func check(_ adjustment: Adjustment, _ input: SIMD3<Float>, _ expected: SIMD3<Float>,
                       tolerance: Float = 0.0001, source: SourceLocation = #_sourceLocation) {
        let value = AdjustmentMath.apply(adjustment, to: SIMD4(input, 0.375))
        #expect((SIMD3(value.x, value.y, value.z) - expected).indices.allSatisfy {
            abs(value[$0] - expected[$0]) <= tolerance
        }, sourceLocation: source)
        #expect(value.w == 0.375, sourceLocation: source)
    }

    @Test func neutralParametersPreserveColors() {
        let pixel = SIMD3<Float>(0.125, 0.4, 0.875)
        let kinds: [AdjustmentKind] = [.brightnessContrast, .levels, .curves, .exposure, .vibrance, .hueSaturation,
                                       .colorBalance, .channelMixer, .selectiveColor]
        for kind in kinds { check(kind.defaultValue, pixel, pixel) }
        check(.exposure(.init()), .zero, .zero)
        var photo = PhotoFilterParams()
        photo.density = 0
        check(.photoFilter(photo), pixel, pixel)
    }

    @Test func tonalOperatorsAndLUTs() throws {
        var brightness = BrightnessContrastParams(brightness: 127.5)
        // Straight up to 58%, then the shoulder.
        check(.brightnessContrast(brightness), SIMD3(0, 0.1, 1), SIMD3(0, 0.222506, 1))
        brightness.useLegacy = true
        check(.brightnessContrast(brightness), SIMD3(0, 0.25, 1), SIMD3(0.5, 0.75, 1))

        var levels = LevelsParams()
        levels.red.inputBlack = 0.25
        levels.red.inputWhite = 0.75
        levels.red.gamma = 2
        levels.rgb.outputBlack = 0.1
        levels.rgb.outputWhite = 0.9
        check(.levels(levels), SIMD3(0.375, 0.5, 0.75), SIMD3(0.5, 0.5, 0.7))
        let lut = try #require(AdjustmentMath.channelLUTs(.levels(levels), count: 9))
        #expect(abs(lut.r[3] - 0.5) < 0.0001)
        #expect(abs(lut.g[6] - 0.7) < 0.0001)

        var curves = CurvesParams()
        curves.red = [CurvePoint(0, 0), CurvePoint(0.5, 0.8), CurvePoint(1, 1)]
        let curve = AdjustmentMath.curveLUT(curves.red, count: 5)
        #expect(curve[0] == 0 && curve[2] == 0.8 && curve[4] == 1)
        #expect(curve[1] > 0.4 && curve[1] < 0.8)
        check(.curves(curves), SIMD3(0.25, 0.5, 0.75), SIMD3(curve[1], 0.5, 0.75))
        #expect(AdjustmentMath.curveLUT([], count: 3) == [0, 0.5, 1])
        #expect(AdjustmentMath.curveLUT([CurvePoint(0.5, 0.25)], count: 3) == [0.25, 0.25, 0.25])

        var exposure = ExposureParams()
        exposure.exposure = 1
        check(.exposure(exposure), SIMD3(0, 0.5, 1), SIMD3(0, 0.685176, 1))
    }

    @Test(arguments: [-50, -12, -100, 40] as [Float], [-150, -95, 0, 60, 150] as [Float])
    func contrastKeepsBlackAndWhite(_ contrast: Float, _ brightness: Float) {
        let adjustment = Adjustment.brightnessContrast(.init(brightness: brightness, contrast: contrast))
        check(adjustment, .zero, .zero, tolerance: 0)
        check(adjustment, SIMD3(repeating: 1), SIMD3(repeating: 1), tolerance: 0)
        let curve = AdjustmentMath.channelLUTs(adjustment, count: 1025)?.r ?? []
        #expect(curve.count == 1025 && zip(curve, curve.dropFirst()).allSatisfy { $0 <= $1 }, "tones keep their order")
    }

    @Test func negativeContrastMovesTonesTowardTheMiddle() {
        let soft = Adjustment.brightnessContrast(.init(contrast: -50))
        check(soft, SIMD3(0.25, 0.5, 0.75), SIMD3(0.29875, 0.5, 0.70125))
    }

    /// Tones measured in the merged image of layered files, from 0 to 255.
    @Test(arguments: [
        (-95, -50, [0, 6, 29, 55, 67, 82, 94, 109, 124, 139, 184, 255]),
        (-31, 47, [0, 4, 24, 54, 72, 99, 122, 152, 181, 204, 237, 255]),
        (23, 70, [0, 5, 31, 79, 110, 157, 188, 215, 235, 245, 253, 255]),
        (150, -21, [0, 23, 106, 188, 215, 236, 245, 251, 253, 254, 255, 255]),
    ] as [(Float, Float, [Float])])
    func brightnessAndContrastMatchMeasuredTones(_ brightness: Float, _ contrast: Float, _ expected: [Float]) {
        let adjustment = Adjustment.brightnessContrast(.init(brightness: brightness, contrast: contrast))
        guard let curve = AdjustmentMath.channelLUTs(adjustment, count: 256)?.r else { Issue.record("no curve"); return }
        for (tone, value) in zip([0, 8, 40, 80, 100, 128, 150, 175, 200, 220, 245, 255], expected) {
            let result: Float = curve[tone] * 255
            #expect(abs(result - value) < 2.6, "\(tone) becomes \(result) instead of \(value)")
        }
    }

    @Test(arguments: [1, 40, 110.5, 150] as [Float])
    func negativeBrightnessReversesThePositiveAmount(_ brightness: Float) {
        let up = BrightnessContrastCurve(.init(brightness: brightness)), down = BrightnessContrastCurve(.init(brightness: -brightness))
        for step in 0...1000 {
            let tone = Double(step) / 1000
            #expect(abs(up(down(tone)) - tone) < 1e-9)
        }
    }

    /// Matching interior swatches in a pair of PSDs with and without the clipped adjustment.
    @Test func vibranceKeepsTheMeasuredHighlights() {
        var p = VibranceParams()
        p.vibrance = 25
        for (before, after) in [(SIMD3<Float>(232, 137, 108), SIMD3<Float>(232, 134, 103)),
                                (SIMD3(134, 105, 108), SIMD3(135, 104, 108)),
                                (SIMD3(206, 89, 120), SIMD3(206, 84, 117)),
                                (SIMD3(216, 91, 120), SIMD3(216, 86, 117))] {
            check(.vibrance(p), before / 255, after / 255, tolerance: 1.5 / 255)
        }
        p.vibrance = 20
        p.saturation = -10
        check(.vibrance(p), SIMD3(121, 160, 203) / 255, SIMD3(120, 157, 199) / 255, tolerance: 2 / 255)
        p.vibrance = 64
        p.saturation = 36
        check(.vibrance(p), SIMD3(140, 120, 95) / 255, SIMD3(148, 117, 70) / 255, tolerance: 3 / 255)
    }

    @Test func hueVibranceAndColorBalance() {
        var hue = HueSaturationParams()
        hue.hue = 120
        check(.hueSaturation(hue), SIMD3(1, 0, 0), SIMD3(0, 1, 0))
        hue.saturation = -100
        check(.hueSaturation(hue), SIMD3(1, 0, 0), SIMD3(repeating: 0.5))
        hue.colorize = true
        hue.saturation = 100
        check(.hueSaturation(hue), SIMD3(repeating: 0.5), SIMD3(0, 1, 0))

        var vibrance = VibranceParams()
        vibrance.vibrance = -50
        check(.vibrance(vibrance), SIMD3(0.25, 0.75, 0.75), SIMD3(0.3125, 0.6875, 0.6875))
        vibrance.vibrance = 100
        vibrance.usesEarlierFormula = true
        check(.vibrance(vibrance), SIMD3(0.25, 0.75, 0.75), SIMD3(0.125, 0.875, 0.875))
        let orange = AdjustmentMath.apply(.vibrance(vibrance), to: SIMD4(0.75, 0.49, 0.25, 1))
        #expect(orange.x < 0.8)
        check(.vibrance(vibrance), SIMD3(0, 1, 0), SIMD3(0, 1, 0))

        var balance = ColorBalanceParams()
        balance.midtones.x = 20
        balance.preserveLuminosity = false
        check(.colorBalance(balance), SIMD3(repeating: 0.5), SIMD3(0.7, 0.5, 0.5))
        balance.preserveLuminosity = true
        check(.colorBalance(balance), SIMD3(repeating: 0.5), SIMD3(0.6402, 0.4402, 0.4402))
    }

    /// RGB8 swatches from the four masked strips of a PSD and its merged image.
    @Test(arguments: [
        (31, 100, -47, SIMD3(5, 4, 247), SIMD3(134, 69, 0)),
        (-106, 25, 46, SIMD3(87, 255, 44), SIMD3(190, 184, 212)),
        (-154, 66, -24, SIMD3(5, 3, 247), SIMD3(33, 103, 158)),
        (-118, 45, 14, SIMD3(255, 250, 9), SIMD3(105, 102, 197)),
    ] as [(Float, Float, Float, SIMD3<Float>, SIMD3<Float>)])
    func colorizeMatchesMergedSwatches(_ hue: Float, _ saturation: Float, _ lightness: Float,
                                       _ before: SIMD3<Float>, _ after: SIMD3<Float>) {
        var p = HueSaturationParams()
        (p.colorize, p.hue, p.saturation, p.lightness) = (true, hue, saturation, lightness)
        check(.hueSaturation(p), before / 255, after / 255, tolerance: 3 / 255)
    }

    @Test func colorizeUsesTheSameLightnessForGrayAndColorRamps() {
        var p = HueSaturationParams()
        (p.colorize, p.hue, p.saturation) = (true, 120, 100)
        for step in 0...16 {
            let t = Float(step) / 16, span = min(t, 1 - t)
            let green = SIMD3(t - span, t + span, t - span)
            check(.hueSaturation(p), SIMD3(repeating: t), green)
            check(.hueSaturation(p), SIMD3(t - span, t, t + span), green)
        }
    }

    @Test func hueSaturationReadsAndWritesMasterOnlyData() throws {
        let old = Data(#"{"colorize":false,"hue":37,"lightness":-4,"saturation":22}"#.utf8)
        var decoded = try JSONDecoder().decode(HueSaturationParams.self, from: old)
        #expect(decoded.hue == 37 && decoded.lightness == -4 && decoded.saturation == 22 && !decoded.colorize)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(decoded) == old)
        decoded[.reds].hue = 10
        #expect(try encoder.encode(decoded) != old)
        decoded[.reds].hue = 0
        #expect(try encoder.encode(decoded) == old)
        #expect(HueSaturationParams().isIdentity)
    }

    @Test func hueRangesUseLinearFadesAndWrapAroundZero() throws {
        let data = Data(#"""
            {"colorize":false,"hue":0,"saturation":0,"lightness":0,"ranges":{
              "reds":{"hue":0,"saturation":0,"lightness":-50,"boundaries":[315,330,30,45]}
            }}
            """#.utf8)
        let adjustment = Adjustment.hueSaturation(try JSONDecoder().decode(HueSaturationParams.self, from: data))
        let samples: [(SIMD3<Float>, Float)] = [
            (SIMD3(1, 0, 0.875), 0),  // 307.5 degrees, before the range
            (SIMD3(1, 0, 0.75), 0),   // 315, outer start
            (SIMD3(1, 0, 0.625), 0.5),
            (SIMD3(1, 0, 0.5), 1),   // 330, inner start
            (SIMD3(1, 0, 0.125), 1),
            (SIMD3(1, 0, 0), 1),     // 0
            (SIMD3(1, 0.125, 0), 1),
            (SIMD3(1, 0.5, 0), 1),   // 30, inner end
            (SIMD3(1, 0.625, 0), 0.5),
            (SIMD3(1, 0.75, 0), 0),  // 45, outer end
            (SIMD3(1, 0.875, 0), 0),
        ]
        for (sample, weight) in samples {
            check(adjustment, sample, sample - (sample - sample.min()) * (weight / 2))
        }
        for gray: Float in [0, 0.25, 0.5, 1] {
            check(adjustment, SIMD3(repeating: gray), SIMD3(repeating: gray), tolerance: 0)
        }
    }

    /// Master Lightness mixes every channel with white or black. A range moves its colors toward their own lightest or
    /// darkest channel, so a dark color can't pass its own brightness.
    @Test func lightnessKeepsDarkColorsDark() {
        func edit(_ master: Float, _ change: (inout HueSaturationParams) -> Void = { _ in }) -> Adjustment {
            var params = HueSaturationParams()
            params.lightness = master
            change(&params)
            return .hueSaturation(params)
        }
        let maroon = SIMD3<Float>(0.4, 0, 0), pink = SIMD3<Float>(1, 0.6, 0.6)
        check(edit(50), maroon, SIMD3(0.7, 0.5, 0.5))
        check(edit(-50), pink, SIMD3(0.5, 0.3, 0.3))
        check(edit(100), maroon, SIMD3(1, 1, 1))
        check(edit(-100), pink, .zero)
        check(edit(50), SIMD3(repeating: 0.2), SIMD3(repeating: 0.6))
        check(edit(0) { $0[.reds].lightness = 100 }, maroon, SIMD3(repeating: 0.4))
        check(edit(0) { $0[.reds].lightness = -100 }, pink, SIMD3(repeating: 0.6))
        check(edit(0) { $0[.reds].lightness = 50 }, SIMD3(0.04, 0.02, 0.02), SIMD3(0.04, 0.03, 0.03))
        check(edit(50) { $0[.reds].lightness = 50 }, maroon, SIMD3(0.7, 0.6, 0.6))
        check(edit(0) { $0[.greens].lightness = 100 }, maroon, maroon)
        // Lightness comes before the other two shifts.
        check(edit(-50) { $0.saturation = -50 }, pink, SIMD3(0.45, 0.35, 0.35))
        check(edit(50) { $0.hue = 120 }, maroon, SIMD3(0.5, 0.7, 0.5))
        for gray: Float in [0, 0.02, 0.5, 1] {
            check(edit(0) { $0[.reds].lightness = 100 }, SIMD3(repeating: gray), SIMD3(repeating: gray), tolerance: 0)
        }
    }

    /// A positive amount divides the saturation, up to full strength. A negative one scales it.
    @Test func saturationReachesFullStrength() {
        func edit(_ master: Float, reds: Float = 0) -> Adjustment {
            var params = HueSaturationParams()
            params.saturation = master
            params[.reds].saturation = reds
            return .hueSaturation(params)
        }
        // Saturation 0.2 around a lightness of 0.5.
        let dull = SIMD3<Float>(0.6, 0.4, 0.4)
        check(edit(50), dull, SIMD3(0.7, 0.3, 0.3))
        check(edit(-50), dull, SIMD3(0.55, 0.45, 0.45))
        check(edit(80), dull, SIMD3(1, 0, 0))
        check(edit(100), dull, SIMD3(1, 0, 0))
        check(edit(0, reds: 50), dull, SIMD3(0.7, 0.3, 0.3))
        check(edit(-50, reds: 100), dull, SIMD3(0.7, 0.3, 0.3))
        for gray: Float in [0, 0.02, 0.5, 1] {
            check(edit(100), SIMD3(repeating: gray), SIMD3(repeating: gray), tolerance: 0)
        }
    }

    @Test func overlappingRangeLightnessStopsAtTheLightestChannel() throws {
        let data = Data(#"""
            {"colorize":false,"hue":0,"saturation":0,"lightness":0,"ranges":{
              "reds":{"hue":0,"saturation":0,"lightness":80,"boundaries":[315,330,30,45]},
              "yellows":{"hue":0,"saturation":0,"lightness":80,"boundaries":[0,15,75,90]}
            }}
            """#.utf8)
        let adjustment = Adjustment.hueSaturation(try JSONDecoder().decode(HueSaturationParams.self, from: data))
        check(adjustment, SIMD3(0.4, 0.2, 0.05), SIMD3(repeating: 0.4)) // 25.7 degrees, inside both ranges.
    }

    @Test func defaultHueRangesCoverTheCircleAndCenterOnTheirNamedHues() {
        func rgb(_ degrees: Float) -> SIMD3<Float> {
            let color = RGBA(h: degrees, s: 0.75, b: 0.8)
            return SIMD3(color.r, color.g, color.b)
        }
        let ranges = HueSaturationRange.allCases
        var master = HueSaturationParams()
        master.hue = 35
        master.saturation = -20
        var all = HueSaturationParams()
        for (index, range) in ranges.enumerated() {
            var one = HueSaturationParams()
            one[range].hue = master.hue
            one[range].saturation = master.saturation
            all[range] = one[range]
            for offset in [-60, 0, 60] {
                let degrees = Float(60 * index + offset)
                let sample = rgb(degrees)
                let reference = offset == 0 ? AdjustmentMath.apply(.hueSaturation(master), to: SIMD4(sample, 1)) : SIMD4(sample, 1)
                check(.hueSaturation(one), sample, SIMD3(reference.x, reference.y, reference.z))
            }
        }
        for degrees in 0..<360 {
            let sample = rgb(Float(degrees))
            let reference = AdjustmentMath.apply(.hueSaturation(master), to: SIMD4(sample, 1))
            check(.hueSaturation(all), sample, SIMD3(reference.x, reference.y, reference.z))
        }
    }

    @Test func overlappingHueRangesAndMasterUseTheOriginalHue() throws {
        let data = Data(#"""
            {"colorize":false,"hue":10,"saturation":-10,"lightness":0,"ranges":{
              "reds":{"hue":60,"saturation":-20,"lightness":0,"boundaries":[315,330,30,45]},
              "yellows":{"hue":40,"saturation":-20,"lightness":0,"boundaries":[15,45,75,90]}
            }}
            """#.utf8)
        var ranged = try JSONDecoder().decode(HueSaturationParams.self, from: data)
        var master = HueSaturationParams()
        // At 30 degrees the first range is full and the second is halfway through its fade-in.
        master.hue = 90
        master.saturation = -40
        let pixel = SIMD4<Float>(1, 0.5, 0, 0.75)
        let expected = AdjustmentMath.apply(.hueSaturation(master), to: pixel)
        check(.hueSaturation(ranged), SIMD3(pixel.x, pixel.y, pixel.z), SIMD3(expected.x, expected.y, expected.z))

        ranged.colorize = true
        master.colorize = true
        master.hue = ranged.hue
        master.saturation = ranged.saturation
        master.lightness = ranged.lightness
        #expect(AdjustmentMath.apply(.hueSaturation(ranged), to: pixel) == AdjustmentMath.apply(.hueSaturation(master), to: pixel))
    }

    @Test(arguments: [AdjustmentMath.Range.unbounded, .bounded])
    func blackAndWhiteIgnoresNonfiniteChannels(range: AdjustmentMath.Range) {
        let adjustment = Adjustment.blackAndWhite(.init())
        let pixels: [SIMD4<Float>] = [SIMD4(.infinity, .infinity, 0, 1), SIMD4(.nan, 0.5, 0, 0.75),
                                      SIMD4(-.infinity, 0, 2, 0.25)]
        for pixel in pixels {
            var finite = pixel
            for index in 0..<3 where !finite[index].isFinite { finite[index] = 0 }
            let result = AdjustmentMath.apply(adjustment, to: pixel, range: range)
            #expect(result == AdjustmentMath.apply(adjustment, to: finite, range: range))
        }
        // Even finite channels can overflow the hue calculation when their signs differ.
        let limit = Float.greatestFiniteMagnitude
        let extreme = AdjustmentMath.apply(adjustment, to: SIMD4(limit, limit, -limit, 1), range: range)
        #expect(extreme.x.isFinite && extreme.x == extreme.y && extreme.x == extreme.z && extreme.w == 1)
    }

    @Test func disabledTintFollowsColorConversionWithoutTintingPixels() {
        var p = BlackWhiteParams()
        p.tintEnabled = true
        #expect(p.tint == RGBA(r: 0.88, g: 0.75, b: 0.55))
        p.tint = RGBA(r: 1, g: 0, b: 0)
        p.tintEnabled = false
        let mapped = Adjustment.blackAndWhite(p).mappingColors { RGBA(r: $0.g, g: $0.b, b: $0.r) }
        check(mapped, SIMD3(1, 0, 0), SIMD3(repeating: 0.4))
        guard case .blackAndWhite(var restored) = mapped else {
            Issue.record("Missing Black & White adjustment")
            return
        }
        restored.tintEnabled = true
        #expect(restored.tint == RGBA(r: 0, g: 0, b: 1))
        #expect(restored.inactiveTint == nil)
    }

    @Test func channelMixerBlackAndWhitePhotoAndSelectiveColor() {
        let mono = BlackWhiteParams()
        let hueWeights: [(SIMD3<Float>, Float)] = [
            (SIMD3(1, 0, 0), 0.4), (SIMD3(1, 1, 0), 0.6), (SIMD3(0, 1, 0), 0.4),
            (SIMD3(0, 1, 1), 0.6), (SIMD3(0, 0, 1), 0.2), (SIMD3(1, 0, 1), 0.8),
        ]
        for (color, expected) in hueWeights { check(.blackAndWhite(mono), color, SIMD3(repeating: expected)) }

        var photo = PhotoFilterParams()
        photo.color = RGBA(r: 1, g: 0, b: 0)
        photo.density = 50
        photo.preserveLuminosity = false
        check(.photoFilter(photo), SIMD3(repeating: 0.6), SIMD3(0.6, 0.3, 0.3))
        photo.preserveLuminosity = true
        check(.photoFilter(photo), SIMD3(repeating: 0.6), SIMD3(0.8103, 0.5103, 0.5103))

        var mixer = ChannelMixerParams()
        mixer.red = SIMD4(0, 100, 0, 10)
        mixer.monochrome = true
        check(.channelMixer(mixer), SIMD3(0.5, 0.3, 0.2), SIMD3(repeating: 0.4))

        var selective = SelectiveColorParams()
        selective.ranges[.neutrals] = SIMD4(20, 0, 0, 0)
        check(.selectiveColor(selective), SIMD3(repeating: 0.5), SIMD3(0.4, 0.5, 0.5))
        selective.absolute = true
        check(.selectiveColor(selective), SIMD3(repeating: 0.5), SIMD3(0.3, 0.5, 0.5))
        check(.selectiveColor(selective), SIMD3(0, 1, 0), SIMD3(0, 1, 0))
        // Black adds to an ink. The ink's own amount strengthens or weakens what it adds.
        selective.ranges[.neutrals] = SIMD4(20, -40, 0, 50)
        check(.selectiveColor(selective), SIMD3(repeating: 0.5), SIMD3(0, 0.6, 0))
        selective.absolute = false
        check(.selectiveColor(selective), SIMD3(repeating: 0.5), SIMD3(0.1, 0.55, 0.25))
        selective.usesEarlierFormula = true
        check(.selectiveColor(selective), SIMD3(repeating: 0.5), SIMD3(0.2, 0.35, 0.25))
    }

    @Test func endpointsQuantizationAndGradientMap() {
        let pixel = SIMD3<Float>(0.25, 0.625, 1)
        check(.invert, pixel, SIMD3(0.75, 0.375, 0), tolerance: 0)
        check(.posterize(levels: 3), pixel, SIMD3(0, 0.5, 1), tolerance: 0)
        check(.threshold(level: 0.5), SIMD3(1, 0, 1), .zero, tolerance: 0)
        check(.threshold(level: 0.5), SIMD3(0, 1, 0), SIMD3(repeating: 1), tolerance: 0)
        #expect(AdjustmentMath.channelLUTs(.threshold(level: 0.5)) == nil)
        check(.desaturate, pixel, SIMD3(repeating: 0.625))
        var map = GradientMapParams()
        map.gradient = .twoColor(RGBA(r: 1, g: 0, b: 0), RGBA(r: 0, g: 1, b: 0))
        map.reverse = true
        check(.gradientMap(map), SIMD3(repeating: 0.25), SIMD3(0.25, 0.75, 0))
    }

    @Test func bufferUsesMaskAndPreservesAlpha() {
        var buffer = PixelBuffer(width: 3, height: 1, fill: RGBA(white: 0.25, a: 0.5))
        buffer.setPixel(2, 0, .zero)
        AdjustmentMath.apply(.invert, to: &buffer) { x, _ in x == 0 ? 0 : 0.5 }
        #expect(buffer.pixel(0, 0) == SIMD4(0.125, 0.125, 0.125, 0.5))
        #expect(buffer.pixel(1, 0) == SIMD4(0.25, 0.25, 0.25, 0.5))
        #expect(buffer.pixel(2, 0) == .zero)
    }
}
