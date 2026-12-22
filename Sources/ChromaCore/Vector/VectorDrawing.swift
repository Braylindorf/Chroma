import CoreGraphics

/// Prepared vector geometry in document coordinates. The tools and canvas rasterize it
/// using the same drawing commands, at the resolution and bounds each needs.
package struct VectorDrawing {
    package let bounds: CGRect
    let draw: (CGContext) -> Void

    package static func prepare(_ content: LayerContent, colorSpace: CGColorSpace, previewScale: CGFloat = 1) -> Self? {
        switch content {
        case .text(let text, _): TextRenderer.drawing(text, colorSpace: colorSpace)
        case .shape(let shape, _): ShapeRenderer.drawing(shape, colorSpace: colorSpace, previewScale: previewScale)
        default: nil
        }
    }

    /// The pixels the drawing covers with `padding` around them, or nil when they can't be a raster.
    func rasterBounds(padding: Int) -> IntRect? {
        let side = CGFloat(TextRenderer.maxSide), reach = CGFloat(Int32.max)
        // Converting coordinates outside the integer range traps, so they are checked first.
        guard bounds.width <= side, bounds.height <= side, abs(bounds.minX) <= reach, abs(bounds.minY) <= reach else { return nil }
        let r = IntRect(enclosing: bounds).insetBy(dx: -padding, dy: -padding)
        guard r.width > 0, r.height > 0, r.width <= TextRenderer.maxSide, r.height <= TextRenderer.maxSide else { return nil }
        return r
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

    /// Named RGB paints use the working profile's extended range for Quartz drawing.
    /// If the profile cannot be extended, an extended RGB context carries the component
    /// values as authored because both the drawing colors and destination use that context.
    static func float32DrawingSpace(_ space: CGColorSpace) -> CGColorSpace {
        if CGColorSpaceUsesExtendedRange(space) { return space }
        return CGColorSpaceCreateExtended(space) ?? CGColorSpace(name: CGColorSpace.extendedSRGB) ?? space
    }

    /// Draws half-float bands and packs each into tiles of `format`, so a large drawing never needs all its pixels at once.
    /// Quartz places an edge less exactly the longer it runs through a drawing, so bands differ from a single drawing along
    /// long edges, where they are closer to the geometry.
    func rasterizing(in rect: IntRect, colorSpace: CGColorSpace, format: PixelFormat) -> RasterContent? {
        var raster = RasterContent(format: format, at: rect.origin)
        for band in Self.bands(of: rect, bytesPerPixel: PixelBuffer.bytesPerPixel) {
            guard let pixels = pixels(in: band, colorSpace: colorSpace) else { return nil }
            raster.write(pixels, atDocument: band.origin)
        }
        raster.surface.prune()
        return raster
    }

    /// Bands of about 16 MB, in whole rows of tiles where a row of tiles fits.
    static func bands(of rect: IntRect, bytesPerPixel: Int) -> [IntRect] {
        let rowBudget = max(1, (16 << 20) / (rect.width * bytesPerPixel))
        let step = rowBudget >= Tile.size ? (rowBudget / Tile.size) * Tile.size : rowBudget
        return stride(from: rect.minY, to: rect.maxY, by: step).map {
            IntRect(x: rect.x, y: $0, width: rect.width, height: min(step, rect.maxY - $0))
        }
    }

    /// Draws into associated Float32 and copies the borrowed rows straight into native tiles.
    func rasterizingFloat32(in rect: IntRect, colorSpace: CGColorSpace) -> RasterContent? {
        var raster = RasterContent(format: .rgba32f, at: rect.origin)
        for band in Self.bands(of: rect, bytesPerPixel: MemoryLayout<SIMD4<Float>>.stride) {
            guard let pixels = Self.drawFloatBand(band, colorSpace: colorSpace, draw) else { return nil }
            pixels.withUnsafeBufferPointer { raster.writeFloatPixels($0, stride: rect.width, in: band) }
        }
        raster.surface.prune()
        return raster
    }

    static func drawFloatBand(_ rect: IntRect, colorSpace: CGColorSpace, _ draw: (CGContext) -> Void) -> [SIMD4<Float>]? {
        var pixels = [SIMD4<Float>](repeating: .zero, count: rect.area)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            let info = CGBitmapInfo.floatComponents.union(.byteOrder32Little)
                .union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
            guard let context = CGContext(data: bytes.baseAddress, width: rect.width, height: rect.height,
                                          bitsPerComponent: 32, bytesPerRow: rect.width * 16,
                                          space: colorSpace, bitmapInfo: info.rawValue) else { return false }
            context.translateBy(x: 0, y: Double(rect.height))
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: -Double(rect.x), y: -Double(rect.y))
            draw(context)
            return true
        }
        return drawn ? pixels : nil
    }
}
