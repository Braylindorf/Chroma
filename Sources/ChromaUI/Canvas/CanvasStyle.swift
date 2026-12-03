// Colors and sizes for canvas chrome drawn with CoreGraphics (overlay, rulers, cursors). Overlay lines sit on
// arbitrary image content, so they use a light line inside a dark halo (or the reverse) instead of theme grays;
// everything that sits on chrome uses Theme tokens.
import AppKit
import ChromaCore
import ChromaRender
import SwiftUI

@MainActor
enum CanvasStyle {
    // MARK: Overlay (on top of image pixels)
    /// Inner stroke of overlay lines.
    static let lineLight = NSColor.white
    /// Halo around overlay lines so they read on light pixels.
    static let lineHalo = NSColor.black.withAlphaComponent(0.55)
    /// Dashes over a light base line (marching-ants style).
    static let dash = NSColor.black
    static let shield = NSColor.black.withAlphaComponent(0.45)
    static let labelFill = NSColor.black.withAlphaComponent(0.78)
    static let labelText = NSColor.white
    static var accent: NSColor { NSColor(Theme.accent) }
    static func selectionBrushTint(subtracting: Bool) -> NSColor {
        NSColor(subtracting ? Theme.danger : Theme.accent).withAlphaComponent(0.32)
    }
    /// Covers what a selection preview leaves out: the system red at half strength.
    nonisolated static let unselectedTint = RGBA(r: 1, g: 0.23, b: 0.19, a: 0.5)
    /// Guides: a cyan hue, distinct from the UI accent so it isn't mistaken for selection.
    static let guide = NSColor.systemTeal
    /// Smart guides and their distance labels: magenta, distinct from guides (cyan) and the
    /// selection/accent blue. The line is 3.2:1 on white and 6.5:1 on black (plus a dark halo); label text 7.7:1.
    static let smartGuide = NSColor(srgbRed: 1, green: 0.16, blue: 0.82, alpha: 1)
    static let smartGuideHalo = NSColor.black.withAlphaComponent(0.35)
    static let smartGuideLabelFill = NSColor(srgbRed: 0.62, green: 0, blue: 0.47, alpha: 1)
    /// User slices: blue for the outline and the number badge (white text, 4.6:1).
    static let slice = NSColor(srgbRed: 0, green: 0.47, blue: 0.86, alpha: 1)
    static let sliceHalo = NSColor.black.withAlphaComponent(0.35)
    /// Color Sampler marks: radius of the target ring and the gap before its number (points).
    static let samplerRadius: CGFloat = 5
    static let samplerArm: CGFloat = 9
    static let samplerFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
    /// Half-length of the end ticks on a distance measurement (points).
    static let measureTick: CGFloat = 4
    /// The document's edge on the pasteboard.
    static var documentEdge: NSColor { NSColor(Theme.lineStrong) }

    static let lineWidth: CGFloat = 1
    static let haloWidth: CGFloat = 3
    static let dashPattern: [CGFloat] = [4, 4]
    static let handleSize: CGFloat = 7
    static var transformStyle: CanvasTransformStyle {
        CanvasTransformStyle(lineWidth: lineWidth, haloWidth: haloWidth, handleSize: handleSize, crosshairSize: crosshairSize,
                             light: .white, halo: RGBA(white: 0, a: Float(lineHalo.alphaComponent)), border: .black)
    }

    static let crosshairSize: CGFloat = 12
    static let endDotRadius: CGFloat = 3
    static let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    /// A brush outline smaller than this (points) is shown as a crosshair instead.
    static let minBrushOutline: CGFloat = 6
    /// How close (points) the pointer must be to grab a guide.
    static let guideHitSlop: CGFloat = 3

    // MARK: Rulers (chrome)
    static let rulerThickness: CGFloat = 16
    static var rulerBackground: NSColor { NSColor(Theme.surface) }
    static var rulerTick: NSColor { NSColor(Theme.muted) }
    static var rulerEdge: NSColor { NSColor(Theme.line) }
    static var rulerPointer: NSColor { NSColor(Theme.accent) }
    static let rulerFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)

    /// Resolves a theme color for an appearance (Metal clear colors need concrete values).
    static func resolved(_ color: Color, in appearance: NSAppearance) -> (r: Double, g: Double, b: Double) {
        var out = (r: 0.16, g: 0.16, b: 0.16)
        appearance.performAsCurrentDrawingAppearance {
            if let c = NSColor(color).usingColorSpace(.sRGB) {
                out = (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
            }
        }
        return out
    }
}

/// Aurora's ease-out curve, cubic-bezier(0.2, 0, 0, 1), evaluated for scripted animations.
enum AuroraEase {
    static func value(at t: Double) -> Double {
        let t = min(max(t, 0), 1)
        // Solve x(u) = t for the curve with P1 = (0.2, 0), P2 = (0, 1), then return y(u).
        func x(_ u: Double) -> Double { 3 * (1 - u) * (1 - u) * u * 0.2 + u * u * u }
        func y(_ u: Double) -> Double { 3 * (1 - u) * u * u + u * u * u }
        var lo = 0.0, hi = 1.0, u = t
        for _ in 0..<24 {
            u = (lo + hi) / 2
            if x(u) < t { lo = u } else { hi = u }
        }
        return y(u)
    }
}
