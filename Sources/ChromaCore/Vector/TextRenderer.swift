// CONTRACT. CoreText rasterization of text layers.
import CoreGraphics
import CoreText
import Foundation

public enum TextRenderer {
    /// Largest raster side we'll allocate for one text layer.
    static let maxSide = 32_768
    /// Transparent margin around the glyph ink so antialiased edges never clip.
    static let pad = 2

    /// Renders text into a raster positioned in document space (offset = top-left of the drawn bounds).
    /// Empty or invisible text yields an empty raster.
    public static func render(_ text: TextContent, colorSpace: CGColorSpace) -> RasterContent {
        render(text, colorSpace: colorSpace, format: .rgba16f)
    }

    /// Rasterizes into the destination document's tile format.
    public static func render(_ text: TextContent, colorSpace: CGColorSpace, format: PixelFormat) -> RasterContent {
        render(text, colorSpace: colorSpace, format: format, retaining: nil)
    }

    package static func render(_ text: TextContent, colorSpace: CGColorSpace, format: PixelFormat,
                               retaining baseline: RasterContent?) -> RasterContent {
        checkedRender(text, colorSpace: colorSpace, format: format, retaining: baseline)
            ?? RasterContent(format: format)
    }

    /// Invisible text is valid. Failure to rasterize visible glyphs must refuse a transform.
    package static func checkedRender(_ text: TextContent, colorSpace: CGColorSpace, format: PixelFormat,
                                      retaining baseline: RasterContent? = nil) -> RasterContent? {
        let space = format == .rgba32f ? VectorDrawing.float32DrawingSpace(colorSpace) : colorSpace
        guard let drawing = drawing(text, colorSpace: space) else { return RasterContent(format: format) }
        guard let r = drawing.rasterBounds(padding: pad) else { return nil }
        if format == .rgba16u {
            return Exact16VectorRasterizer.render(in: r, colorSpace: colorSpace, retaining: baseline, drawing.draw)
                ?? baseline
        }
        if format == .rgba32f {
            return drawing.rasterizingFloat32(in: r, colorSpace: space)
        }
        return drawing.rasterizing(in: r, colorSpace: space, format: format)
    }

    static func drawing(_ text: TextContent, colorSpace: CGColorSpace) -> VectorDrawing? {
        guard text.hasVisibleCharacterColor else { return nil }
        let layout = TextLayout(text)
        guard let ink = layout.inkBounds else { return nil }
        let docRect = ink.applying(layout.localToDocument)
        guard docRect.minX.isFinite, docRect.minY.isFinite, docRect.maxX.isFinite, docRect.maxY.isFinite else { return nil }
        let colors = layout.mixedColors(in: colorSpace)
        return VectorDrawing(bounds: docRect) { ctx in
            configure(ctx, antialiased: text.antialiased)
            ctx.concatenate(layout.localToDocument)
            ctx.setFillColor(text.color.cgColor(in: colorSpace))
            layout.draw(in: ctx, runColors: colors)
        }
    }

    /// Layout bounds of the text frame in document coordinates (before `transform`).
    public static func bounds(of text: TextContent) -> CGRect {
        CGRect(origin: text.origin, size: TextLayout(text).size)
    }

    /// The text frame as a document-space outline with `transform` applied (for overlays and hit tests).
    public static func framePath(of text: TextContent) -> CGPath {
        let layout = TextLayout(text)
        var t = layout.localToDocument
        return CGPath(rect: layout.frame, transform: &t)
    }

    /// Character index nearest a document point (for caret placement), or nil if outside.
    /// The index is a UTF-16 offset into `text.string`. `tolerance` widens the frame (document px).
    public static func characterIndex(in text: TextContent, at point: CGPoint) -> Int? {
        characterIndex(in: text, at: point, tolerance: 0)
    }

    public static func characterIndex(in text: TextContent, at point: CGPoint, tolerance: CGFloat) -> Int? {
        let layout = TextLayout(text)
        let local = point.applying(layout.localToDocument.inverted())
        // Point text with no content still has a caret-height frame; give it a minimum width.
        var frame = layout.frame
        if frame.width < 1 { frame.size.width = 1 }
        guard frame.insetBy(dx: -tolerance, dy: -tolerance).contains(local) else { return nil }
        return layout.index(atLocal: local)
    }

    static func configure(_ ctx: CGContext, antialiased: Bool) {
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(antialiased)
        // Font smoothing needs an opaque background; layers are transparent.
        ctx.setAllowsFontSmoothing(false)
        ctx.setShouldSmoothFonts(false)
        // Exact (unquantized) glyph positions so the inline editor's caret lines up with the pixels.
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)
        ctx.setAllowsFontSubpixelQuantization(false)
        ctx.setShouldSubpixelQuantizeFonts(false)
    }
}
