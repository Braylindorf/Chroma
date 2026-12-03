// The Type tool's default size, relative to the canvas.
import ChromaCore
import Foundation

/// How big new type is when the user hasn't chosen a size.
///
/// A fixed default can't suit every canvas: 48 px reads well on a 1080p graphic but is a speck on a
/// 6016 × 4016 photo viewed to fit the window. Type is measured in points at the document's
/// resolution, which doesn't help either: most photos carry an arbitrary 72, 240 or 300 ppi.
///
/// So the automatic size is about 1/24 of the canvas's shorter side, rounded to the nearest size on a
/// standard type scale. That gives 48 px on a 1920 × 1080 canvas (the old default), 180 px on a 24 MP
/// photo, and the same apparent size on screen whenever the image is fitted to the window.
/// Choosing a size in the options bar fixes it; the Auto checkbox returns to the automatic size.
public enum TypeSizing {
    /// Fraction of the shorter canvas side used for the automatic size.
    public static let canvasFraction = 1.0 / 24
    /// Standard type sizes the automatic size rounds to (the size menu's, extended for large canvases).
    public static let scale: [Double] = [6, 8, 9, 10, 11, 12, 14, 18, 24, 30, 36, 48, 60, 72, 96, 120, 144, 180,
                                         240, 300, 360, 480, 600, 720, 960, 1200]

    /// The automatic type size in document pixels for a canvas of `size`.
    public static func automaticSize(for size: IntSize) -> Double {
        let short = Double(max(1, min(size.width, size.height)))
        let ideal = short * canvasFraction
        // Nearest in ratio (log space), so 167 rounds to 180 rather than 144.
        return scale.min { abs(log($0 / ideal)) < abs(log($1 / ideal)) } ?? ideal
    }

    /// The size new text gets with `options` on a canvas of `size`.
    public static func newTextSize(_ options: VectorOptions, canvas size: IntSize) -> Double {
        options.autoFontSize ? automaticSize(for: size) : options.fontSize
    }

    /// Points for a size in document pixels at `resolution` ppi (1 pt = 1/72 inch).
    public static func points(fromPixels px: Double, resolution: Double) -> Double {
        px * 72 / max(resolution, 1)
    }
}
