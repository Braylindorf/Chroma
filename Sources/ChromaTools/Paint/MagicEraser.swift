import ChromaCore

enum MagicEraser {
    static func erase(from seed: IntPoint, destination: PaintDestination,
                      merged: (@Sendable () throws -> any CompositeBandSource)?,
                      exactComposite: RasterContent?,
                      options: PaintOptions, layer: inout Layer, cancellation: RetouchCancellation) -> IntRect? {
        let opacity = Float(clamp(options.magicEraserOpacity, 0, 1))
        guard opacity > 0, !cancellation.isCancelled else { return nil }
        let area = destination.selectionBounds
        let matcher = ColorMatch(tolerance: Float(clamp(options.magicEraserTolerance, 0, 255)) / 255,
                                 antialias: options.magicEraserAntiAlias)
        var weights = GrayBuffer(size: area.size)
        let localSeed = seed - area.origin
        func fill(_ weights: UnsafeMutableBufferPointer<UInt8>, rows: Range<Int>, distance: (Int, Int) -> Float) {
            for y in rows {
                guard !cancellation.isCancelled else { return }
                var i = (y - area.y) * area.width
                for x in area.minX..<area.maxX {
                    defer { i += 1 }
                    guard (destination.selection?[x, y] ?? 255) > 0 else { continue }
                    // Contiguous fill reserves 255 for an exact in-tolerance match.
                    let weight = matcher.weight(distance: distance(x, y))
                    weights[i] = weight == 1 ? 255 : UInt8(weight * 254)
                }
            }
        }

        if let merged {
            do {
                let source = try merged()
                guard source.size == destination.bounds.size else { return nil }
                var reference = SIMD4<Float>.zero
                try source.withBand(containing: seed.y) { reference = $0.pixel(x: seed.x, y: seed.y) }
                try weights.data.withUnsafeMutableBufferPointer { weights in
                    try source.visitPaintBands(in: area) { band, rows in
                        guard !cancellation.isCancelled else { throw CancellationError() }
                        fill(weights, rows: rows) { ColorMatch.distance(band.pixel(x: $0, y: $1), reference) }
                    }
                }
            } catch { return nil }
        } else {
            let image = exactComposite.map(PaintImage.raster) ?? destination.original
            let distance = image.matchingDistance(from: seed)
            if options.magicEraserContiguous && !destination.isMask {
                // Probe only the connected region and its fringe on the tiled source.
                weights.data.withUnsafeMutableBufferPointer { weights in
                    ConnectedPaintRegion.visit(from: localSeed, in: IntRect(size: area.size),
                                               shouldContinue: { !cancellation.isCancelled }) { x, y in
                        let i = y * area.width + x
                        guard weights[i] == 0 else { return false }
                        let p = IntPoint(x: x + area.x, y: y + area.y)
                        let weight = (destination.selection?[p.x, p.y] ?? 255) > 0
                            ? matcher.weight(distance: distance(p.x, p.y)) : 0
                        weights[i] = weight == 1 ? 255 : max(1, UInt8(weight * 254))
                        return weight == 1
                    }
                    for i in weights.indices where weights[i] == 1 { weights[i] = 0 }
                }
                return apply(weights, to: &layer, area: area, destination: destination, opacity: opacity,
                             cancellation: cancellation)
            }
            weights.data.withUnsafeMutableBufferPointer {
                fill($0, rows: area.minY..<area.maxY, distance: distance)
            }
        }

        if options.magicEraserContiguous, !cancellation.isCancelled {
            weights = connectedWeights(weights, from: localSeed, cancellation: cancellation)
        }
        return apply(weights, to: &layer, area: area, destination: destination, opacity: opacity,
                     cancellation: cancellation)
    }

    private static func connectedWeights(_ weights: GrayBuffer, from seed: IntPoint,
                                         cancellation: RetouchCancellation) -> GrayBuffer {
        var connected = GrayBuffer(size: weights.size)
        weights.data.withUnsafeBufferPointer { eligibility in
            connected.data.withUnsafeMutableBufferPointer { output in
                ConnectedPaintRegion.visit(from: seed, in: weights.bounds,
                                           shouldContinue: { !cancellation.isCancelled }) { x, y in
                    let i = y * weights.width + x
                    guard output[i] == 0 else { return false }
                    output[i] = eligibility[i]
                    return eligibility[i] == 255
                }
            }
        }
        return connected
    }

    private static func apply(_ weights: GrayBuffer, to layer: inout Layer, area: IntRect,
                              destination: PaintDestination, opacity: Float, cancellation: RetouchCancellation) -> IntRect? {
        guard !cancellation.isCancelled, let bounds = weights.nonZeroBounds() else { return nil }
        let mask = destination.isMask
        let region = bounds.offset(by: area.origin)
        if destination.original.usesExact16Storage {
            if mask {
                return destination.render(into: &layer, in: region, mode: .normal, opacity: opacity) { x, y in
                    SIMD4(0, 0, 0, weights.value(x - area.x, y - area.y))
                }
            }
            return layer.withPixels { raster in
                let revision = raster.surface.storageRevision
                raster.editExact16(in: region, allocatedOnly: true) { point, original in
                    guard !cancellation.isCancelled else { return original }
                    let match = weights.value(point.x - area.x, point.y - area.y)
                    let selection = destination.selection?.value(point.x, point.y) ?? 1
                    return Exact16.reducingAlpha(original, by: match * opacity * selection)
                }
                return !cancellation.isCancelled && raster.surface.storageRevision != revision ? region : nil
            } ?? nil
        }
        return destination.retouch(&layer, region: region, cancellation: cancellation) { x, y, pixel, k in
            let remaining = 1 - weights.value(x - area.x, y - area.y) * opacity * k
            if mask { return SIMD4(pixel.x * remaining, pixel.y * remaining, pixel.z * remaining, 1) }
            return pixel * remaining
        }
    }
}
