// App-wide view preferences for rulers, the document grid and guides (View ▸ Grid & Guides…), shared by every window and persisted in user defaults.
import AppKit
import ChromaCore
import Observation

/// How gridlines are stroked (the grid's Style).
enum GridLineStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case lines, dashed, dots
    var id: String { rawValue }
    var label: String {
        switch self { case .lines: "Lines"; case .dashed: "Dashed Lines"; case .dots: "Dots" }
    }
    /// Dash lengths in view points (empty: solid).
    var dashPattern: [CGFloat] {
        switch self { case .lines: []; case .dashed: [4, 3]; case .dots: [1, 3] }
    }
}

/// How guides are stroked.
enum GuideLineStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case solid, dotted
    var id: String { rawValue }
    var label: String { self == .solid ? "Solid" : "Dotted" }
    /// Dash lengths in view points (empty: solid).
    var dashPattern: [CGFloat] { self == .solid ? [] : [2, 3] }
}

/// The document grid: a gridline every `spacing` (in `spacingUnit`) with `subdivisions` cells between gridlines.
struct GridSettings: Codable, Equatable, Sendable {
    var spacing: Double = 100
    /// Raw value of a `LengthUnit` (percent spaces lines by a share of the document's width/height).
    var spacingUnitRaw: String = LengthUnit.pixels.rawValue
    var subdivisions: Int = 4
    var style: GridLineStyle = .lines
    var color = RGBA(r: 0.55, g: 0.55, b: 0.55)

    var spacingUnit: LengthUnit {
        get { LengthUnit(rawValue: spacingUnitRaw) ?? .pixels }
        set { spacingUnitRaw = newValue.rawValue }
    }

    static let `default` = GridSettings()
}

/// How guides look.
struct GuideAppearance: Codable, Equatable, Sendable {
    var style: GuideLineStyle = .solid
    /// The cyan-leaning guide color (matches the former `CanvasStyle.guide` teal).
    var color = RGBA(r: 0.19, g: 0.69, b: 0.78)

    static let `default` = GuideAppearance()
}

/// Ruler units, the resolution unit shown in Properties, the grid and guide looks. One instance per app.
@Observable
@MainActor
final class CanvasPreferences {
    static let shared = CanvasPreferences()

    private enum Key {
        static let rulerUnit = "chroma.rulerUnit"
        static let resolutionUnit = "chroma.resolutionUnit"
        static let grid = "chroma.gridSettings"
        static let guides = "chroma.guideAppearance"
        static let aspectLocked = "chroma.properties.canvasAspectLocked"
        static let section = "chroma.properties.open."
    }

    /// Units for the rulers and the Properties panel's sizes.
    var rulerUnit: LengthUnit { didSet { if rulerUnit != oldValue { defaults.set(rulerUnit.rawValue, forKey: Key.rulerUnit) } } }
    /// How Properties shows resolution (documents always store pixels per inch).
    var resolutionUnit: ResolutionUnit {
        didSet { if resolutionUnit != oldValue { defaults.set(resolutionUnit.rawValue, forKey: Key.resolutionUnit) } }
    }
    var grid: GridSettings { didSet { if grid != oldValue { save(grid, Key.grid) } } }
    var guides: GuideAppearance { didSet { if guides != oldValue { save(guides, Key.guides) } } }
    /// The Properties panel's chain: width and height change together.
    var canvasAspectLocked: Bool { didSet { if canvasAspectLocked != oldValue { defaults.set(canvasAspectLocked, forKey: Key.aspectLocked) } } }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        rulerUnit = defaults.string(forKey: Key.rulerUnit).flatMap(LengthUnit.init(rawValue:)) ?? .pixels
        resolutionUnit = defaults.string(forKey: Key.resolutionUnit).flatMap(ResolutionUnit.init(rawValue:)) ?? .pixelsPerInch
        grid = Self.load(GridSettings.self, Key.grid, defaults) ?? .default
        guides = Self.load(GuideAppearance.self, Key.guides, defaults) ?? .default
        canvasAspectLocked = defaults.object(forKey: Key.aspectLocked) as? Bool ?? true
    }

    /// Whether a Properties section is expanded (open unless the user closed it).
    func isSectionOpen(_ id: String) -> Bool { defaults.object(forKey: Key.section + id) as? Bool ?? true }
    func setSectionOpen(_ id: String, _ open: Bool) { defaults.set(open, forKey: Key.section + id) }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
    private static func load<T: Decodable>(_ type: T.Type, _ key: String, _ defaults: UserDefaults) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}

extension RGBA {
    /// sRGB `CGColor` with an extra opacity factor (canvas overlays).
    func cgColor(alpha factor: Double = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: CGFloat(a) * CGFloat(factor))
    }
}

// MARK: - Ruler ticks

/// One ruler tick: its document-pixel position, whether it is a labelled major tick, and the label.
struct RulerTick: Equatable {
    var position: Double
    var isMajor: Bool
    var label: String?
}

/// Ruler tick math in any unit: the smallest "nice" label step (in the unit) that leaves room between labels, its
/// subdivisions, and the ticks across a document range. Pure, so every unit is testable.
enum RulerScale {
    /// Label steps, in the ruler's unit.
    static let niceSteps: [Double] = [0.01, 0.02, 0.05, 0.1, 0.25, 0.5, 1, 2, 5, 10, 20, 25, 50, 100, 200, 250, 500,
                                      1000, 2000, 2500, 5000, 10_000, 20_000, 25_000, 50_000, 100_000, 200_000, 500_000]

    struct Layout: Equatable {
        /// Units between labels.
        var step: Double
        /// Minor ticks per label step (1 = none between labels).
        var divisions: Int
        /// Decimal places the labels need.
        var decimals: Int
    }

