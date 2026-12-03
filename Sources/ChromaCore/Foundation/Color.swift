import CoreGraphics
import Foundation

/// A straight (non‑premultiplied) color in the document's encoded color space, components 0…1.
/// Pixel storage uses premultiplied values; convert with `premultiplied` / `init(premultiplied:)`.
public struct RGBA: Hashable, Codable, Sendable, CustomStringConvertible {
    public var r: Float
    public var g: Float
    public var b: Float
    public var a: Float

    public init(r: Float, g: Float, b: Float, a: Float = 1) { self.r = r; self.g = g; self.b = b; self.a = a }
    public init(white: Float, a: Float = 1) { self.init(r: white, g: white, b: white, a: a) }
    public init(_ v: SIMD4<Float>) { self.init(r: v.x, g: v.y, b: v.z, a: v.w) }
    /// From a premultiplied SIMD value.
    public init(premultiplied p: SIMD4<Float>) {
        if p.w <= 0 { self.init(r: 0, g: 0, b: 0, a: 0); return }
        self.init(r: p.x / p.w, g: p.y / p.w, b: p.z / p.w, a: p.w)
    }

    public var simd: SIMD4<Float> { SIMD4(r, g, b, a) }
    public var premultiplied: SIMD4<Float> { SIMD4(r * a, g * a, b * a, a) }
    public func withAlpha(_ a: Float) -> RGBA { RGBA(r: r, g: g, b: b, a: a) }

    public static let black = RGBA(r: 0, g: 0, b: 0)
    public static let white = RGBA(r: 1, g: 1, b: 1)
    public static let clear = RGBA(r: 0, g: 0, b: 0, a: 0)

    /// Rec.601 luma, for luminosity decisions on encoded values.
    public var luma: Float { 0.299 * r + 0.587 * g + 0.114 * b }

    // MARK: Hex
    /// "RRGGBB" (no #), uppercase.
    public var hex: String {
        func c(_ v: Float) -> Int { Int((clamp(v, 0, 1) * 255).rounded()) }
        return String(format: "%02X%02X%02X", c(r), c(g), c(b))
    }
    /// Accepts "#RGB", "RGB", "#RRGGBB", "RRGGBB", "#RRGGBBAA".
    public init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
        if s.count == 6 {
            self.init(r: Float((v >> 16) & 0xFF) / 255, g: Float((v >> 8) & 0xFF) / 255, b: Float(v & 0xFF) / 255)
        } else {
            self.init(r: Float((v >> 24) & 0xFF) / 255, g: Float((v >> 16) & 0xFF) / 255,
                      b: Float((v >> 8) & 0xFF) / 255, a: Float(v & 0xFF) / 255)
        }
    }

    // MARK: HSB (h 0…360, s,b 0…1)
    public var hsb: (h: Float, s: Float, b: Float) {
        let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
        var h: Float = 0
        if d > 0 {
            if mx == r { h = 60 * ((g - b) / d).truncatingRemainder(dividingBy: 6) }
            else if mx == g { h = 60 * ((b - r) / d + 2) }
            else { h = 60 * ((r - g) / d + 4) }
        }
        if h < 0 { h += 360 }
        return (h, mx == 0 ? 0 : d / mx, mx)
    }
    public init(h: Float, s: Float, b: Float, a: Float = 1) {
        let hh = (h.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60
        let c = b * s, x = c * (1 - abs(hh.truncatingRemainder(dividingBy: 2) - 1)), m = b - c
        let (r1, g1, b1): (Float, Float, Float)
        switch Int(hh) {
        case 0: (r1, g1, b1) = (c, x, 0)
        case 1: (r1, g1, b1) = (x, c, 0)
        case 2: (r1, g1, b1) = (0, c, x)
        case 3: (r1, g1, b1) = (0, x, c)
        case 4: (r1, g1, b1) = (x, 0, c)
        default: (r1, g1, b1) = (c, 0, x)
        }
        self.init(r: r1 + m, g: g1 + m, b: b1 + m, a: a)
    }

    public func cgColor(in space: CGColorSpace) -> CGColor {
        CGColor(colorSpace: space, components: [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(a)])
            ?? CGColor(red: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: CGFloat(a))
    }

    public var description: String { "RGBA(#\(hex), a: \(a))" }
}

/// The macOS system profiles named by legacy documents and the New Document picker.
public enum ColorProfile: String, Codable, Sendable, CaseIterable, Identifiable {
    case sRGB
    case displayP3
    case adobeRGB

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .sRGB: "sRGB IEC61966-2.1"
        case .displayP3: "Display P3"
        case .adobeRGB: "Adobe RGB (1998)"
        }
    }
    public var cgColorSpace: CGColorSpace {
        switch self {
        case .sRGB: CGColorSpace(name: CGColorSpace.sRGB)!
        case .displayP3: CGColorSpace(name: CGColorSpace.displayP3)!
        case .adobeRGB: CGColorSpace(name: CGColorSpace.adobeRGB1998)!
        }
    }
}
