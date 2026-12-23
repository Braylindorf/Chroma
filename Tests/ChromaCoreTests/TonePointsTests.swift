import ChromaCore
import Foundation
import simd
import Testing

/// The arithmetic of Auto and of the point pickers in Levels and Curves.
@Suite struct TonePointsTests {
    private static func bins(_ counts: [Int: UInt32]) -> [UInt32] {
        var bins = [UInt32](repeating: 0, count: 256)
        for (level, count) in counts { bins[level] = count }
        return bins
    }
    private func gray(_ counts: [Int: UInt32]) -> ToneCounts {
        ToneCounts(red: Self.bins(counts), green: Self.bins(counts), blue: Self.bins(counts))
    }
    private func applied(_ adjustment: Adjustment, _ color: SIMD3<Float>) -> SIMD3<Float> {
        let c = AdjustmentMath.apply(adjustment, to: SIMD4(color, 1))
        return SIMD3(c.x, c.y, c.z)
    }
    private func luma(_ c: SIMD3<Float>) -> Float { RGBA(r: c.x, g: c.y, b: c.z).luma }

    // MARK: Auto

    @Test func autoPassesOverATenthOfAPercentAtEachEnd() throws {
        // 10,000 pixels, so 10 may clip at each end. Exactly 10 do, and one more keeps its level.
        for (strays, black, white) in [(UInt32(10), 40, 200), (11, 3, 250)] {
            let image = gray([3: strays, 40: 2000, 100: 6000 - 2 * strays, 200: 2000, 250: strays])
            for channel in [ToneChannel.all, .red] {
                let levels = try #require(LevelsParams().automatic(channel, for: image))
                let path: KeyPath<LevelsParams, LevelsChannel> = if case .all = channel { \.rgb } else { \.red }
                #expect(levels[keyPath: path].inputBlack == Float(black) / 255)
                #expect(levels[keyPath: path].inputWhite == Float(white) / 255)
                let curves = try #require(CurvesParams().automatic(channel, for: image))
                let curve: KeyPath<CurvesParams, [CurvePoint]> = if case .all = channel { \.rgb } else { \.red }
                #expect(curves[keyPath: curve] == [CurvePoint(Float(black) / 255, 0), CurvePoint(Float(white) / 255, 1)])
            }
        }
    }

    @Test func autoForAllChannelsNeverShiftsColor() throws {
        let image = ToneCounts(red: Self.bins([60: 500, 180: 500]), green: Self.bins([30: 500, 140: 500]),
                               blue: Self.bins([90: 500, 220: 500]))
        let levels = try #require(LevelsParams().automatic(.all, for: image))
        #expect(levels.rgb.inputBlack == 30 / 255 && levels.rgb.inputWhite == 220 / 255, "the widest range any channel needs")
        #expect(levels.red.isIdentity && levels.green.isIdentity && levels.blue.isIdentity)
        let grayOut = applied(.levels(levels), SIMD3(repeating: 0.4))
        #expect(grayOut.x == grayOut.y && grayOut.y == grayOut.z)

        let green = try #require(LevelsParams().automatic(.green, for: image))
        #expect(green.green.inputBlack == 30 / 255 && green.green.inputWhite == 140 / 255)
        #expect(green.rgb.isIdentity && green.red.isIdentity && green.blue.isIdentity, "one channel sets that channel only")
    }

    @Test func autoKeepsTheOtherSettingsAndReplacesOneCurve() throws {
        let image = gray([50: 500, 150: 500])
        var levels = LevelsParams()
        levels.rgb.gamma = 1.7
        levels.rgb.outputWhite = 0.9
        levels.blue.gamma = 0.5
        let stretched = try #require(levels.automatic(.all, for: image))
        var expected = levels
        // The blue midtones come first, so the darkest level that reaches the shared points is blue's.
        expected.rgb.inputBlack = pow(50 / 255, 2)
        expected.rgb.inputWhite = 150 / 255
        #expect(abs(stretched.rgb.inputBlack - expected.rgb.inputBlack) < 1e-6)
        expected.rgb.inputBlack = stretched.rgb.inputBlack
        #expect(stretched == expected)
        #expect(stretched.automatic(.all, for: image) == stretched, "the second Auto has nothing to do")

        var curves = CurvesParams()
        curves.rgb = [CurvePoint(0, 0.1), CurvePoint(0.5, 0.8), CurvePoint(1, 0.9)]
        curves.red = [CurvePoint(0, 0), CurvePoint(0.4, 0.5), CurvePoint(1, 1)]
        let straight = try #require(curves.automatic(.green, for: image))
        #expect(straight.green == [CurvePoint(50 / 255, 0), CurvePoint(150 / 255, 1)])
        #expect(straight.rgb == curves.rgb && straight.red == curves.red)
        #expect(try #require(curves.automatic(.all, for: image)).rgb.count == 2)
    }

