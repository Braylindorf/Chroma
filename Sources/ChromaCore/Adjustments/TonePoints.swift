import Foundation
import simd

/// The colors a point picker can make of the color that was clicked.
public enum TonePoint: String, CaseIterable, Sendable { case black, gray, white }

/// What an Auto command sets: all three channels alike, or one of them.
public enum ToneChannel: Sendable { case all, red, green, blue }

/// Why a color can't become the point that was asked for. Nothing changes then.
public struct TonePointError: Error, Equatable, CustomStringConvertible {
    public let description: String

    static let notAColor = TonePointError(description: "That pixel has no usable color.")
    static let tooLight = TonePointError(description: "That color is too light to become black. Click a darker one.")
    static let tooDark = TonePointError(description: "That color is too dark to become white. Click a lighter one.")
    static let notNeutral = TonePointError(
        description: "That color is too strong for the midtones to make it gray. Click one closer to gray.")
    static let oneChannel = TonePointError(description: "A grayscale image is already neutral.")
}

/// The 256-bin channel counts of an image.
public struct ToneCounts: Sendable, Equatable {
    public var red: [UInt32], green: [UInt32], blue: [UInt32]
    public init(red: [UInt32], green: [UInt32], blue: [UInt32]) { self.red = red; self.green = green; self.blue = blue }
}

/// The arithmetic behind Auto and the point pickers.
public enum ToneMath {
    /// The share of pixels Auto lets clip at each end.
    public static let clippedShare = 0.001
    /// The closest two end points may be: the range files can hold and the editors allow.
    static let minimumSpan: Float = 2 / 255

    /// The darkest and lightest levels of `bins` once `clippedShare` of the pixels has been passed over at each end.
    /// `stage` is what happens to the levels before they reach the points being set. Nil for an empty image.
    static func ends(of bins: [UInt32], after stage: (Float) -> Float = { $0 }) -> (low: Float, high: Float)? {
        let scale = Float(max(bins.count - 1, 1))
        let levels = bins.enumerated().filter { $0.element > 0 }
            .map { (value: stage(Float($0.offset) / scale), count: Double($0.element)) }
            .sorted { $0.value < $1.value }
        let allowed = levels.reduce(0) { $0 + $1.count } * clippedShare
        func end(_ levels: some Sequence<(value: Float, count: Double)>) -> Float? {
            var passed = 0.0
            for level in levels {
                passed += level.count
                if passed > allowed { return level.value }
            }
            return nil
        }
        guard let low = end(levels), let high = end(levels.reversed()) else { return nil }
        return (low, high)
    }

    /// One pair of end points for every channel in `channels`, each reaching the points through its own stage: the
    /// widest range any of them needs, so no channel clips more than its share. Nil when no channel has a range.
    static func points(_ channels: [(bins: [UInt32], stage: (Float) -> Float)]) -> (low: Float, high: Float)? {
        let ends = channels.compactMap { self.ends(of: $0.bins, after: $0.stage) }
        guard ends.count == channels.count, ends.contains(where: { $0.low < $0.high }),
              var low = ends.map(\.low).min(), var high = ends.map(\.high).max() else { return nil }
        if high - low < minimumSpan {
            low = clamp((low + high - minimumSpan) / 2, 0, 1 - minimumSpan)
            high = low + minimumSpan
        }
        return (low, high)
    }

    /// Channel values above white are white to these adjustments, and values below black are black.
    static func picked(_ color: SIMD3<Float>) throws(TonePointError) -> SIMD3<Float> {
        guard color.x.isFinite, color.y.isFinite, color.z.isFinite else { throw .notAColor }
        return simd_clamp(color, .zero, .one)
    }

    static func black(_ value: Float, white: Float) throws(TonePointError) -> (black: Float, white: Float) {
        guard value <= 1 - minimumSpan else { throw .tooLight }
        return (value, max(white, min(value + minimumSpan, 1)))
    }

    static func white(_ value: Float, black: Float) throws(TonePointError) -> (black: Float, white: Float) {
        guard value >= minimumSpan else { throw .tooDark }
        return (min(black, value - minimumSpan), value)
    }

    /// A difference no bit depth up to 16 can show.
    static let invisible: Float = 1 / 262_144
}

// MARK: - Levels

extension LevelsChannel {
    /// The channel with its midtones left alone.
    fileprivate func stretched(_ x: Float) -> Float {
        outputBlack + (outputWhite - outputBlack) * clamp((x - inputBlack) / max(inputWhite - inputBlack, 1e-6), 0, 1)
    }

