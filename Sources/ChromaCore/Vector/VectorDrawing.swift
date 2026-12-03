import CoreGraphics

/// Prepared vector geometry in document coordinates. The tools and canvas rasterize it
/// using the same drawing commands, at the resolution and bounds each needs.
package struct VectorDrawing {
    package let bounds: CGRect
    let draw: (CGContext) -> Void

    package static func prepare(_ content: LayerContent, colorSpace: CGColorSpace) -> Self? {
        switch content {
        case .text(let text, _): TextRenderer.drawing(text, colorSpace: colorSpace)
        case .shape(let shape, _): ShapeRenderer.drawing(shape, colorSpace: colorSpace)
        default: nil
        }
    }

    /// Renders a bounded region in the destination grid. The transform maps document
    /// coordinates (including any layer transform) into that grid's coordinates.
    package func pixels(in region: IntRect, colorSpace: CGColorSpace,
                        transform: CGAffineTransform = .identity) -> PixelBuffer? {
        guard !region.isEmpty else { return nil }
        var buffer = PixelBuffer(width: region.width, height: region.height)
        guard buffer.withCGContext(colorSpace: colorSpace, { context in
            context.translateBy(x: -CGFloat(region.x), y: -CGFloat(region.y))
            context.concatenate(transform)
            draw(context)
            return true
        }) == true else { return nil }
        return buffer
    }
}
