import ChromaCore
import Metal
import Testing
@testable import ChromaRender

@Suite struct AdjustmentGPUParityTests {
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
        let variants = AdjustmentKind.allCases.map(\.defaultValue) + configuredAdjustments()
        for adjustment in variants {
            var expected = pixels
            AdjustmentMath.apply(adjustment, to: &expected)
            let command = try #require(context.queue.makeCommandBuffer())
            try gpu.encode(adjustment, input: source, output: out, commandBuffer: command)
            command.commit()
            command.waitUntilCompleted()
            try #require(command.status == .completed)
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
                .exposure(exposure), .exposure(film), .vibrance(vibrance), .hueSaturation(hue), .hueSaturation(colorize),
                .colorBalance(balance), .blackAndWhite(blackWhite), .photoFilter(photo), .channelMixer(mixer),
                .selectiveColor(selective), .selectiveColor(absolute), .gradientMap(gradient), .posterize(levels: 255)]
    }
}
