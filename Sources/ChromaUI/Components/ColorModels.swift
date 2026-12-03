// The number systems a color can be edited in (RGB, HSB, K, CMYK, Lab), converted through the profiles of the
// document it belongs to. The Color panel's sliders read and write their numbers here.
import ChromaCore
import CoreGraphics
import PrismColorApple
import PrismColorCore

/// The Color panel's views. Raw values are permanent (they are stored in preferences).
enum ColorPanelMode: String, CaseIterable, Identifiable, Sendable {
    case square, rgb, hsb, grayscale, cmyk, lab
    var id: String { rawValue }

    var title: String {
        switch self {
        case .square: "Square"
        case .rgb: "RGB"
        case .hsb: "HSB"
        case .grayscale: "Grayscale"
        case .cmyk: "CMYK"
        case .lab: "Lab"
        }
    }

    struct Channel {
        var name: String
        var symbol: String
        var range: ClosedRange<Double>
        var precision = 0
        var unit = ""
    }

    /// One slider each, in the order of the mode's numbers. The square edits the HSB numbers.
    var channels: [Channel] {
        func percent(_ name: String, _ symbol: String, _ precision: Int = 0) -> Channel {
            Channel(name: name, symbol: symbol, range: 0...100, precision: precision, unit: "%")
        }
        return switch self {
        case .rgb: [Channel(name: "Red", symbol: "R", range: 0...255), Channel(name: "Green", symbol: "G", range: 0...255),
                    Channel(name: "Blue", symbol: "B", range: 0...255)]
        case .square, .hsb: [Channel(name: "Hue", symbol: "H", range: 0...360, unit: "°"), percent("Saturation", "S"),
                             percent("Brightness", "B")]
        case .grayscale: [percent("Gray", "K", 1)]
        case .cmyk: [percent("Cyan", "C", 1), percent("Magenta", "M", 1), percent("Yellow", "Y", 1), percent("Black", "K", 1)]
        case .lab: [Channel(name: "Lightness", symbol: "L", range: 0...100), Channel(name: "a", symbol: "a", range: -128...127),
                    Channel(name: "b", symbol: "b", range: -128...127)]
        }
    }
}

/// What a paint swatch holds: numbers as `InterfaceColors` describes them, or an ink recipe in a CMYK pixel target.
enum PaintSwatch: Equatable {
    case color(RGBA)
    case ink(CMYKSample)
}

/// Converts between swatches and each mode's numbers. Transforms are compiled the first time a mode needs them and
/// reused, and `for(_:)` hands out the same converter while the profiles stay the same, so a drag compiles nothing.
@MainActor
final class ColorModelConverter {
    /// Everything that gives the numbers their meaning.
    struct Space: Equatable {
        /// What a swatch's numbers mean outside a CMYK pixel target.
        var interface: InterfaceColors
        /// Set when the swatch is an ink recipe of this depth.
        var ink: CMYKFormat?
        /// The document's CMYK profile, or the one in Color Settings.
        var press: CMYKProfile?
        /// What K means where the document has no gray of its own.
        var gray: WorkingColorProfile
        var settings: InkConversionSettings

        static func == (a: Space, b: Space) -> Bool {
            a.interface == b.interface && a.ink == b.ink && a.press?.digest == b.press?.digest && a.gray == b.gray
                && a.settings == b.settings
        }
    }

    private static var recent: [ColorModelConverter] = []

    static func `for`(_ space: Space) -> ColorModelConverter {
        if let i = recent.firstIndex(where: { $0.space == space }) {
            if i > 0 { recent.insert(recent.remove(at: i), at: 0) }
            return recent[0]
        }
        let made = ColorModelConverter(space)
        // Enough for a document in each of a few windows.
        recent = [made] + recent.prefix(3)
        return made
    }

    let space: Space
    private init(_ space: Space) { self.space = space }

    // MARK: Transforms

    /// The profile a plain swatch's numbers are in (managed Grayscale swatches are sRGB until they are painted).
    private var working: WorkingColorProfile {
        switch space.interface {
        case .working(let p), .projected(let p, _): p
        case .sRGB, .gray, .grayStored: .sRGB
        }
    }

    private func press() throws -> CMYKProfile {
        guard let press = space.press else { throw CMYKColorError.unavailableProfile }
        return press
    }

    private lazy var toGray = Result { try InkColorTransform(source: working.apple, destination: space.gray.apple, settings: space.settings) }
    private lazy var fromGray = Result { try InkColorTransform(source: space.gray.apple, destination: working.apple, settings: space.settings) }
    private lazy var toPress = Result { try InkColorTransform(source: working.apple, destination: press().appleProfile, settings: space.settings) }
    private lazy var fromPress = Result { try InkColorTransform(source: press().appleProfile, destination: working.apple, settings: space.settings) }
    private lazy var toLab = Result { try labConversion(.deviceToLab) }
    private lazy var fromLab = Result { try labConversion(.labToDevice) }

