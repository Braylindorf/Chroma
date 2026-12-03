import ChromaCore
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
        check(.brightnessContrast(brightness), SIMD3(0, 0.5, 1), SIMD3(0, 0.81322, 1), tolerance: 0.001)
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
        vibrance.vibrance = 100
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
