import ChromaCore
import CoreGraphics

extension PathOps {
    /// Fills path coverage on the active pixels or mask, clipped by the current pixel selection.
    @MainActor public static func fill(_ path: VectorPath, in ctx: any ToolContext, color: RGBA, opacity: Double,
                                      blendMode: BlendMode, feather: Double = 0, antiAlias: Bool = true,
                                      preserveTransparency: Bool = false) {
        ctx.finishReleasedPaint()
        let availability = PaintAvailability(in: ctx.document, target: ctx.paintTarget)
        if let reason = availability.fill(preserveTransparency: preserveTransparency) {
            ctx.showMessage(reason)
            return
        }
        guard opacity.isFinite, opacity > 0, color.a > 0, let layer = ctx.document.activeLayer else { return }
        guard let destination = PaintDestination(ctx, allowsExact16: true), !destination.selectionBounds.isEmpty else { return }
        let path = path.filledPath(in: ctx.document.bounds.cgRect)
        let color = ctx.document.constrainColor(color)
        let strength = Float(min(opacity, 1))
        let preserve = preserveTransparency || destination.preserveTransparency
        let widths = SelectionOps.featherBoxWidths(radius: feather.isFinite ? clamp(feather, 0, 1000) : 0,
                                                   canvas: ctx.document.size)
        let native = destination.original.usesExact16Storage
        let dirty: IntRect?
        if native || (!widths.isEmpty && !destination.original.hasByteChannels) {
            dirty = fillFloatPath(path, in: ctx, layer: layer, destination: destination, pigment: color.premultiplied,
                                  opacity: strength, blendMode: blendMode, widths: widths,
                                  antiAlias: antiAlias, preserveTransparency: preserve)
        } else {
            dirty = fillBytePath(path, in: ctx, destination: destination, color: color, opacity: strength,
                                 blendMode: blendMode, widths: widths, antiAlias: antiAlias, preserveTransparency: preserve)
        }
        guard let dirty else { return }
        ctx.commit("Fill Path", painting: .color(color))
        ctx.invalidate(dirty)
    }

    @MainActor private static func fillBytePath(_ path: CGPath, in ctx: any ToolContext, destination: PaintDestination,
                                               color: RGBA, opacity: Float, blendMode: BlendMode, widths: [Int],
                                               antiAlias: Bool, preserveTransparency: Bool) -> IntRect? {
        let box = path.boundingBoxOfPath.intersection(destination.bounds.cgRect)
        guard !box.isNull, !box.isEmpty else { return nil }
        let rect = IntRect(enclosing: box)
        var coverage = SelectionOps.rasterizeCoverage(path, in: rect, antiAlias: antiAlias, rule: .winding)
        var origin = rect.origin
        if !widths.isEmpty {
            guard let drawn = coverage.nonZeroBounds() else { return nil }
            let canvas = destination.bounds.size
            let padding = min(widths.reduce(0) { $0 + $1 / 2 }, max(canvas.width, canvas.height))
            let halo = drawn.insetBy(dx: -padding, dy: -padding)
            coverage = coverage.coverage(in: halo)
            for width in widths { coverage = SelectionOps.boxFilter(coverage, width: width) }
            origin = origin + halo.origin
        }
        let overlap = coverage.bounds.offset(by: origin).intersection(destination.selectionBounds)
        guard !overlap.isEmpty else { return nil }
        let local = overlap.offset(by: .zero - origin)
        if let selection = destination.selection {
            // Match Selection.combine's byte rounding at the intersection.
            for y in local.minY..<local.maxY {
                for x in local.minX..<local.maxX {
                    let i = y * coverage.width + x
                    coverage.data[i] = UInt8(Int(coverage.data[i]) * Int(selection[x + origin.x, y + origin.y]) / 255)
                }
            }
        }
        guard let bounds = coverage.nonZeroBounds(in: local) else { return nil }
        let area = bounds.offset(by: origin)
        var dirty: IntRect?
        ctx.document.updateLayer(destination.id) { layer in
            if destination.isMask {
                let pigment = color.premultiplied
                dirty = destination.render(into: &layer, in: area, mode: blendMode, opacity: opacity,
                                           maskCoverage: { coverage.value($0 - origin.x, $1 - origin.y) },
                                           maskExtent: area) { _, _ in pigment }
            } else {
                layer.withPixels { raster in
                    let revision = raster.surface.storageRevision
                    PixelOps.fill(&raster, in: area, coverage: coverage, origin: origin, color: color,
                                  opacity: opacity, blendMode: blendMode, preserveTransparency: preserveTransparency)
                    if raster.surface.storageRevision != revision { dirty = area }
                }
            }
        }
        return dirty
    }

