// Color helpers shared by every color control.
import AppKit
import ChromaCore
import SwiftUI

public extension RGBA {
    /// SwiftUI color for controls whose input is in sRGB.
    var swiftUIColor: Color { Color(.sRGB, red: Double(r), green: Double(g), blue: Double(b), opacity: Double(a)) }

    /// Opaque version, for chips that show the color without its alpha.
    var opaqueColor: Color { Color(.sRGB, red: Double(r), green: Double(g), blue: Double(b), opacity: 1) }
    /// 0–255 components for numeric fields.
    var bytes: (r: Int, g: Int, b: Int) {
        func c(_ v: Float) -> Int { Int((clamp(v, 0, 1) * 255).rounded()) }
        return (c(r), c(g), c(b))
    }
}

/// Hue/saturation/brightness/alpha kept separately from RGB so hue survives at zero saturation.
public struct HSBA: Equatable, Sendable {
    /// 0…360
    public var h: Double
    /// 0…1
    public var s: Double
    /// 0…1
    public var b: Double
    /// 0…1
    public var a: Double

    public init(h: Double, s: Double, b: Double, a: Double = 1) { self.h = h; self.s = s; self.b = b; self.a = a }
    public init(_ c: RGBA) {
        let v = c.hsb
        self.init(h: Double(v.h), s: Double(v.s), b: Double(v.b), a: Double(c.a))
    }
    public var rgba: RGBA { RGBA(h: Float(h), s: Float(s), b: Float(b), a: Float(a)) }

    /// Keeps the previous hue/saturation when the new color can't express them (gray or black).
    public func adopting(_ c: RGBA) -> HSBA {
        var n = HSBA(c)
        if n.s < 0.0001 || n.b < 0.0001 { n.h = h }
        if n.b < 0.0001 { n.s = s }
        return n
    }
}

/// Transparency checkerboard drawn behind colors and thumbnails.
public struct Checkerboard: View {
    var cell: CGFloat = 4
    public init(cell: CGFloat = 4) { self.cell = cell }
    public var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 1)))
            let cols = Int((size.width / cell).rounded(.up)), rows = Int((size.height / cell).rounded(.up))
            var p = Path()
            for y in 0..<rows { for x in 0..<cols where (x + y) % 2 == 1 {
                p.addRect(CGRect(x: CGFloat(x) * cell, y: CGFloat(y) * cell, width: cell, height: cell))
            } }
            ctx.fill(p, with: .color(Color(white: 0.8)))
        }
        .accessibilityHidden(true)
    }
}

/// A color swatch with a checkerboard under translucent colors and a hairline edge.
public struct ColorChip: View {
    var color: RGBA
    var radius: CGFloat = Theme.radiusSmall
    /// How the color's numbers are shown (see `InterfaceColors`); sRGB for the shared swatches.
    var colors: InterfaceColors = .sRGB
    public init(_ color: RGBA, radius: CGFloat = Theme.radiusSmall) {
        self.color = color; self.radius = radius
    }
    init(_ color: RGBA, radius: CGFloat = Theme.radiusSmall, colors: InterfaceColors) {
        self.color = color; self.radius = radius; self.colors = colors
    }
    public var body: some View {
        ZStack {
            if color.a < 1 { Checkerboard() }
            Rectangle().fill(colors.preview(color))
        }
        .clipShape(RoundedRectangle(cornerRadius: radius))
        .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(Theme.lineStrong, lineWidth: 1))
    }
}

extension EnvironmentValues {
    /// How the color wells and pickers below show their values: as the canvas of the document the values belong
    /// to shows them. Hosts set it from `DocumentProfileFacts.interface` (paint colors) or its `stored` form
    /// (colors kept in the document); chrome colors such as the grid color keep the sRGB default.
    @Entry var documentColors: InterfaceColors = .sRGB
}

/// Readable name for a color, used as an accessibility value.
func colorDescription(_ c: RGBA) -> String {
    let v = c.bytes
    return "Red \(v.r), green \(v.g), blue \(v.b)" + (c.a < 1 ? ", opacity \(Int((c.a * 100).rounded())) percent" : "")
}
