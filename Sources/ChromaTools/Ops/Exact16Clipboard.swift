import ChromaCore

public extension PixelOps {
    /// Copies the selected native pixels, weighting only coverage at a feathered edge. Without a selection,
    /// retains off-canvas samples and the source's declared plane rectangle.
    static func copyExact16(_ source: RasterContent, selection: Selection?) -> (raster: RasterContent, bounds: IntRect)? {
        guard source.surface.format == .rgba16u else { return nil }
        guard let bounds = selection == nil ? source.planeBounds() : selection?.bounds else { return nil }
        guard let selection else { return (source, bounds) }
        var result = source.clippingExact16(to: bounds)
        result.declaredExtent = bounds.offset(by: .zero - result.offset)
        result.editExact16(in: bounds, allocatedOnly: true) { point, pixel in
            let coverage = selection.mask[point.x, point.y]
            return coverage == 0 ? .zero : weightingAlpha(pixel, by: coverage)
        }
        return (result, bounds)
    }

    /// Clears whole selected pixels and removes proportional coverage at a feathered edge.
    static func cutExact16(_ source: inout RasterContent, selection: Selection?) {
        guard source.surface.format == .rgba16u else { return }
        guard let selection else {
            source.surface = TiledSurface(format: .rgba16u)
            return
        }
        guard let bounds = selection.bounds else { return }
        source.editExact16(in: bounds, allocatedOnly: true) { point, pixel in
            let coverage = selection.mask[point.x, point.y]
            return coverage == 255 ? .zero : weightingAlpha(pixel, by: 255 - coverage)
        }
    }

    private static func weightingAlpha(_ pixel: SIMD4<UInt16>, by coverage: UInt8) -> SIMD4<UInt16> {
        var result = pixel
        result.w = UInt16((UInt32(pixel.w) * UInt32(coverage) + 127) / 255)
        return result
    }
}