    fileprivate mutating func set(_ points: (black: Float, white: Float)) {
        inputBlack = points.black
        inputWhite = points.white
    }

    /// Sets the midtones so that `x` comes out as `target`.
    fileprivate mutating func setMidtones(_ x: Float, to target: Float) throws(TonePointError) {
        gamma = 1
        guard abs(stretched(x) - target) > ToneMath.invisible else { return }
        let input = clamp((x - inputBlack) / max(inputWhite - inputBlack, 1e-6), 0, 1)
        let output = (target - outputBlack) / (outputWhite - outputBlack)
        guard input > 0, input < 1, output > 0, output < 1 else { throw .notNeutral }
        let exact = log(Double(input)) / log(Double(output))
        gamma = Float(clamp(exact, 0.01, 9.99))
        // Midtones have a range. Just past its end the color still comes out neutral to the eye.
        let reached = outputBlack + (outputWhite - outputBlack) * pow(input, 1 / gamma)
        guard abs(reached - target) <= 0.5 / 255 else { throw .notNeutral }
    }
}

extension LevelsParams {
    private static var channels: [WritableKeyPath<LevelsParams, LevelsChannel>] { [\.red, \.green, \.blue] }

    /// Sets the input black and white points so that `ToneMath.clippedShare` of the pixels counted in `image`, which is
    /// what goes into the adjustment, clips at each end. Nil when the image is empty or has no range to stretch.
    public func automatic(_ channel: ToneChannel, for image: ToneCounts) -> LevelsParams? {
        var result = self
        func stretch(_ path: WritableKeyPath<LevelsParams, LevelsChannel>, _ bins: [UInt32]) -> LevelsParams? {
            guard let points = ToneMath.points([(bins, { $0 })]) else { return nil }
            result[keyPath: path].set((points.low, points.high))
            return result
        }
        switch channel {
        case .red: return stretch(\.red, image.red)
        case .green: return stretch(\.green, image.green)
        case .blue: return stretch(\.blue, image.blue)
        case .all:
            // Each channel's own levels come before the ones they share.
            guard let points = ToneMath.points([
                (image.red, { AdjustmentMath.level($0, red) }), (image.green, { AdjustmentMath.level($0, green) }),
                (image.blue, { AdjustmentMath.level($0, blue) }),
            ]) else { return nil }
            result.rgb.set((points.low, points.high))
            return result
        }
    }

    /// Makes `color`, a straight color going into the adjustment, black, white, or neutral at its own brightness.
    /// Black and white move each channel's input point. Gray moves each channel's midtones and no end point. With
    /// `oneChannel` (a grayscale image) only the shared levels change.
    public func setting(_ point: TonePoint, to color: SIMD3<Float>, oneChannel: Bool = false) throws(TonePointError) -> LevelsParams {
        let color = try ToneMath.picked(color)
        var result = self
        if oneChannel {
            let levels = [AdjustmentMath.level(color.x, red), AdjustmentMath.level(color.y, green), AdjustmentMath.level(color.z, blue)]
            switch point {
            case .black: result.rgb.set(try ToneMath.black(levels.max()!, white: rgb.inputWhite))
            case .white: result.rgb.set(try ToneMath.white(levels.min()!, black: rgb.inputBlack))
            case .gray: throw .oneChannel
            }
            return result
        }
        let stretched = SIMD3(red.stretched(color.x), green.stretched(color.y), blue.stretched(color.z))
        let brightness = AdjustmentMath.luma(stretched)
        for (index, path) in Self.channels.enumerated() {
            switch point {
            case .black: result[keyPath: path].set(try ToneMath.black(color[index], white: self[keyPath: path].inputWhite))
            case .white: result[keyPath: path].set(try ToneMath.white(color[index], black: self[keyPath: path].inputBlack))
            case .gray: try result[keyPath: path].setMidtones(color[index], to: brightness)
            }
        }
        return result
    }
}

// MARK: - Curves

extension CurvesParams {
    private static var channels: [WritableKeyPath<CurvesParams, [CurvePoint]>] { [\.red, \.green, \.blue] }

    /// The curve's points in order, always with two ends.
    private static func ordered(_ curve: [CurvePoint]) -> [CurvePoint] {
        let points = curve.sorted { $0.x < $1.x }
        return points.count > 1 ? points : CurvePoint.identity
    }

