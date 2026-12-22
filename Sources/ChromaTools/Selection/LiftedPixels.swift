import ChromaCore
import CoreGraphics

/// The floating coverage and remaining raster are prepared once per gesture. Subsequent
/// previews are made from that same baseline, so rounding and alpha changes don't accumulate.
struct LiftedPixels: Sendable {
    let layerID: LayerID
    let sourceRect: IntRect
    let selection: Selection
    let floating: RasterContent
    let remainder: RasterContent
    private let exactBaseline: RasterContent?

    init?(layer: Layer, selection: Selection, format: PixelFormat) {
        guard layer.kind == .pixels, !layer.locks.contains(.pixels), !layer.locks.contains(.transparency),
              let raster = layer.raster, let bounds = selection.bounds else { return nil }
        if raster.surface.format == .rgba16u {
            guard let content = raster.planeBounds(), content.intersects(bounds) else { return nil }
            (floating, remainder) = Self.liftExactPreview(raster, in: content.intersection(bounds), selection: selection)
            exactBaseline = raster
            sourceRect = bounds
            self.selection = selection
            layerID = layer.id
            return
        }
        guard format != .rgba16u, let content = raster.contentBounds() else { return nil }
        let rect = bounds.intersection(content)
        guard !rect.isEmpty else { return nil }
        var floating = RasterContent(format: format, at: rect.origin), remainder = raster
        remainder.surface = raster.surface.converted(to: format)
        for tile in raster.surface.tiles.keys {
            let block = TiledSurface.tileRect(tile).offset(by: raster.offset).intersection(rect)
            guard !block.isEmpty else { continue }
            if format == .rgba32f {
                Self.liftFloatBlock(block, selection: selection, floating: &floating, remainder: &remainder)
                continue
            }
            var ground = raster.read(documentRect: block)
            var picked = PixelBuffer(size: block.size)
            ground.data.withUnsafeMutableBufferPointer { ground in
                picked.data.withUnsafeMutableBufferPointer { picked in
                    selection.mask.data.withUnsafeBufferPointer { mask in
                        for y in 0..<block.height {
                            for x in 0..<block.width {
                                let coverage = Float(mask[(y + block.y) * selection.size.width + x + block.x]) / 255
                                guard coverage > 0 else { continue }
                                let index = (y * block.width + x) * 4
                                for channel in index..<(index + 4) {
                                    let value = Float(ground[channel])
                                    picked[channel] = Float16(value * coverage)
                                    ground[channel] = Float16(value * (1 - coverage))
                                }
                            }
                        }
                    }
                }
            }
            if !picked.isFullyTransparent {
                floating.write(picked, atDocument: block.origin)
                remainder.write(ground, atDocument: block.origin)
            }
        }
        guard !floating.surface.isEmpty else { return nil }
        remainder.surface.prune()
        self.layerID = layer.id
        self.sourceRect = bounds
        self.selection = selection
        self.floating = floating
        self.remainder = remainder
        exactBaseline = nil
    }

    func apply(to doc: inout Document, quad: [CGPoint], mapping: ImageMapping, interpolation: Interpolation) {
        if let exactBaseline {
            let moved = exactBaseline.transformingExact16(selection, mapping: mapping, interpolation: interpolation)
            doc.updateLayer(layerID) { $0.withPixels { $0 = moved } }
            mapSelection(in: &doc, mapping: mapping, interpolation: interpolation)
            return
        }
        place(ImageOps.transform(floating, sourceRect: sourceRect, to: quad, interpolation: interpolation), in: &doc)
        mapSelection(in: &doc, mapping: mapping, interpolation: interpolation)
    }

    func bend(in doc: inout Document, by surface: WarpSurface, interpolation: Interpolation) {
        if let exactBaseline {
            let moved = exactBaseline.bendingExact16(selection, by: surface, interpolation: interpolation)
            doc.updateLayer(layerID) { $0.withPixels { $0 = moved } }
        } else if let moved = WarpResampler.raster(floating, source: sourceRect, surface: surface, interpolation: interpolation,
                                                   format: floating.surface.format) {
            place(moved, in: &doc)
        }
        doc.selection = WarpResampler.selection(selection, in: sourceRect, canvas: doc.bounds, surface: surface,
                                                interpolation: interpolation)
    }