    @Test func autoRefusesEmptyAndFlatImages() throws {
        let flatColor = ToneCounts(red: Self.bins([40: 1000]), green: Self.bins([90: 1000]), blue: Self.bins([200: 1000]))
        for image in [gray([:]), gray([77: 1000]), flatColor, gray([5: 1, 77: 9998, 250: 1])] {
            for channel in [ToneChannel.all, .red, .green, .blue] {
                #expect(LevelsParams().automatic(channel, for: image) == nil)
                #expect(CurvesParams().automatic(channel, for: image) == nil)
            }
        }
        // A flat channel beside one with a range keeps its place in the range they share.
        let mixed = ToneCounts(red: Self.bins([40: 500, 120: 500]), green: Self.bins([200: 1000]), blue: Self.bins([80: 1000]))
        let levels = try #require(LevelsParams().automatic(.all, for: mixed))
        #expect(levels.rgb.inputBlack == 40 / 255 && levels.rgb.inputWhite == 200 / 255)
        #expect(LevelsParams().automatic(.green, for: mixed) == nil)
        // Neighboring levels: the points stay as far apart as files can hold them.
        for (low, high) in [(0, 1), (100, 101), (254, 255)] {
            let narrow = try #require(LevelsParams().automatic(.all, for: gray([low: 500, high: 500]))).rgb
            #expect(narrow.inputBlack >= 0 && narrow.inputWhite <= 1)
            #expect(abs(narrow.inputWhite - narrow.inputBlack - 2 / 255) < 1e-6)
        }
    }

    // MARK: Pickers

    private static let colors: [SIMD3<Float>] = [
        SIMD3(0.5, 0.42, 0.38), SIMD3(0.2, 0.21, 0.26), SIMD3(0.81, 0.79, 0.7), SIMD3(0.31, 0.5, 0.44),
        SIMD3(0.5, 0.5, 0.5), SIMD3(12345 / 65535, 23456 / 65535, 17001 / 65535),
    ]

    @Test(arguments: colors) func aPickedColorBecomesThePoint(_ color: SIMD3<Float>) throws {
        for point in TonePoint.allCases {
            for adjustment in [Adjustment.levels(try LevelsParams().setting(point, to: color)),
                               .curves(try CurvesParams().setting(point, to: color))] {
                let result = applied(adjustment, color)
                let target: Float = switch point { case .black: 0; case .gray: luma(color); case .white: 1 }
                #expect(simd_reduce_max(simd_abs(result - SIMD3(repeating: target))) <= 1 / 65535, "\(point) \(adjustment.kind)")
            }
        }
    }

    @Test func grayKeepsTheEndPointsAndTheBrightnessTheyGive() throws {
        let color = SIMD3<Float>(0.5, 0.42, 0.38)
        let shadow = SIMD3<Float>(0.1, 0.05, 0.02), light = SIMD3<Float>(0.9, 0.95, 0.8)
        let levels = try LevelsParams().setting(.black, to: shadow).setting(.white, to: light)
        let balanced = try levels.setting(.gray, to: color)
        for path in [\LevelsParams.red, \.green, \.blue] {
            #expect(balanced[keyPath: path].inputBlack == levels[keyPath: path].inputBlack)
            #expect(balanced[keyPath: path].inputWhite == levels[keyPath: path].inputWhite)
        }
        #expect(balanced.rgb.isIdentity)
        let before = applied(.levels(levels), color), after = applied(.levels(balanced), color)
        #expect(after.max() - after.min() <= 1 / 65535)
        #expect(abs(luma(after) - luma(before)) <= 1 / 65535)
        #expect(try balanced.setting(.gray, to: color) == balanced, "picking the same color again changes nothing")
        #expect(applied(.levels(balanced), shadow).max() == 0 && applied(.levels(balanced), light).min() == 1)

        var curves = try CurvesParams().setting(.black, to: shadow).setting(.white, to: light)
        curves.red.insert(CurvePoint(0.3, 0.5), at: 1)
        let middle = try curves.setting(.gray, to: color)
        #expect(middle.red.count == 3 && middle.red[1].x == color.x, "one middle point, in place of the others")
        #expect(middle.red.first == curves.red.first && middle.red.last == curves.red.last)
        let neutral = applied(.curves(middle), color)
        #expect(neutral.max() - neutral.min() <= 1 / 65535)
    }