    /// D50 Lab of the document's own channels, relative colorimetric without black point compensation, as the
    /// Color Samplers read it.
    private func labConversion(_ direction: LabConversion.Direction) throws -> LabConversion {
        let device: AppleProfile = if space.ink != nil { try press().appleProfile } else if let gray { gray.apple } else { working.apple }
        return try LabConversion(profile: device, direction: direction, options: InkConversionSettings(compensateBlack: false).options())
    }

    /// The document's managed gray profile.
    private var gray: WorkingColorProfile? {
        if case .gray(let p) = space.interface { return p }
        return nil
    }

    /// Bitmap and 32-bit Grayscale hold the gray itself in all three numbers.
    private var holdsGrayNumbers: Bool {
        if case .projected(_, let mode) = space.interface { return mode == .grayscale || mode == .bitmap }
        return false
    }

    // MARK: Swatch → numbers

    /// `swatch` in `mode`'s numbers. HSB keeps the hue and saturation of `previous` where a gray or black can't say them.
    func numbers(of swatch: PaintSwatch, in mode: ColorPanelMode, keeping previous: [Double]? = nil) throws -> [Double] {
        let color: RGBA
        switch swatch {
        case .color(let c): color = c
        case .ink(let sample):
            guard let format = space.ink else { throw CMYKColorError.conversionFailed }
            let inks = (0..<4).map { Double(sample.ink[$0]) / Double(format.maximum) }
            if mode == .cmyk { return inks.map { $0 * 100 } }
            if mode == .lab { return lab(try toLab.get().convert(SIMD4(inks[0], inks[1], inks[2], inks[3]))) }
            color = try InkPreviewTransforms.for(press()).preview([sample], format: format)[0]
        }
        switch mode {
        case .rgb:
            return [color.r, color.g, color.b].map { Double($0) * 255 }
        case .square, .hsb:
            let last = previous.flatMap { $0.count == 3 ? HSBA(h: $0[0], s: $0[1] / 100, b: $0[2] / 100) : nil }
            let hsb = last?.adopting(color) ?? HSBA(color)
            return [hsb.h, hsb.s * 100, hsb.b * 100]
        case .grayscale:
            return [clamp(1 - Double(try grayCode(color)), 0, 1) * 100]
        case .cmyk:
            return try toPress.get().convert([color.r, color.g, color.b]).map { clamp(Double($0), 0, 1) * 100 }
        case .lab:
            let numbers = space.interface.documentNumbers(color)
            return lab(try toLab.get().convert(gray == nil ? SIMD4(Double(numbers.r), Double(numbers.g), Double(numbers.b), 0)
                                                           : SIMD4(Double(numbers.r), 0, 0, 0)))
        }
    }

    private func lab(_ value: SIMD4<Double>) -> [Double] {
        [clamp(value.x, 0, 100), clamp(value.y, -128, 127), clamp(value.z, -128, 127)]
    }

    private func grayCode(_ color: RGBA) throws -> Float {
        if gray != nil || holdsGrayNumbers { return space.interface.documentNumbers(color).r }
        return try toGray.get().convert([color.r, color.g, color.b])[0]
    }

    // MARK: Numbers → swatch

    /// Changes one number of `swatch`, whose numbers in `mode` are `numbers`. An ink recipe keeps its other three
    /// codes, and every swatch its coverage.
    func changing(_ swatch: PaintSwatch, channel: Int, to value: Double, of numbers: [Double], in mode: ColorPanelMode) throws -> PaintSwatch {
        if case .ink(var sample) = swatch, mode == .cmyk, let format = space.ink {
            sample.ink[channel] = Self.code(value / 100, format)
            return .ink(sample)
        }
        var changed = numbers
        changed[channel] = value
        return try replacing(swatch, with: changed, in: mode)
    }

    /// The swatch for new numbers, with the coverage of the one it replaces.
    func replacing(_ swatch: PaintSwatch, with numbers: [Double], in mode: ColorPanelMode) throws -> PaintSwatch {
        switch (try swatches([numbers], in: mode)[0], swatch) {
        case (.color(let c), .color(let old)): return .color(c.withAlpha(old.a))
        case (.ink(var sample), .ink(let old)):
            sample.alpha = old.alpha
            return .ink(sample)
        case (let made, _): return made
        }
    }

    private static func code(_ v: Double, _ format: CMYKFormat) -> UInt16 {
        UInt16((clamp(v, 0, 1) * Double(format.maximum)).rounded())
    }

    private func swatches(_ rows: [[Double]], in mode: ColorPanelMode) throws -> [PaintSwatch] {
        guard let format = space.ink else { return try colors(rows, in: mode).map(PaintSwatch.color) }
        func sample(_ inks: some Collection<Double>) -> CMYKSample {
            let i = Array(inks)
            return CMYKSample(ink: SIMD4(Self.code(i[0], format), Self.code(i[1], format), Self.code(i[2], format), Self.code(i[3], format)),
                              alpha: format.maximum)
        }
        switch mode {
        case .cmyk:
            return rows.map { .ink(sample($0.map { $0 / 100 })) }
        case .lab:
            let inks = try fromLab.get().convert(rows.flatMap { $0.map { Float($0) } }).map { Double($0) }
            return rows.indices.map { .ink(sample(inks[$0 * 4..<$0 * 4 + 4])) }
        default:
            let previews = try InkPreviewTransforms.for(press())
            return try colors(rows, in: mode).map { .ink(try previews.separating($0, format: format)) }
        }
    }