    /// Puts the moved pixels over the ones that stayed.
    private func place(_ moved: RasterContent, in doc: inout Document) {
        doc.updateLayer(layerID) { layer in
            layer.withPixels { raster in
                raster = remainder
                for (coord, tile) in moved.surface.tiles {
                    let rect = TiledSurface.tileRect(coord).offset(by: moved.offset)
                    if raster.surface.format == .rgba32f {
                        var ground = raster.readFloatPixels(in: rect)
                        tile.withUnsafeBytes { bytes in
                            let source = bytes.bindMemory(to: SIMD4<Float>.self)
                            ground.withUnsafeMutableBufferPointer { dest in
                                for index in source.indices where source[index].w > 0 {
                                    let pixel = source[index]
                                    dest[index] = pixel + dest[index] * (1 - pixel.w)
                                }
                            }
                        }
                        raster.writeFloatPixels(ground, in: rect, selection: nil)
                    } else {
                        let pixels = PixelBuffer(width: Tile.size, height: Tile.size, data: tile.pixels)
                        raster.modify(documentRect: rect) { $0.composite(pixels, at: .zero) }
                    }
                }
            }
        }
    }

    private func mapSelection(in doc: inout Document, mapping: ImageMapping, interpolation: Interpolation) {
        if let delta = mapping.integerTranslation {
            doc.selection = selection.translated(by: delta, canvas: doc.size)
            return
        }
        let mask = selection.mask.coverage(in: sourceRect)
        let result = Selection(mask: ImageResampler.gray(mask, origin: sourceRect.origin, output: doc.bounds,
                                                         mapping: mapping, interpolation: interpolation))
        doc.selection = result.isEmpty ? nil : result
    }

    private static func liftExactPreview(_ raster: RasterContent, in rect: IntRect, selection: Selection)
    -> (RasterContent, RasterContent) {
        var floating = RasterContent(format: .rgba32f, at: rect.origin)
        var remainder = raster
        for coord in raster.surface.tiles.keys {
            let area = TiledSurface.tileRect(coord).offset(by: raster.offset).intersection(rect)
            guard !area.isEmpty else { continue }
            var pixels = raster.readFloatPixels(in: area)
            pixels.withUnsafeMutableBufferPointer { samples in
                for y in 0..<area.height {
                    for x in 0..<area.width {
                        samples[y * area.width + x] *= selection.coverage(x + area.x, y + area.y)
                    }
                }
            }
            floating.writeFloatPixels(pixels, in: area, selection: nil)
        }
        remainder.editExact16(in: rect, allocatedOnly: true) { point, sample in
            let coverage = selection.coverage(point.x, point.y)
            let alpha = RasterContent.retainedCoverage(alpha: Float(sample.w) / 65535, selection: coverage)
            return SIMD4(sample.x, sample.y, sample.z, Exact16.quantize(alpha))
        }
        return (floating, remainder)
    }

    private static func liftFloatBlock(_ block: IntRect, selection: Selection,
                                       floating: inout RasterContent, remainder: inout RasterContent) {
        var ground = remainder.readFloatPixels(in: block)
        var picked = [SIMD4<Float>](repeating: .zero, count: block.area)
        var hasCoverage = false
        ground.withUnsafeMutableBufferPointer { ground in
            picked.withUnsafeMutableBufferPointer { picked in
                selection.mask.data.withUnsafeBufferPointer { mask in
                    for y in 0..<block.height {
                        for x in 0..<block.width {
                            let coverage = Float(mask[(y + block.y) * selection.size.width + x + block.x]) / 255
                            guard coverage > 0 else { continue }
                            let index = y * block.width + x
                            let pixel = ground[index]
                            picked[index] = pixel * coverage
                            ground[index] = pixel * (1 - coverage)
                            hasCoverage = hasCoverage || picked[index].w != 0
                        }
                    }
                }
            }
        }
        if hasCoverage {
            floating.writeFloatPixels(picked, in: block, selection: nil)
            remainder.writeFloatPixels(ground, in: block, selection: nil)
        }
    }
}