    @Test func picksWorkUnderSharedSettings() throws {
        var levels = LevelsParams(), curves = CurvesParams()
        levels.rgb.inputBlack = 0.1
        levels.rgb.gamma = 1.8
        curves.rgb = [CurvePoint(0.1, 0), CurvePoint(0.5, 0.7), CurvePoint(0.9, 1)]
        for color in Self.colors {
            #expect(applied(.levels(try levels.setting(.black, to: color)), color).max() == 0)
            #expect(applied(.levels(try levels.setting(.white, to: color)), color).min() == 1)
            #expect(applied(.curves(try curves.setting(.black, to: color)), color).max() == 0)
            #expect(applied(.curves(try curves.setting(.white, to: color)), color).min() == 1)
            for result in [applied(.levels(try levels.setting(.gray, to: color)), color),
                           applied(.curves(try curves.setting(.gray, to: color)), color)] {
                #expect(result.max() - result.min() <= 2 / 65535)
            }
        }
    }

    /// Picking a black lighter than the white point, or a white darker than the black point, moves the other one aside.
    @Test func pointsStayInOrder() throws {
        let light = SIMD3<Float>(0.7, 0.72, 0.6), dark = SIMD3<Float>(0.3, 0.2, 0.25)
        for (first, second) in [((TonePoint.white, dark), (TonePoint.black, light)), ((.black, light), (.white, dark))] {
            let levels = try LevelsParams().setting(first.0, to: first.1).setting(second.0, to: second.1)
            let curves = try CurvesParams().setting(first.0, to: first.1).setting(second.0, to: second.1)
            let target: Float = second.0 == .black ? 0 : 1
            #expect(applied(.levels(levels), second.1) == SIMD3(repeating: target))
            #expect(applied(.curves(curves), second.1) == SIMD3(repeating: target))
            for channel in [levels.red, levels.green, levels.blue] {
                #expect(channel.inputWhite - channel.inputBlack >= 1.999 / 255 && channel.inputBlack >= 0 && channel.inputWhite <= 1)
            }
            for curve in [curves.red, curves.green, curves.blue] {
                #expect(zip(curve, curve.dropFirst()).allSatisfy { $1.x - $0.x >= 1.999 / 255 })
            }
        }
    }

    @Test func impossiblePicksAreRefused() throws {
        func refused(_ body: () throws -> Void) -> Bool {
            do { try body(); return false } catch { return error is TonePointError && !"\(error)".isEmpty }
        }
        let red = SIMD3<Float>(1, 0.1, 0.1)
        #expect(refused { _ = try LevelsParams().setting(.black, to: red) })
        #expect(refused { _ = try CurvesParams().setting(.black, to: red) })
        #expect(refused { _ = try LevelsParams().setting(.white, to: SIMD3(0.9, 0, 0.9)) })
        #expect(refused { _ = try CurvesParams().setting(.white, to: SIMD3(0.9, 0, 0.9)) })
        #expect(refused { _ = try LevelsParams().setting(.gray, to: red) })
        #expect(refused { _ = try CurvesParams().setting(.gray, to: red) })
        #expect(refused { _ = try LevelsParams().setting(.black, to: SIMD3(.nan, 0.1, 0.1)) })
        #expect(refused { _ = try CurvesParams().setting(.white, to: SIMD3(.infinity, 0.1, 0.1)) })
        #expect(refused { _ = try LevelsParams().setting(.gray, to: SIMD3(0.5, 0.5, 0.5), oneChannel: true) })
        // Black and white are neutral already.
        for level in [Float(0), 1] {
            #expect(try LevelsParams().setting(.gray, to: SIMD3(repeating: level)) == LevelsParams())
            #expect(try CurvesParams().setting(.gray, to: SIMD3(repeating: level)) == CurvesParams())
        }
    }

