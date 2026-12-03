// CONTRACT. Measurement units shared by File ▸ New, Image Size / Canvas Size, the Properties
// panel's Canvas and Rulers & Grids sections, and the rulers. Keep names and raw values (persisted).
import Foundation

/// Length units for size fields and rulers. Percent is relative to a reference size.
enum LengthUnit: String, CaseIterable, Identifiable {
    case pixels, percent, inches, centimeters, millimeters, points, picas
    var id: String { rawValue }
    var label: String {
        switch self {
        case .pixels: "Pixels"; case .percent: "Percent"; case .inches: "Inches"; case .centimeters: "Centimeters"
        case .millimeters: "Millimeters"; case .points: "Points"; case .picas: "Picas"
        }
    }
    var suffix: String {
        switch self {
        case .pixels: "px"; case .percent: "%"; case .inches: "in"; case .centimeters: "cm"; case .millimeters: "mm"
        case .points: "pt"; case .picas: "pc"
        }
    }
    var precision: Int { self == .pixels ? 0 : 2 }
    var isPhysical: Bool { ![.pixels, .percent].contains(self) }
    /// Units per inch for physical units (PostScript points: 72/in; picas: 6/in).
    var perInch: Double? {
        switch self {
        case .inches: 1; case .centimeters: 2.54; case .millimeters: 25.4; case .points: 72; case .picas: 6
        case .pixels, .percent: nil
        }
    }

    func fromPixels(_ px: Double, resolution: Double, reference: Double) -> Double {
        switch self {
        case .pixels: px
        case .percent: reference > 0 ? px / reference * 100 : 100
        default: px / resolution * (perInch ?? 1)
        }
    }
    func toPixels(_ v: Double, resolution: Double, reference: Double) -> Double {
        switch self {
        case .pixels: v
        case .percent: v / 100 * reference
        default: v / (perInch ?? 1) * resolution
        }
    }
}

/// How a resolution is shown. Documents always store pixels per inch; this only changes the display.
enum ResolutionUnit: String, CaseIterable, Identifiable {
    case pixelsPerInch, pixelsPerCentimeter
    var id: String { rawValue }
    var label: String { self == .pixelsPerInch ? "Pixels/Inch" : "Pixels/Centimeter" }
    var suffix: String { self == .pixelsPerInch ? "ppi" : "px/cm" }
    func fromPPI(_ ppi: Double) -> Double { self == .pixelsPerInch ? ppi : ppi / 2.54 }
    func toPPI(_ v: Double) -> Double { self == .pixelsPerInch ? v : v * 2.54 }
}

// MARK: - Coding and document units

extension LengthUnit: Codable {
    /// The units a document's size can be entered in (everything but percent, which needs a reference size).
    static let documentUnits: [LengthUnit] = allCases.filter { $0 != .percent }

    /// Display precision for a value already in this unit: pixels are whole; picas and inches get 3 decimals so
    /// fractions like 10.1875 in or 0.125 in (⅛) survive the round trip; metric and points 2.
    var fieldPrecision: Int {
        switch self {
        case .pixels: 0
        case .inches, .picas: 3
        case .percent, .centimeters, .millimeters, .points: 2
        }
    }

    /// One ↑/↓ press in a size field: a pixel, ⅛ inch, a millimeter, a point, half a pica…
    var fieldStep: Double {
        switch self {
        case .pixels, .percent, .millimeters, .points: 1
        case .inches: 0.125
        case .centimeters: 0.1
        case .picas: 0.5
        }
    }
}

extension ResolutionUnit: Codable {}
