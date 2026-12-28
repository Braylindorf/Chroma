import ChromaCore
import ChromaRender
import ChromaTools
import CoreGraphics
import Foundation
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16AdjustmentTests {
    @Test func hueRangesKeepExactGrayNeutralAndRemainAvailableInLab() throws {
        let size = IntSize(width: 3, height: 1)
        var params = HueSaturationParams()
        params[.reds].hue = 120
        params[.reds].lightness = 50
        for mode in [ColorMode.grayscale, .lab] {
            let sample: SIMD4<UInt16> = mode == .lab ? SIMD4(.max, 0, 0, 1) : SIMD4(31123, 31123, 31123, 1)
            let hidden = SIMD4<UInt16>(.max, 0, 0, 0)
            var raster = RasterContent(format: .rgba16u)
            raster.editExact16(in: IntRect(size: size)) { p, _ in p.x == 2 ? hidden : sample }
            let layer = Layer(name: "Exact", content: .pixels(raster))
            var document = Document(size: size, pixelFormat: .rgba16u, layers: [layer])
            document.colorMode = mode
            var mask = GrayBuffer(size: size)
            mask[0, 0] = 255
            mask[2, 0] = 255
            document.selection = Selection(mask: mask)
            let session = EditorSession(document: document, name: "Hue ranges", app: AppModel())
            #expect(session.adjustmentReason(.hueSaturation, observed: true) == nil)
            session.applyAdjustment(.hueSaturation(params))
            let result = try #require(session.document.activeLayer?.raster)
            let actual = try #require(result.exact16Pixel(at: .zero))
            if mode == .lab {
                #expect(abs(Int(actual.x) - 32768) <= 1 && actual.y == .max && abs(Int(actual.z) - 32768) <= 1)
                #expect(actual.w == 1)
                session.undo()
                #expect(session.document.activeLayer?.raster?.exact16Pixel(at: .zero) == sample)
                session.redo()
                #expect(session.document.activeLayer?.raster?.exact16Pixel(at: .zero) == actual)
            } else {
                #expect(actual == sample)
            }
            #expect(result.exact16Pixel(at: IntPoint(x: 1, y: 0)) == sample)
            #expect(result.exact16Pixel(at: IntPoint(x: 2, y: 0)) == hidden)
        }
    }

    @Test func hueRangesStayUnavailableForNativeCMYK() throws {
        var params = HueSaturationParams()
        params[.reds].hue = 120
        let size = IntSize(width: 2, height: 2)
        let document = Document(size: size, inkFormat: .cmyk16, profile: try .generic())
        let session = EditorSession(document: document, name: "Ink hue ranges", app: AppModel())
        let reason = try #require(session.adjustmentReason(.hueSaturation, observed: true))
        let count = session.history.entries.count
        session.applyAdjustment(.hueSaturation(params))
        #expect(session.statusMessage == reason)
        #expect(session.history.entries.count == count)
    }

    @Test(arguments: AdjustmentKind.allCases)
    func comparesToDoubleAndRestoresWords(_ kind: AdjustmentKind) throws {
        let size = IntSize(width: 550, height: 540)
        let point = IntPoint(x: 9, y: 5)
        let neighbor = IntPoint(x: 10, y: 5)
        let hidden = IntPoint(x: 11, y: 5)
        let lowAlpha = IntPoint(x: 12, y: 5)
        let afterBand = IntPoint(x: 9, y: 523)
        let distant = IntPoint(x: 280, y: 6)
        let source = SIMD4<UInt16>(61193, 35087, 13211, 29571)
        let low = SIMD4<UInt16>(21845, 43690, 21844, 1)
        let hiddenWords = SIMD4<UInt16>(61117, 5351, 7901, 0)
        var raster = RasterContent(format: .rgba16u)
        for p in [point, neighbor, hidden, lowAlpha, afterBand, distant] {
            raster.editExact16(in: one(p)) { _, _ in
                if p == hidden { return hiddenWords }
                return p == lowAlpha ? low : source
            }
        }
        let untouched = TileCoord(x: 1, y: 0)
        let tile = try #require(raster.surface.tiles[untouched])
        var mask = GrayBuffer(size: size)
        mask[point.x, point.y] = 137
        mask[hidden.x, hidden.y] = 255
        mask[lowAlpha.x, lowAlpha.y] = 255
        mask[afterBand.x, afterBand.y] = 73
        let layer = Layer(name: "Exact", content: .pixels(raster))
        var doc = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        doc.selection = Selection(mask: mask)
        let session = EditorSession(document: doc, name: "Exact adjustment", app: AppModel())
        #expect(session.adjustmentReason(kind, observed: true) == nil)
        session.applyAdjustment(example(kind))
        let result = try #require(session.document.activeLayer?.raster)
        for p in [point, lowAlpha, afterBand] {
            let raw = try #require(raster.exact16Pixel(at: p))
            let c = SIMD3(Double(raw.x), Double(raw.y), Double(raw.z)) / 65535
            let t = Double(mask[p.x, p.y]) / 255
            let expected = c + (reference(kind, c, point: p, raw: raw) - c) * t
            let actual = try #require(result.exact16Pixel(at: p))
            for channel in 0..<3 {
                #expect(abs(Int(actual[channel]) - Int((expected[channel] * 65535).rounded())) <= 1)
            }
            #expect(actual.w == raw.w)
        }
        #expect(result.exact16Pixel(at: neighbor) == source)
        #expect(result.exact16Pixel(at: hidden) == hiddenWords)
        #expect(result.surface.tiles[untouched]?.storage === tile.storage)
        #expect(result.surface.tiles[untouched]?.version == tile.version)
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: point) == source)
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: point) == result.exact16Pixel(at: point))
    }

    @Test func drainsPaintAndRestoresTheRawPreviewBaseline() throws {
        let size = IntSize(width: 1500, height: 800)
        let layer = Layer.pixels("Exact", format: .rgba16u)
        let session = EditorSession(document: Document(size: size, pixelFormat: .rgba16u, layers: [layer]),
                                    name: "Exact preview", app: AppModel())
        var settings = BrushSettings()
        settings.diameter = 16
        settings.hardness = 1
        settings.opacity = 1
        settings.flow = 1
        settings.pressureControlsOpacity = false
        settings.pressureControlsSize = false
        session.options.paint.brush = settings
        let code = SIMD4<UInt16>(60131, 50009, 12987, .max)
        session.foregroundColor = RGBA(SIMD4<Float>(code) / 65535)
        session.setActiveTool(.brush)
        let event = ToolEvent(location: CGPoint(x: 20.5, y: 32.5))
        let tool = session.activeTool
        tool.mouseDown(event, session)
        tool.mouseUp(event, session)
        try #require(tool.hasPendingState)
        let preview = LayerPreview()
        #expect(preview.begin(session) == nil)
        #expect(!tool.hasPendingState && session.history.entries.count == 2)
        let coord = TileCoord(x: 0, y: 0)
        let baseline = try #require(session.document.activeLayer?.raster?.surface.tiles[coord])
        let engine = FilterEngine()
        func edit(_ adjustment: Adjustment) -> LayerPreview.Edit {
            LayerPreview.Edit(pixels: { try engine.applyAdjustment(adjustment, to: &$0, canvas: $1, selection: $2) })
        }
        // Updating the session through the same preview baseline path lets the test inspect frames synchronously.
        for adjustment in [Adjustment.posterize(levels: 3), .channelMixer(.init())] {
            try session.updatePreview { doc in
                let selection = doc.selection, canvas = doc.size
                try doc.updateLayer(layer.id) { l in try l.withPixels { try edit(adjustment).pixels(&$0, canvas, selection) } }
            }
            let output = try #require(session.document.activeLayer?.raster)
            if adjustment.kind == .posterize {
                #expect(output.exact16Pixel(at: event.pixel) == SIMD4(65535, 65535, 0, 65535))
            } else {
                #expect(output.exact16Pixel(at: event.pixel) == code)
                #expect(output.surface.tiles[coord]?.storage === baseline.storage)
                #expect(output.surface.tiles[coord]?.version == baseline.version)
            }
        }
        preview.cancel(session)
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: event.pixel) == code)
        #expect(session.history.entries.count == 2)
    }

    @Test func grayAdjustmentKeepsOneDeviceCode() throws {
        let size = IntSize(width: 2, height: 1)
        var raster = RasterContent(format: .rgba16u)
        let original = UInt16(57131)
        raster.editExact16(in: IntRect(size: size)) { p, _ in SIMD4(original, original, original, p.x == 0 ? 17 : 0) }
        let layer = Layer(name: "Gray", content: .pixels(raster))
        var document = Document(size: size, pixelFormat: .rgba16u, layers: [layer])
        document.colorMode = .grayscale
        let session = EditorSession(document: document, name: "Gray mixer", app: AppModel())
        var mixer = ChannelMixerParams()
        mixer.red = SIMD4(37, 0, 0, 0)
        mixer.blue = SIMD4(0, 0, 19, 0)
        session.applyAdjustment(.channelMixer(mixer))
        let result = try #require(session.document.activeLayer?.raster)
        let pixel = try #require(result.exact16Pixel(at: .zero))
        let expected = Int((Double(original) * (0.299 * 0.37 + 0.587 + 0.114 * 0.19)).rounded())
        #expect(abs(Int(pixel.x) - expected) <= 1)
        #expect(pixel.x == pixel.y && pixel.x == pixel.z && pixel.w == 17)
        #expect(result.exact16Pixel(at: IntPoint(x: 1, y: 0)) == SIMD4(original, original, original, 0))
    }

    private func one(_ p: IntPoint) -> IntRect { IntRect(origin: p, size: IntSize(width: 1, height: 1)) }

    private func example(_ kind: AdjustmentKind) -> Adjustment {
        switch kind {
        case .brightnessContrast: return .brightnessContrast(.init(brightness: 141, contrast: 74))
        case .levels:
            var p = LevelsParams()
            p.red.gamma = 9.7
            p.red.inputBlack = Float(21845) / 65535
            p.rgb.outputWhite = 0.87
            return .levels(p)
        case .curves:
            var p = CurvesParams()
            p.rgb = [CurvePoint(0.125, 0.25), CurvePoint(0.875, 0.9375)]
            return .curves(p)
        case .exposure:
            var p = ExposureParams()
            p.exposure = 0.75
            p.offset = -0.03125
            p.gamma = 1.375
            return .exposure(p)
        case .vibrance:
            var p = VibranceParams()
            p.vibrance = 72
            p.saturation = -23
            return .vibrance(p)
        case .hueSaturation:
            var p = HueSaturationParams()
            p.hue = 64
            p.saturation = -7
            p.lightness = 21
            return .hueSaturation(p)
        case .colorBalance:
            var p = ColorBalanceParams()
            p.shadows = SIMD3(21, -44, 18)
            p.midtones = SIMD3(-20, 24, 15)
            p.highlights = SIMD3(-17, 34, -69)
            return .colorBalance(p)
        case .photoFilter:
            var p = PhotoFilterParams()
            p.density = 61
            p.preserveLuminosity = false
            return .photoFilter(p)
        case .channelMixer:
            var p = ChannelMixerParams()
            p.red = SIMD4(70, 60, -25, 3)
            p.blue = SIMD4(-15, 15, 80, 4)
            return .channelMixer(p)
        case .selectiveColor:
            var p = SelectiveColorParams()
            p.ranges = [.neutrals: SIMD4(-27, 12, 35, 19)]
            return .selectiveColor(p)
        case .posterize: return .posterize(levels: 3)
        case .gradientMap:
            var p = GradientMapParams()
            p.reverse = true
            p.dither = true
            return .gradientMap(p)
        default: return kind.defaultValue
        }
    }

    private func reference(_ kind: AdjustmentKind, _ c: SIMD3<Double>, point: IntPoint, raw: SIMD4<UInt16>) -> SIMD3<Double> {
        let low = min(c.x, c.y, c.z), high = max(c.x, c.y, c.z)
        let luma = c.x * 0.299 + c.y * 0.587 + c.z * 0.114
        func scalar(_ f: (Double) -> Double) -> SIMD3<Double> { SIMD3(f(c.x), f(c.y), f(c.z)) }
        func mono(_ value: Double) -> SIMD3<Double> { SIMD3(repeating: value) }
        func unit(_ x: Double) -> Double { min(max(x, 0), 1) }
        func smooth(_ x: Double) -> Double { let t = unit(x); return t * t * (3 - 2 * t) }
        let light = (low + high) / 2
        let chroma = high - low
        let sector = high == c.x ? (c.y - c.z) / chroma : high == c.y ? 2 + (c.z - c.x) / chroma : 4 + (c.x - c.y) / chroma
        let hue = sector / 6 - floor(sector / 6)
        let saturation = chroma / (1 - abs(2 * light - 1))
        func hsl(_ h: Double, _ s: Double, _ l: Double) -> SIMD3<Double> {
            func channel(_ offset: Double) -> Double {
                let k = (offset + 12 * (h - floor(h))).truncatingRemainder(dividingBy: 12)
                return l - s * min(l, 1 - l) * max(-1, min(k - 3, 9 - k, 1))
            }
            return SIMD3(channel(0), channel(8), channel(4))
        }
        switch kind {
        case .brightnessContrast:
            return scalar {
                // A line with this slope up to 0.58, then a shoulder.
                let slope = exp2(141 / 110.5), knee = 0.58 / slope, steepness = slope * (1 - knee) / 0.42
                let u = ($0 - knee) / (1 - knee), bend = 3.1 * (steepness - 1) / pow(steepness, 4)
                let mid = u <= 0 ? $0 * slope : 1 - 0.42 * (1 - u) * exp((1 - steepness) * u - bend * u * u)
                return unit(mid - 0.000975 * 74 * sin(2 * .pi * mid))
            }
        case .levels:
            let black = Double(Float(21845) / 65535)
            let red = pow(unit((c.x - black) / (1 - black)), 1 / Double(Float(9.7)))
            return SIMD3(red, c.y, c.z) * Double(Float(0.87))
        case .curves:
            return scalar { 0.25 + 0.6875 * unit(($0 - 0.125) / 0.75) }
        case .exposure:
            return scalar {
                let light = unit(exp2(0.75) * pow($0, 2.2) - 0.03125)
                return pow(light, 1 / (1.375 * 2.2))
            }
        case .vibrance:
            let rgb = SIMD3(pow(c.x, 2.2), pow(c.y, 2.2), pow(c.z, 2.2))
            let peak = rgb.max(), span = peak - rgb.min()
            guard span > 0 else { return c }
            let gray = rgb.x * 0.299 + rgb.y * 0.587 + rgb.z * 0.114
            let ratio = rgb.min() / peak, pivot = peak * (1 - ratio) + gray * ratio
            let boost = 0.72 * 0.77 * ratio / (1 + ratio) * (1 - 0.42 * max(0, (rgb.x - rgb.y) / span))
            let adjusted = rgb * (0.77 + boost) + (0.23 * gray - boost * pivot)
            return SIMD3(pow(unit(adjusted.x), 1 / 2.2), pow(unit(adjusted.y), 1 / 2.2), pow(unit(adjusted.z), 1 / 2.2))
        case .hueSaturation:
            let lit = light + (1 - light) * 0.21
            return hsl(hue + 64.0 / 360, chroma * 0.79 / (1 - abs(2 * lit - 1)) * 0.93, lit)
        case .colorBalance:
            let shadows = 1 - smooth(luma * 2), highlights = smooth(luma * 2 - 1)
            let midtones = 1 - shadows - highlights
            let s = SIMD3<Double>(0.21, -0.44, 0.18) * shadows
            let m = SIMD3<Double>(-0.20, 0.24, 0.15) * midtones
            let h = SIMD3<Double>(-0.17, 0.34, -0.69) * highlights
            let delta = s + m + h
            let shifted = c + delta - (0.299 * delta.x + 0.587 * delta.y + 0.114 * delta.z)
            let a = min(shifted.x, shifted.y, shifted.z), b = max(shifted.x, shifted.y, shifted.z)
            return luma + (shifted - luma) * min(a < 0 ? luma / (luma - a) : 1, b > 1 ? (1 - luma) / (b - luma) : 1)
        case .blackAndWhite:
            let weights = [0.4, 0.6, 0.4, 0.6, 0.2, 0.8, 0.4]
            let i = Int(hue * 6)
            return mono(low + chroma * (weights[i] + (weights[i + 1] - weights[i]) * (hue * 6 - Double(i))))
        case .photoFilter:
            let tint = SIMD3(Double(Float(0.925)), Double(Float(0.541)), 0)
            return c * (0.39 + tint * 0.61)
        case .channelMixer:
            return SIMD3(unit(0.7 * c.x + 0.6 * c.y - 0.25 * c.z + 0.03), c.y,
                         unit(-0.15 * c.x + 0.15 * c.y + 0.8 * c.z + 0.04))
        case .selectiveColor:
            let strength = max(0, 1 - abs(high - 0.5) - abs(low - 0.5))
            var delta = (SIMD3<Double>(-0.73, -1.12, -1.35) * 0.19 + SIMD3(0.27, -0.12, -0.35)) * (1 - c)
            for i in 0..<3 { delta[i] = min(max(delta[i], -c[i]), 1 - c[i]) }
            return c + delta * strength
        case .invert: return 1 - c
        case .posterize:
            return SIMD3(Double(min(Int(raw.x) * 3 / 65535, 2)), Double(min(Int(raw.y) * 3 / 65535, 2)),
                         Double(min(Int(raw.z) * 3 / 65535, 2))) / 2
        case .threshold: return mono(luma >= 0.5 ? 1 : 0)
        case .gradientMap:
            var h = UInt32(point.x) &* 0x9e3779b9 ^ UInt32(point.y) &* 0x85ebca6b
            h = (h ^ (h >> 16)) &* 0x7feb352d
            h = (h ^ (h >> 15)) &* 0x846ca68b
            h ^= h >> 16
            return mono(unit(1 - luma + (Double(h >> 8) / 16_777_216 - 0.5) / 255))
        case .desaturate: return mono(light)
        }
    }
}
