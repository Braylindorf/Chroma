import ChromaCore
import CoreGraphics

typealias ContentAwareSampler = @Sendable (IntRect) throws -> [SIMD4<Float>]

struct ContentAwareEdit: Sendable {
    let destination: PaintDestination
    let sample: ContentAwareSampler?
    let options: ContentAwareOptions
    let mode: ColorMode

    enum Kind: Sendable {
        case fill(donorSelection: GrayBuffer?, opacity: Float = 1, blendMode: BlendMode = .normal)
        case patch(source: IntPoint, selected: Selection?)
        case move(source: ContentAwareMask, drop: IntRect)
    }

    struct Result: Sendable {
        let image: PaintImage
        let selection: Selection?
        let dirty: IntRect
    }

    func apply(_ kind: Kind, hole: ContentAwareMask, cancellation: RetouchCancellation) throws -> Result {
        guard mode != .cmyk else { throw ContentAwareError.unavailable }
        let canvas = destination.bounds
        let halo = SpotHealing.correctionStride(hole.rect) * 2
        let targetRect = hole.rect.insetBy(dx: -halo, dy: -halo).intersection(canvas)
        var dirty = hole.rect
        var output = destination.original
        var resultingSelection: Selection?
        switch kind {
        case .fill(let donorSelection, let opacity, let blendMode):
            let target = try read(targetRect)
            let fill = try synthesize(hole, target: target, shift: nil, exclude: hole,
                                      donorSelection: donorSelection, cancellation: cancellation)
            try write(fill, through: hole, into: &output, opacity: opacity, blendMode: blendMode,
                      cancellation: cancellation)
        case .patch(let shift, let selected):
            let target = try read(targetRect)
            let sourceRect = targetRect.offset(by: shift).intersection(canvas)
            guard !sourceRect.isEmpty else { throw ContentAwareError.noDonor }
            let donor: ContentAwarePixels
            if options.patchMode == .contentAware {
                donor = try synthesize(hole, target: target, shift: shift, exclude: hole,
                                       donorSelection: nil, cancellation: cancellation)
            } else {
                donor = try read(sourceRect)
                guard try hasSource(in: donor, for: hole, shift: shift, cancellation: cancellation) else {
                    throw ContentAwareError.noDonor
                }
            }
            let translation = options.patchMode == .normal ? shift : .zero
            let texture: (Int, Int) -> SIMD4<Float> = { donor[$0 + translation.x, $1 + translation.y] }
            let blend = options.patchMode == .normal
                ? ContentAwareBlend(mask: hole, backdrop: target, strength: 1, donor: texture) : nil
            let patch = try materialize(hole.rect, cancellation: cancellation) { x, y in
                let pixel = texture(x, y)
                let corrected = blend?.apply(pixel, x: x, y: y) ?? pixel
                if options.patchTransparent {
                    return corrected + destination.original.pixel(x, y) * (1 - corrected.w)
                }
                return corrected
            }
            try write(patch, through: hole, into: &output, includeClear: options.patchTransparent == false,
                      cancellation: cancellation)
            resultingSelection = selected
        case .move(let source, let drop):
            let liftRect = source.rect
            let lifted = try read(liftRect)
            guard lifted.values.contains(where: { $0.w > 0.015 }) else { throw ContentAwareError.empty }
            var pendingFill: ContentAwarePixels?
            if options.moveMode == .move {
                let base = try read(targetRect)
                let fill = try synthesize(hole, target: base, shift: nil, exclude: hole,
                                          donorSelection: nil, cancellation: cancellation)
                if output.usesExact16Storage {
                    pendingFill = fill
                } else {
                    try write(fill, through: hole, into: &output, cancellation: cancellation)
                }
            }
            let hit = drop.intersection(canvas)
            guard !hit.isEmpty else { throw ContentAwareError.empty }
            try ContentAwareMask.checkSize(hit)
            let placement = try remap(source, from: drop, into: hit, cancellation: cancellation)
            let backdropRect = hit.insetBy(dx: -halo, dy: -halo).intersection(canvas)
            var backdrop = ContentAwarePixels(rect: backdropRect, image: output)
            if let fill = pendingFill {
                // Keep the reconstructed backdrop in Float32 until placement is complete.
                let overlap = hole.rect.intersection(backdropRect)
                for y in overlap.minY..<overlap.maxY {
                    try cancellation.check()
                    for x in overlap.minX..<overlap.maxX {
                        let index = (y - backdropRect.y) * backdropRect.width + x - backdropRect.x
                        backdrop.values[index] = mix(backdrop.values[index], with: fill[x, y], coverage: hole[x, y])
                    }
                }
            }
            let texture: (Int, Int) -> SIMD4<Float> = { x, y in
                let p = Self.map(x, y, from: drop, to: liftRect)
                return lifted[p.x, p.y]
            }
            let blend = ContentAwareBlend(mask: placement, backdrop: backdrop, strength: colorStrength * 0.5,
                                          donor: texture)
            let patch = try materialize(hit, cancellation: cancellation) { x, y in
                let d = blend.apply(texture(x, y), x: x, y: y)
                // Preserve the moved subject while softening its edge into the destination.
                let boundary = min(placement[x - 1, y], placement[x + 1, y],
                                   placement[x, y - 1], placement[x, y + 1]) == 0
                let structure = options.structure.isFinite ? clamp(options.structure, 1, 7) : 4
                let fringe: Float = boundary ? 1 - 0.05 * Float(8 - structure) : 1
                return d * fringe + backdrop[x, y] * (1 - d.w * fringe)
            }
            if let fill = pendingFill {
                try writeExact(in: hole.rect, into: &output, cancellation: cancellation) { original, x, y in
                    guard !hit.contains(IntPoint(x: x, y: y)) else { return original }
                    return mix(original, with: fill[x, y], coverage: hole[x, y])
                }
                try writeExact(in: hit, into: &output, cancellation: cancellation) { _, x, y in
                    mix(backdrop[x, y], with: patch[x, y], coverage: placement[x, y])
                }
            } else {
                try write(patch, through: placement, into: &output, cancellation: cancellation)
            }
            resultingSelection = placement.selection(canvas: canvas.size)
            dirty = dirty.union(hit)
        }
        try cancellation.check()
        return Result(image: output, selection: resultingSelection, dirty: dirty)
    }