    /// Plain swatches in `working`.
    private func colors(_ rows: [[Double]], in mode: ColorPanelMode) throws -> [RGBA] {
        func rgb(_ packed: [Float]) -> [RGBA] {
            stride(from: 0, to: packed.count, by: 3).map {
                RGBA(r: clamp(packed[$0], 0, 1), g: clamp(packed[$0 + 1], 0, 1), b: clamp(packed[$0 + 2], 0, 1))
            }
        }
        /// The neutral swatch the document turns back into this gray code.
        func neutral(_ code: Float, in p: WorkingColorProfile) -> RGBA {
            let c = p.graySpace?.previewInChrome(RGBA(white: code)) ?? RGBA(white: code)
            return RGBA(white: clamp(c.g, 0, 1))
        }
        switch mode {
        case .rgb:
            return rows.map { RGBA(r: Float($0[0] / 255), g: Float($0[1] / 255), b: Float($0[2] / 255)) }
        case .square, .hsb:
            return rows.map { HSBA(h: $0[0], s: $0[1] / 100, b: $0[2] / 100).rgba }
        case .grayscale:
            let codes = rows.map { Float(1 - $0[0] / 100) }
            if let gray { return codes.map { neutral($0, in: gray) } }
            if holdsGrayNumbers { return codes.map { RGBA(white: $0) } }
            return rgb(try fromGray.get().convert(codes)).map { RGBA(white: $0.g) }
        case .cmyk:
            return rgb(try fromPress.get().convert(rows.flatMap { $0.map { Float($0 / 100) } }))
        case .lab:
            let device = try fromLab.get().convert(rows.flatMap { $0.map { Float($0) } })
            if let gray { return device.map { neutral(clamp($0, 0, 1), in: gray) } }
            return rgb(device)
        }
    }

    // MARK: Range

    /// Whether the document can't hold these Lab numbers, so `swatch` is the clipped color: more than a just
    /// visible CIE76 distance away (2 for inks, which are rounded to codes, as in the ink dialog).
    func clips(lab numbers: [Double], to swatch: PaintSwatch) -> Bool {
        guard numbers.count == 3, let held = try? self.numbers(of: swatch, in: .lab) else { return false }
        return Colorimetry.deltaE76(Lab(numbers[0], numbers[1], numbers[2]), Lab(held[0], held[1], held[2])) > (space.ink == nil ? 1 : 2)
    }

    // MARK: Gradients

    static let gradientSamples = 48
    private struct GradientKey: Hashable { var mode: ColorPanelMode; var channel: Int; var others: [Double] }
    private var gradients: [GradientKey: CGImage] = [:]
    private var gradientOrder: [GradientKey] = []
    /// How many gradients have been drawn (tests).
    private(set) var gradientsDrawn = 0

    /// What the slider for `channel` gives from end to end with the other numbers as they are, as the document
    /// shows it. Cached, so only the sliders whose color changed draw again.
    func gradient(_ channel: Int, of numbers: [Double], in mode: ColorPanelMode) -> CGImage? {
        guard mode.channels.indices.contains(channel), numbers.count == mode.channels.count else { return nil }
        var key = GradientKey(mode: mode, channel: channel, others: numbers)
        key.others[channel] = 0
        if let image = gradients[key] {
            // The slider being dragged keeps its gradient while the others go through theirs.
            if gradientOrder.last != key, let i = gradientOrder.firstIndex(of: key) { gradientOrder.append(gradientOrder.remove(at: i)) }
            return image
        }
        let range = mode.channels[channel].range, n = Self.gradientSamples
        let rows = (0..<n).map { i in
            var row = numbers
            row[channel] = range.lowerBound + (Double(i) + 0.5) / Double(n) * (range.upperBound - range.lowerBound)
            return row
        }
        guard let swatches = try? swatches(rows, in: mode), let image = image(swatches) else { return nil }
        gradientsDrawn += 1
        gradients[key] = image
        gradientOrder.append(key)
        if gradientOrder.count > 16 { gradients[gradientOrder.removeFirst()] = nil }
        return image
    }

    private func image(_ swatches: [PaintSwatch]) -> CGImage? {
        guard let format = space.ink else {
            let colors = swatches.compactMap { if case .color(let c) = $0 { c } else { nil } }
            return space.interface.previewImage(colors, width: colors.count, height: 1)
        }
        let samples = swatches.compactMap { if case .ink(let s) = $0 { s } else { nil } }
        guard let press = space.press, let colors = try? InkPreviewTransforms.for(press).preview(samples, format: format) else { return nil }
        return InterfaceColors.sRGB.previewImage(colors, width: colors.count, height: 1)
    }
}