    @MainActor private static func fillFloatPath(_ path: CGPath, in ctx: any ToolContext, layer: Layer,
                                                destination: PaintDestination, pigment: SIMD4<Float>, opacity: Float,
                                                blendMode: BlendMode, widths: [Int], antiAlias: Bool,
                                                preserveTransparency: Bool) -> IntRect? {
        let box = path.boundingBoxOfPath.insetBy(dx: -1, dy: -1)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        func draw(_ rect: IntRect) -> [SIMD4<Float>]? {
            Exact16VectorRasterizer.drawBand(rect, colorSpace: colorSpace) { context in
                context.setShouldAntialias(antiAlias)
                context.addPath(path)
                context.setFillColor(gray: 1, alpha: 1)
                context.fillPath(using: .winding)
            }
        }
        var result = layer
        var dirty: IntRect?
        if widths.isEmpty {
            // Keep the native no-feather rasterizer banded, including the default fill.
            let bounds = box.intersection(destination.selectionBounds.cgRect)
            guard !bounds.isEmpty, !bounds.isNull else { return nil }
            let area = IntRect(enclosing: bounds)
            for y in stride(from: area.minY, to: area.maxY, by: Tile.size) {
                for x in stride(from: area.minX, to: area.maxX, by: Tile.size) {
                    let band = IntRect(x: x, y: y, width: min(Tile.size, area.maxX - x), height: min(Tile.size, area.maxY - y))
                    guard let coverage = draw(band) else { return nil }
                    let changed = coverage.withUnsafeBufferPointer { mask in
                        destination.render(into: &result, in: band, mode: blendMode, opacity: opacity,
                                           preservingTransparency: preserveTransparency) { px, py in
                            pigment * mask[(py - y) * band.width + px - x].w
                        }
                    }
                    dirty = dirty.union(changed)
                }
            }
        } else {
            let box = box.intersection(destination.bounds.cgRect)
            guard !box.isEmpty, !box.isNull else { return nil }
            let outline = IntRect(enclosing: box)
            let padding = widths.reduce(0) { $0 + $1 / 2 }
            let featherBounds = outline.insetBy(dx: -padding, dy: -padding)
            let area = featherBounds.intersection(destination.selectionBounds)
            guard !area.isEmpty else { return nil }
            let halo = area.insetBy(dx: -padding, dy: -padding).intersection(featherBounds)
            let sampleBounds = outline.intersection(halo)
            guard !sampleBounds.isEmpty else { return nil }
            var coverage = [Float](repeating: 0, count: halo.area)
            for y in stride(from: sampleBounds.minY, to: sampleBounds.maxY, by: Tile.size) {
                for x in stride(from: sampleBounds.minX, to: sampleBounds.maxX, by: Tile.size) {
                    let band = IntRect(x: x, y: y, width: min(Tile.size, sampleBounds.maxX - x),
                                       height: min(Tile.size, sampleBounds.maxY - y))
                    guard let pixels = draw(band) else { return nil }
                    for row in 0..<band.height {
                        let start = (y + row - halo.y) * halo.width + x - halo.x
                        for column in 0..<band.width { coverage[start + column] = pixels[row * band.width + column].w }
                    }
                }
            }
            featherCoverage(&coverage, size: halo.size, widths: widths)
            dirty = coverage.withUnsafeBufferPointer { mask in
                destination.render(into: &result, in: area, mode: blendMode, opacity: opacity,
                                   preservingTransparency: preserveTransparency, maskExtent: area) { x, y in
                    pigment * mask[(y - halo.y) * halo.width + x - halo.x]
                }
            }
        }
        guard dirty != nil else { return nil }
        ctx.document.updateLayer(layer.id) { $0 = result }
        return dirty
    }

    /// Float passes use the same box widths and zero padding as the selection feather.
    private static func featherCoverage(_ coverage: inout [Float], size: IntSize, widths: [Int]) {
        var scratch = [Float](repeating: 0, count: coverage.count)
        func blur(_ input: [Float], into output: inout [Float], rows: Int, columns: Int,
                  rowStride: Int, columnStride: Int, width: Int) {
            let radius = width / 2
            let divisor = 1 / Double(width)
            input.withUnsafeBufferPointer { src in
                output.withUnsafeMutableBufferPointer { dst in
                    for row in 0..<rows {
                        let start = row * rowStride
                        var sum: Double = 0
                        for column in 0..<min(radius, columns) {
                            sum += Double(src[start + column * columnStride])
                        }
                        for column in 0..<columns {
                            let enter = column + radius
                            if enter < columns { sum += Double(src[start + enter * columnStride]) }
                            let leave = column - radius - 1
                            if leave >= 0 { sum -= Double(src[start + leave * columnStride]) }
                            dst[start + column * columnStride] = Float(clamp(sum * divisor, 0, 1))
                        }
                    }
                }
            }
        }
        for width in widths {
            blur(coverage, into: &scratch, rows: size.height, columns: size.width,
                 rowStride: size.width, columnStride: 1, width: width)
            blur(scratch, into: &coverage, rows: size.width, columns: size.height,
                 rowStride: 1, columnStride: size.width, width: width)
        }
    }
}