    private var colorStrength: Float {
        Float(clamp(options.color.isFinite ? options.color : 0, 0, 10) / 10)
    }

    private func synthesize(_ hole: ContentAwareMask, target: ContentAwarePixels, shift: IntPoint?,
                            exclude: ContentAwareMask, donorSelection: GrayBuffer?,
                            cancellation: RetouchCancellation) throws -> ContentAwarePixels {
        let region = Self.donorRegion(around: hole.rect, shift: shift, canvas: destination.bounds)
        guard !region.isEmpty else { throw ContentAwareError.noDonor }
        let donor = try read(region)
        let texture = try PatchMatch.fill(target: target, donor: donor, hole: hole, exclude: exclude,
                                          donorSelection: donorSelection, preferred: shift ?? .zero,
                                          structure: options.structure, cancellation: cancellation)
        // PatchMatch compares the visible boundary on each pass. A low-frequency correction
        // removes any residual tint bias without flattening the voted texture.
        guard colorStrength > 0 else { return texture }
        let blend = ContentAwareBlend(mask: hole, backdrop: target, strength: colorStrength) { x, y in
            texture[clamp(x, hole.rect.minX, hole.rect.maxX - 1), clamp(y, hole.rect.minY, hole.rect.maxY - 1)]
        }
        return try materialize(hole.rect, cancellation: cancellation) { x, y in blend.apply(texture[x, y], x: x, y: y) }
    }

    static func donorRegion(around hole: IntRect, shift: IntPoint?, canvas: IntRect) -> IntRect {
        let marginX = shift == nil ? clamp(hole.width, 16, 448) : clamp(hole.width / 5, 4, 96)
        let marginY = shift == nil ? clamp(hole.height, 16, 448) : clamp(hole.height / 5, 4, 96)
        let origin = hole.origin + (shift ?? .zero)
        var region = IntRect(origin: origin, size: hole.size).insetBy(dx: -marginX, dy: -marginY)
        // Long thin gestures already pass the area limit. Avoid expanding them into a large square.
        if region.area > 4_000_000 {
            region = IntRect(origin: origin, size: hole.size).insetBy(dx: -min(marginX, 64), dy: -min(marginY, 64))
        }
        return region.intersection(canvas)
    }