    /// The curve starting at black for `value`. Points darker than that go.
    private static func black(_ value: Float, _ curve: [CurvePoint]) throws(TonePointError) -> [CurvePoint] {
        let points = ordered(curve), last = points[points.count - 1]
        let ends = try ToneMath.black(value, white: last.x)
        let inner = points.dropFirst().dropLast().filter { $0.x >= ends.black + ToneMath.minimumSpan && $0.x < ends.white }
        return [CurvePoint(ends.black, 0)] + inner + [CurvePoint(ends.white, last.y)]
    }

    /// The curve ending at white for `value`. Points lighter than that go.
    private static func white(_ value: Float, _ curve: [CurvePoint]) throws(TonePointError) -> [CurvePoint] {
        let points = ordered(curve), first = points[0]
        let ends = try ToneMath.white(value, black: first.x)
        let inner = points.dropFirst().dropLast().filter { $0.x <= ends.white - ToneMath.minimumSpan && $0.x > ends.black }
        return [CurvePoint(ends.black, first.y)] + inner + [CurvePoint(ends.white, 1)]
    }

    /// The curve's ends with one point between them that takes `value` to `target`.
    private static func middle(_ value: Float, to target: Float, _ curve: [CurvePoint]) throws(TonePointError) -> [CurvePoint] {
        let points = ordered(curve), first = points[0], last = points[points.count - 1]
        guard abs(straight(curve, value) - target) > ToneMath.invisible else { return [first, last] }
        // A point needs a level of its own between the ends, which is also the closest files can hold.
        let step: Float = 0.999 / 255
        guard value - first.x >= step, last.x - value >= step else { throw .notNeutral }
        return [first, CurvePoint(value, clamp(target, 0, 1)), last]
    }

    /// What the straight line between the curve's ends makes of `x`.
    private static func straight(_ curve: [CurvePoint], _ x: Float) -> Float {
        let points = ordered(curve), first = points[0], last = points[points.count - 1]
        return first.y + (last.y - first.y) * clamp((x - first.x) / max(last.x - first.x, 1e-6), 0, 1)
    }

    /// Like `LevelsParams.automatic`: the curve becomes a straight line between its two new end points.
    public func automatic(_ channel: ToneChannel, for image: ToneCounts) -> CurvesParams? {
        var result = self
        func stretch(_ path: WritableKeyPath<CurvesParams, [CurvePoint]>,
                     _ channels: [(bins: [UInt32], stage: (Float) -> Float)]) -> CurvesParams? {
            guard let points = ToneMath.points(channels) else { return nil }
            result[keyPath: path] = [CurvePoint(points.low, 0), CurvePoint(points.high, 1)]
            return result
        }
        switch channel {
        case .red: return stretch(\.red, [(image.red, { $0 })])
        case .green: return stretch(\.green, [(image.green, { $0 })])
        case .blue: return stretch(\.blue, [(image.blue, { $0 })])
        case .all:
            return stretch(\.rgb, [(image.red, AdjustmentCurve(red).sample), (image.green, AdjustmentCurve(green).sample),
                                   (image.blue, AdjustmentCurve(blue).sample)])
        }
    }

    /// Like `LevelsParams.setting`: black and white move each channel's end point, and gray replaces what lies between
    /// them with one middle point.
    public func setting(_ point: TonePoint, to color: SIMD3<Float>, oneChannel: Bool = false) throws(TonePointError) -> CurvesParams {
        let color = try ToneMath.picked(color)
        var result = self
        if oneChannel {
            let levels = zip(Self.channels, [color.x, color.y, color.z]).map { AdjustmentCurve(self[keyPath: $0]).sample($1) }
            switch point {
            case .black: result.rgb = try Self.black(levels.max()!, rgb)
            case .white: result.rgb = try Self.white(levels.min()!, rgb)
            case .gray: throw .oneChannel
            }
            return result
        }
        let brightness = AdjustmentMath.luma(SIMD3(Self.straight(red, color.x), Self.straight(green, color.y),
                                                   Self.straight(blue, color.z)))
        for (index, path) in Self.channels.enumerated() {
            let curve = self[keyPath: path]
            result[keyPath: path] = switch point {
            case .black: try Self.black(color[index], curve)
            case .white: try Self.white(color[index], curve)
            case .gray: try Self.middle(color[index], to: brightness, curve)
            }
        }
        return result
    }
}