    /// Document pixels in one unit (percent: of `reference`).
    static func pixelsPerUnit(_ unit: LengthUnit, resolution: Double, reference: Double) -> Double {
        max(unit.toPixels(1, resolution: max(resolution, 1e-6), reference: max(reference, 1)), 1e-9)
    }

    /// The label step and subdivisions for `pointsPerPixel` (view points per document pixel).
    static func layout(pointsPerPixel: Double, unit: LengthUnit, resolution: Double, reference: Double,
                       minLabelSpacing: Double = 50, minTickSpacing: Double = 5) -> Layout {
        let ppu = pixelsPerUnit(unit, resolution: resolution, reference: reference) * pointsPerPixel
        // Pixels and percent count whole units at most zoom levels; never label fractions of a pixel.
        let steps = unit == .pixels ? niceSteps.filter { $0 >= 1 } : niceSteps
        let step = steps.first { $0 * ppu >= minLabelSpacing } ?? (niceSteps.last ?? 1) * 10
        let mantissa = step / pow(10, floor(log10(step)))
        let options: [Int] = switch mantissa {
        case ..<1.5: [10, 5, 2]
        case ..<2.25: [4, 2]
        case ..<3: [5]
        default: [5]
        }
        var divisions = 1
        for d in options {
            let minor = step / Double(d)
            if minor * ppu >= minTickSpacing, unit != .pixels || minor >= 1 - 1e-9 {
                divisions = d; break
            }
        }
        return Layout(step: step, divisions: divisions, decimals: decimals(step))
    }

    /// Decimal places of a nice step (0.25 → 2, 0.5 → 1, 10 → 0).
    static func decimals(_ step: Double) -> Int {
        var d = 0
        var v = step
        while d < 4, abs(v - v.rounded()) > 1e-9 { v *= 10; d += 1 }
        return d
    }

    /// Ticks between document pixels `lo` and `hi` (either order). Capped so a degenerate scale can't loop forever.
    static func ticks(from lo: Double, to hi: Double, pointsPerPixel: Double, unit: LengthUnit, resolution: Double,
                      reference: Double, minLabelSpacing: Double = 50) -> (layout: Layout, ticks: [RulerTick]) {
        let l = layout(pointsPerPixel: pointsPerPixel, unit: unit, resolution: resolution, reference: reference,
                       minLabelSpacing: minLabelSpacing)
        let pxPerUnit = pixelsPerUnit(unit, resolution: resolution, reference: reference)
        let a = min(lo, hi) / pxPerUnit, b = max(lo, hi) / pxPerUnit
        let minor = l.step / Double(l.divisions)
        let k0 = Int((a / minor).rounded(.down)), k1 = Int((b / minor).rounded(.up))
        guard k1 >= k0, k1 - k0 < 20_000 else { return (l, []) }
        var out: [RulerTick] = []
        out.reserveCapacity(k1 - k0 + 1)
        for k in k0...k1 {
            let v = Double(k) * minor
            let major = k % l.divisions == 0
            out.append(RulerTick(position: v * pxPerUnit, isMajor: major,
                                 label: major ? label(Double(k / l.divisions) * l.step, decimals: l.decimals) : nil))
        }
        return (l, out)
    }

    static func label(_ v: Double, decimals: Int) -> String {
        let s = NumberText.format(v, precision: decimals)
        return s == "-0" ? "0" : s
    }
}

// MARK: - Grid geometry

/// Where gridlines fall, in document pixels. Lines start at the document's top-left corner.
enum GridGeometry {
    /// Gridline spacing in document pixels along x (vertical lines) and y (horizontal lines).
    static func spacing(_ g: GridSettings, resolution: Double, documentSize: IntSize) -> (x: Double, y: Double) {
        let u = g.spacingUnit
        let v = max(g.spacing, 1e-6)
        return (u.toPixels(v, resolution: max(resolution, 1e-6), reference: Double(documentSize.width)),
                u.toPixels(v, resolution: max(resolution, 1e-6), reference: Double(documentSize.height)))
    }

    /// The interval and subdivision count drawn at this scale, or nil when the lines are too dense.
    static func lineLayout(spacing: Double, subdivisions: Int, scale: Double, minSpacing: Double = 4)
        -> (step: Double, subdivisions: Int)? {
        guard spacing.isFinite, spacing > 0, spacing * scale >= minSpacing else { return nil }
        let subs = max(subdivisions, 1)
        let minor = spacing / Double(subs)
        return minor * scale >= minSpacing ? (minor, subs) : (spacing, 1)
    }

    /// Gridline and subdivision positions on one axis of length `length`, inside `visible` (document pixels).
    /// Level of detail: subdivisions drop out below `minSpacing` view points apart, then the gridlines too.
    static func lines(length: Double, spacing: Double, subdivisions: Int, visible: ClosedRange<Double>, zoom: Double,
                      minSpacing: Double = 4, maxLines: Int = 4000) -> (major: [Double], minor: [Double]) {
        guard length > 0, let layout = lineLayout(spacing: spacing, subdivisions: subdivisions, scale: zoom,
                                                    minSpacing: minSpacing) else { return ([], []) }
        let lo = max(visible.lowerBound, 0), hi = min(visible.upperBound, length)
        guard hi >= lo else { return ([], []) }
        let unit = layout.step
        let k0 = Int((lo / unit).rounded(.up)), k1 = Int((hi / unit + 1e-9).rounded(.down))
        guard k1 >= k0, k1 - k0 <= maxLines else { return ([], []) }
        var major: [Double] = [], minorLines: [Double] = []
        for k in k0...k1 {
            let p = Double(k) * unit
            if k.isMultiple(of: layout.subdivisions) { major.append(p) } else { minorLines.append(p) }
        }
        return (major, minorLines)
    }
}