    private func hasSource(in donor: ContentAwarePixels, for hole: ContentAwareMask, shift: IntPoint,
                           cancellation: RetouchCancellation) throws -> Bool {
        let rect = hole.rect.offset(by: shift).intersection(donor.rect)
        for y in rect.minY..<rect.maxY {
            try cancellation.check()
            for x in rect.minX..<rect.maxX where donor[x, y].w > 0.015 && hole[x - shift.x, y - shift.y] > 0 {
                return true
            }
        }
        return false
    }

    private func read(_ rect: IntRect) throws -> ContentAwarePixels {
        guard let sample else { return ContentAwarePixels(rect: rect, image: destination.original) }
        let pixels = try sample(rect)
        guard pixels.count == rect.area else { throw ContentAwareError.samplingFailed }
        return ContentAwarePixels(rect: rect, values: pixels)
    }

    private static func map(_ x: Int, _ y: Int, from drop: IntRect, to source: IntRect) -> IntPoint {
        IntPoint(x: source.x + (x - drop.x) * source.width / drop.width,
                 y: source.y + (y - drop.y) * source.height / drop.height)
    }

    private func remap(_ source: ContentAwareMask, from drop: IntRect, into rect: IntRect,
                       cancellation: RetouchCancellation) throws -> ContentAwareMask {
        var coverage = GrayBuffer(size: rect.size)
        for y in rect.minY..<rect.maxY {
            try cancellation.check()
            for x in rect.minX..<rect.maxX {
                let p = Self.map(x, y, from: drop, to: source.rect)
                coverage[x - rect.x, y - rect.y] = source[p.x, p.y]
            }
        }
        return ContentAwareMask(rect: rect, coverage: coverage)
    }

    private func materialize(_ rect: IntRect, cancellation: RetouchCancellation,
                             pixel: (Int, Int) -> SIMD4<Float>) throws -> ContentAwarePixels {
        let values = try [SIMD4<Float>](unsafeUninitializedCapacity: rect.area) { output, count in
            for y in rect.minY..<rect.maxY {
                try cancellation.check()
                for x in rect.minX..<rect.maxX {
                    output.initializeElement(at: count, to: pixel(x, y))
                    count += 1
                }
            }
        }
        return ContentAwarePixels(rect: rect, values: values)
    }

    private func write(_ pixels: ContentAwarePixels, through mask: ContentAwareMask,
                       into image: inout PaintImage, includeClear: Bool = false,
                       opacity: Float = 1, blendMode: BlendMode = .normal,
                       cancellation: RetouchCancellation) throws {
        func replacement(_ original: SIMD4<Float>, _ x: Int, _ y: Int) -> SIMD4<Float> {
            let coverage = Float(mask[x, y]) / 255 * opacity
            return mix(original, with: pixels[x, y], strength: coverage, includeClear: includeClear,
                       blendMode: blendMode, noise: blendMode == .dissolve ? paintNoise(x, y) : 0)
        }
        if image.usesExact16Storage {
            try writeExact(in: mask.rect, into: &image, cancellation: cancellation, result: replacement)
            return
        }
        switch image {
        case .raster(var raster):
            image = .empty  // Release this reference before taking the mutable tile.
            let offset = raster.offset
            let storageFormat = raster.surface.format
            let rect = mask.rect.offset(by: .zero - offset)
            for coord in TiledSurface.tileCoords(covering: rect) {
                try cancellation.check()
                let tile = TiledSurface.tileRect(coord)
                let region = rect.intersection(tile)
                _ = raster.surface.editTileBytes(at: coord) { bytes in
                    var changed = false
                    for y in region.minY..<region.maxY {
                        let row = (y - tile.y) * Tile.size - tile.x
                        for x in region.minX..<region.maxX {
                            let before = PixelConversion.read(bytes, at: row + x, format: storageFormat)
                            let u = x + offset.x, v = y + offset.y
                            let after = replacement(before, u, v)
                            guard before != after else { continue }
                            PixelConversion.write(after, to: bytes, at: row + x, format: storageFormat)
                            changed = true
                        }
                    }
                    return changed
                }
            }
            image = .raster(raster)
        case .mask(let target):
            let edited = try writeMask(target, in: mask.rect, cancellation: cancellation, result: replacement)
            image = .mask(edited)
        default:
            throw ContentAwareError.unavailable
        }
    }

    @inline(__always)
    private func mix(_ original: SIMD4<Float>, with pixel: SIMD4<Float>, coverage: UInt8) -> SIMD4<Float> {
        mix(original, with: pixel, strength: Float(coverage) / 255)
    }

