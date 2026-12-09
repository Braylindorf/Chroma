import ChromaCore

/// Edit menu operations on the active layer mask's native coverage plane.
package enum MaskPixelOps {
    private enum EditError: Error, CustomStringConvertible {
        case areaTooLarge

        var description: String { "Move the layer mask closer to the canvas before painting." }
    }

    package static func unavailableReason(in document: Document, layer: Layer?, selection: Selection?) -> String? {
        guard layer?.mask != nil else { return "Select a layer mask first." }
        return PaintDestination.unavailableReason(in: document, layer: layer, isMask: true,
                                                   paintBounds: PixelOps.selectionArea(selection, canvas: document.size),
                                                   allowsExact16: true)
    }

    package static func fill(_ mask: inout LayerMask, canvas: IntSize, selection: Selection?, color: RGBA,
                     opacity: Float, blendMode: BlendMode) throws -> Bool {
        let source = color.premultiplied
        guard source.w > 0 else { return false }
        return try fill(&mask, canvas: canvas, selection: selection, opacity: opacity, blendMode: blendMode) { _, _ in source }
    }

    package static func fill(_ mask: inout LayerMask, canvas: IntSize, selection: Selection?, pattern: Pattern,
                     origin: IntPoint, scale: Double = 100, opacity: Float, blendMode: BlendMode) throws -> Bool {
        guard !pattern.isEmpty, opacity > 0 else { return false }
        let scaled = ScaledPattern(pattern: pattern, percent: scale, origin: origin, format: .rgba16u)
        return try fill(&mask, canvas: canvas, selection: selection, opacity: opacity, blendMode: blendMode) { x, y in
            scaled?.pixel(x, y) ?? pattern.exactPremultipliedPixel(atX: x - origin.x, y: y - origin.y)
        }
    }

    package static func clear(_ mask: inout LayerMask, canvas: IntSize, selection: Selection?) throws -> Bool {
        try fill(&mask, canvas: canvas, selection: selection, color: .black, opacity: 1, blendMode: .normal)
    }

    package static func stroke(_ mask: inout LayerMask, canvas: IntSize, selection: Selection,
                       width: Int, color: RGBA, location: StrokeLocation,
                       opacity: Float, blendMode: BlendMode) throws -> Bool {
        let opacity = clamp(opacity, 0, 1)
        let source = color.premultiplied
        guard opacity > 0, source.w > 0 else { return false }
        var changed = false
        try PixelOps.withStrokeCoverage(canvas: canvas, selection: selection, width: width, location: location) { area, coverage in
            changed = try paint(&mask, in: area, opacity: opacity, blendMode: blendMode, coverage: coverage) { _, _ in source }
        }
        return changed
    }

    private static func fill(_ mask: inout LayerMask, canvas: IntSize, selection: Selection?, opacity: Float,
                             blendMode: BlendMode, source: (Int, Int) -> SIMD4<Float>) throws -> Bool {
        let opacity = clamp(opacity, 0, 1)
        guard opacity > 0 else { return false }
        let area = PixelOps.selectionArea(selection, canvas: canvas)
        return try paint(&mask, in: area, opacity: opacity, blendMode: blendMode,
                         coverage: { selection?.coverage($0, $1) ?? 1 }, source: source)
    }

    private static func paint(_ mask: inout LayerMask, in area: IntRect, opacity: Float, blendMode: BlendMode,
                              coverage: (Int, Int) -> Float, source: (Int, Int) -> SIMD4<Float>) throws -> Bool {
        guard !area.isEmpty else { return false }
        guard mask.canContainPaintArea(area) else { throw EditError.areaTooLarge }
        var edited = mask
        _ = edited.containPaintArea(area, canvas: area)
        let origin = edited.origin
        let stride = edited.size.width
        let dissolve = blendMode == .dissolve

        func paint<Code: Equatable>(_ pixels: UnsafeMutableBufferPointer<Code>, decode: (Code) -> Float,
                                    encode: (SIMD4<Float>) -> Code) -> Bool {
            var changed = false
            for y in area.minY..<area.maxY {
                var index = (y - origin.y) * stride + area.x - origin.x
                for x in area.minX..<area.maxX {
                    defer { index += 1 }
                    let weight = opacity * coverage(x, y)
                    guard weight > 0 else { continue }
                    let src = grayPaint(source(x, y))
                    guard src.w > 0 else { continue }
                    let value = decode(pixels[index])
                    let dst = SIMD4(value, value, value, 1)
                    let result = encode(paintComposite(src, over: dst, mode: blendMode, opacity: weight,
                                                       preserveTransparency: false, noise: dissolve ? paintNoise(x, y) : 0))
                    guard result != pixels[index] else { continue }
                    pixels[index] = result
                    changed = true
                }
            }
            return changed
        }

        let changed: Bool
        if edited.is16Bit {
            changed = edited.wordBuffer?.data.withUnsafeMutableBufferPointer { pixels in
                paint(pixels, decode: { Float($0) / 65535 }, encode: { Exact16.quantize(RGBA(premultiplied: $0).luma) })
            } ?? false
        } else {
            changed = edited.buffer.data.withUnsafeMutableBufferPointer { pixels in
                paint(pixels, decode: { Float($0) / 255 }, encode: maskValue)
            }
        }
        guard changed else { return false }
        edited.touch()
        mask = edited
        return true
    }
}