    @Test func valuesAboveWhiteCountAsWhite() throws {
        let bright = SIMD3<Float>(4, 1.5, 0.8)
        let levels = try LevelsParams().setting(.white, to: bright)
        #expect(levels.red.inputWhite == 1 && levels.green.inputWhite == 1 && levels.blue.inputWhite == 0.8)
        #expect(applied(.levels(levels), bright) == .one)
        #expect(applied(.curves(try CurvesParams().setting(.white, to: bright)), bright) == .one)
        #expect(try LevelsParams().setting(.gray, to: SIMD3(2, 3, 4)) == LevelsParams())
        let dark = SIMD3<Float>(-0.2, 0.1, 0.1)
        #expect(applied(.levels(try LevelsParams().setting(.black, to: dark)), dark) == .zero)
    }

    @Test func oneChannelUsesTheSharedSettingsOnly() throws {
        var levels = LevelsParams(), curves = CurvesParams()
        levels.red.gamma = 1.4
        curves.green = [CurvePoint(0, 0), CurvePoint(0.5, 0.6), CurvePoint(1, 1)]
        let color = SIMD3<Float>(repeating: 0.45)
        for (point, target) in [(TonePoint.black, Float(0)), (.white, 1)] {
            let newLevels = try levels.setting(point, to: color, oneChannel: true)
            let newCurves = try curves.setting(point, to: color, oneChannel: true)
            #expect(newLevels.red == levels.red && newLevels.green.isIdentity && newLevels.blue.isIdentity)
            #expect(newCurves.red == curves.red && newCurves.green == curves.green && newCurves.blue == curves.blue)
            #expect(applied(.levels(newLevels), color) == SIMD3(repeating: target))
            #expect(applied(.curves(newCurves), color) == SIMD3(repeating: target))
        }
    }

    @Test(arguments: [false, true]) func sparseMaskHistogramCountsTheEntireCanvas(word: Bool) {
        var mask = LayerMask(size: IntSize(width: 1, height: 1), fill: 255)
        if word { mask.promoteTo16Bit() }
        for height in [65_535, 65_536, 65_537] {
            let canvas = IntRect(x: 0, y: 0, width: 65_536, height: height)
            let bins = mask.counts(in: canvas)
            #expect(bins[255] == canvas.area)
            #expect(bins.reduce(0, +) == canvas.area)
        }
    }

    @Test(arguments: [false, true]) func maskCountsCoverTheCanvas(word: Bool) {
        var mask = LayerMask(size: IntSize(width: 3, height: 2), fill: 40, origin: IntPoint(x: -1, y: 1))
        mask.buffer[0, 0] = 200   // outside the canvas
        mask.buffer[1, 0] = 90
        mask.defaultValue = 255
        if word { mask.promoteTo16Bit() }
        let bins = mask.counts(in: IntRect(x: 0, y: 0, width: 4, height: 4))
        #expect(bins[90] == 1 && bins[40] == 3 && bins[255] == 12 && bins.reduce(0, +) == 16)
    }

    @Test(arguments: [false, true]) func livePaintHistogramMatchesSettledMask(word: Bool) {
        let size = IntSize(width: Tile.size + 1, height: Tile.size + 5)
        var mask = LayerMask(size: size, fill: 40)
        if word { mask.promoteTo16Bit() }
        _ = mask.editPaintTile(TileCoord(x: 0, y: 0)) { tile in
            tile[0] = 90 * 257
            tile[Tile.size + 1] = 0
            return true
        }
        let canvas = IntRect(size: size)
        let live = mask.counts(in: canvas)
        #expect(live[90] == 1 && live[0] == 1 && live[40] == canvas.area - 2)
        let crop = IntRect(x: 1, y: 1, width: 3, height: 4)
        let cropped = mask.counts(in: crop)
        #expect(cropped[0] == 1 && cropped[40] == 11)
        mask.settlePaintTiles()
        #expect(mask.counts(in: canvas) == live)
        #expect(mask.counts(in: crop) == cropped)
    }
}