    @inline(__always)
    private func mix(_ original: SIMD4<Float>, with pixel: SIMD4<Float>, strength: Float,
                     includeClear: Bool = false, blendMode: BlendMode = .normal, noise: Float = 0) -> SIMD4<Float> {
        guard strength > 0, includeClear || pixel.w > 0 else { return original }
        var replacement = pixel
        if blendMode != .normal, blendMode != .dissolve, original.w > 0, pixel.w > 0 {
            let source = SIMD3(pixel.x, pixel.y, pixel.z)
            let backdrop = SIMD3(original.x, original.y, original.z)
            let blend = BlendMath.blendColor(backdrop / original.w, source / pixel.w, blendMode)
            // Only the part that overlaps the backdrop takes its blend color.
            let rgb = source * (1 - original.w) + blend * (pixel.w * original.w)
            replacement = SIMD4(rgb, pixel.w)
        }
        if destination.preserveTransparency {
            guard replacement.w > 0 else { return original }
            replacement *= original.w / replacement.w
            replacement.w = original.w
        }
        if blendMode == .dissolve { return noise < strength ? replacement : original }
        if strength == 1 { return replacement }
        return original + (replacement - original) * strength
    }

    private func writeExact(in area: IntRect, into image: inout PaintImage,
                            cancellation: RetouchCancellation,
                            result: (SIMD4<Float>, Int, Int) -> SIMD4<Float>) throws {
        switch image {
        case .raster(var raster):
            image = .empty
            let offset = raster.offset
            let local = area.offset(by: .zero - offset)
            for coord in TiledSurface.tileCoords(covering: local) {
                try cancellation.check()
                let tile = TiledSurface.tileRect(coord)
                let hit = tile.intersection(local)
                _ = raster.surface.editTileBytes(at: coord) { bytes in
                    let words = bytes.assumingMemoryBound(to: SIMD4<UInt16>.self)
                    var changed = false
                    for y in hit.minY..<hit.maxY {
                        let row = (y - tile.y) * Tile.size - tile.x
                        for x in hit.minX..<hit.maxX {
                            let i = row + x
                            let original = words[i]
                            let before = PixelConversion.unpackRGBA16(original)
                            let after = result(before, x + offset.x, y + offset.y)
                            let candidate = Exact16.encodeEdit(after, over: original, gray: destination.exact16Gray)
                            if candidate != original {
                                words[i] = candidate
                                changed = true
                            }
                        }
                    }
                    return changed
                }
            }
            image = .raster(raster)
        case .mask(let target):
            image = .mask(try writeMask(target, in: area, cancellation: cancellation, result: result))
        default:
            throw ContentAwareError.unavailable
        }
    }

    private func writeMask(_ original: LayerMask, in area: IntRect, cancellation: RetouchCancellation,
                           result: (SIMD4<Float>, Int, Int) -> SIMD4<Float>) throws -> LayerMask {
        guard !area.isEmpty else { return original }
        guard original.canContainPaintArea(area) else { throw ContentAwareError.maskExpansionTooLarge }
        try cancellation.check()
        var target = original
        _ = target.containPaintArea(area, canvas: area)
        let origin = target.origin, width = target.size.width

        func paint<Code: FixedWidthInteger>(_ pixels: UnsafeMutableBufferPointer<Code>,
                                            quantize: (Float) -> Code) throws -> Bool {
            var changed = false
            for y in area.minY..<area.maxY {
                try cancellation.check()
                let row = (y - origin.y) * width - origin.x
                for x in area.minX..<area.maxX {
                    let index = row + x
                    let before = Float(pixels[index]) / Float(Code.max)
                    let candidate = quantize(result(SIMD4(before, before, before, 1), x, y).x)
                    guard candidate != pixels[index] else { continue }
                    pixels[index] = candidate
                    changed = true
                }
            }
            return changed
        }

        let changed: Bool
        if target.is16Bit {
            changed = try target.wordBuffer?.data.withUnsafeMutableBufferPointer { try paint($0, quantize: Exact16.quantize) } ?? false
        } else {
            changed = try target.buffer.data.withUnsafeMutableBufferPointer { try paint($0, quantize: coverageByte) }
        }
        guard changed else { return original }
        target.touch()
        return target
    }
}
