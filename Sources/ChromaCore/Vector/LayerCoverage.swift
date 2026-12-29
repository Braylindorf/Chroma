import CoreGraphics
import Foundation

/// Resolves the two independent layer masks into coverage. The pixel-only path keeps
/// its existing storage. A vector path is rasterized only in the requested crop.
package struct LayerCoverage: Sendable {
    package let pixel: LayerMask?
    package let vector: VectorMask?
    package let isAdjusted: Bool
    let adjustedCrop: IntRect
    let adjustedOutside: Double

    package init(pixel: LayerMask?, vector: VectorMask?) {
        self.pixel = pixel
        self.vector = vector
        isAdjusted = (pixel?.adjustments ?? .standard) != .standard || (vector?.adjustments ?? .standard) != .standard
        adjustedOutside = (pixel?.effectiveOutside ?? 1) * (vector?.effectiveOutside ?? 1)
        if isAdjusted {
            let pixels = pixel?.effectiveBounds ?? .zero
            let outline = vector?.effectiveBounds ?? .zero
            if pixel?.effectiveOutside == 0 {
                adjustedCrop = vector?.effectiveOutside == 0 ? pixels.intersection(outline) : pixels
            } else {
                adjustedCrop = vector?.effectiveOutside == 0 ? outline : pixels.union(outline)
            }
        } else {
            adjustedCrop = .zero
        }
    }

    package init(_ layer: Layer) {
        self.init(pixel: layer.mask.flatMap { $0.isEnabled ? $0 : nil },
                  vector: layer.vectorMask.flatMap { $0.affectsCoverage ? $0 : nil })
    }

    package func value(at point: IntPoint, word: Bool) -> Float {
        if isAdjusted { return adjustedValue(at: point, word: word) }
        let base = pixel?.coverage(atDocument: point) ?? 1
        guard base > 0, let vector else { return base }
        let mask = vector.sample(at: point, word: word)
        guard base != 1 else { return mask }
        let maximum: Float = word ? 65535 : 255
        return (base * mask * maximum).rounded() / maximum
    }

    /// Bounds of nondefault coverage and the code outside those bounds.
    package var vectorCrop: IntRect {
        if isAdjusted { return adjustedCrop }
        guard let vector else { return .zero }
        if vector.isInverted, let pixel { return vector.bounds.union(pixel.bounds.offset(by: pixel.origin)) }
        return vector.bounds
    }

    package var outside: Float {
        if isAdjusted { return Float(adjustedOutside) }
        return Float(vectorOutside) / 255
    }

    package var vectorOutside: UInt8 {
        if isAdjusted { return UInt8((adjustedOutside * 255).rounded()) }
        return vector?.isInverted == true ? pixel?.defaultValue ?? 255 : 0
    }

    /// Tests whether the masks reveal any coverage at a pointer pixel.
    package func revealsPixel(at point: IntPoint) -> Bool {
        if isAdjusted { return value(at: point, word: true) > 0 }
        guard pixel?.code(atDocument: point) != 0 else { return false }
        guard let vector else { return true }
        if vector.isInverted { return vector.sample(at: point, word: false) > 0 }
        guard vector.bounds.contains(point) else { return false }
        let rect = CGRect(x: point.x, y: point.y, width: 1, height: 1)
        var inverse = vector.transform.inverted()
        let center = CGPoint(x: rect.midX, y: rect.midY).applying(inverse)
        return vector.drawing.contains(center)
            || vector.drawing.intersects(CGPath(rect: rect, transform: &inverse))
    }

    /// A stored mask for an explicit bake or exchange. The outside code includes both masks.
    package func rasterized(within domain: IntRect? = nil, word: Bool) throws -> LayerMask? {
        guard vector != nil || isAdjusted else { return pixel }
        let rect = domain.map { vectorCrop.intersection($0) } ?? vectorCrop
        guard Self.canRasterize(rect) else { throw VectorMaskError.rasterTooLarge }
        var result = try rasterizedVector(in: rect, factor: 1, word: word)
        result.isLinked = (pixel?.isLinked ?? true) && (vector?.isLinked ?? true)
        return result
    }

    package static func canRasterize(_ rect: IntRect) -> Bool {
        rect.width <= 300_000 && rect.height <= 300_000 && rect.area <= 67_108_864
    }

    /// The rect is in the target grid. Full-resolution coverage multiplies native codes
    /// and rounds once. Reduced previews box-sample the pixel mask over the same grid.
    package func rasterizedVector(in rect: IntRect, factor: Int, word: Bool) throws -> LayerMask {
        var output = LayerMask(size: .zero, fill: vectorOutside, origin: rect.origin)
        guard !rect.isEmpty, vector != nil || isAdjusted else { return output }
        let codes: [UInt16]
        if isAdjusted {
            codes = try adjustedCodes(in: rect, factor: factor, word: word)
        } else if let vector {
            codes = try legacyCodes(vector, in: rect, factor: factor, word: word)
        } else {
            return output
        }
        if word {
            output.setWordBuffer(GrayMask16(size: rect.size, data: codes))
        } else {
            output.buffer = GrayBuffer(width: rect.width, height: rect.height, data: codes.map(UInt8.init))
        }
        return output
    }

    private func legacyCodes(_ vector: VectorMask, in rect: IntRect, factor: Int, word: Bool) throws -> [UInt16] {
        var codes = try vector.codes(in: rect, factor: factor, word: word)
        if let pixel {
            let stored = pixel.bounds.offset(by: pixel.origin)
            let maximum = word ? UInt32(UInt16.max) : UInt32(UInt8.max)
            let outside = UInt32(pixel.defaultValue) * 257
            // Document-resolution outline coverage, drawn once per block for the cells along an edge that share it.
            let side = max(1, 256 / factor) * factor
            var blocks: [IntPoint: [UInt16]] = [:]
            for y in rect.minY..<rect.maxY {
                if floorDiv(y * factor, side) != floorDiv((y - 1) * factor, side) { blocks.removeAll(keepingCapacity: true) }
                for x in rect.minX..<rect.maxX {
                    let index = (y - rect.y) * rect.width + x - rect.x
                    guard codes[index] != 0 else { continue }
                    let p = IntPoint(x: x * factor, y: y * factor)
                    let weight: UInt32
                    if factor == 1 {
                        weight = UInt32(pixel.code(atDocument: p))
                    } else {
                        let footprint = IntRect(origin: p, size: IntSize(width: factor, height: factor))
                        let hit = footprint.intersection(stored)
                        let count = UInt64(footprint.area)
                        var sum = (count - UInt64(hit.area)) * UInt64(outside)
                        var low = hit.area == footprint.area ? UInt16.max : UInt16(outside)
                        var high = hit.area == footprint.area ? 0 : UInt16(outside)
                        for row in hit.minY..<hit.maxY {
                            for column in hit.minX..<hit.maxX {
                                let code = pixel.code(atDocument: IntPoint(x: column, y: row))
                                sum += UInt64(code)
                                low = min(low, code)
                                high = max(high, code)
                            }
                        }
                        if UInt32(codes[index]) < maximum, low != high {
                            // Where both masks vary, average the product at document resolution.
                            // Multiplying their averages gives coverage to disjoint areas.
                            let block = IntRect(x: floorDiv(p.x, side) * side, y: floorDiv(p.y, side) * side, width: side, height: side)
                            let full = try blocks[block.origin] ?? vector.codes(in: block, factor: 1, word: word)
                            blocks[block.origin] = full
                            var combined: UInt64 = 0
                            for row in footprint.minY..<footprint.maxY {
                                for column in footprint.minX..<footprint.maxX {
                                    let code = full[(row - block.y) * side + column - block.x]
                                    guard code != 0 else { continue }
                                    let product = UInt32(code) * UInt32(pixel.code(atDocument: IntPoint(x: column, y: row)))
                                    combined += UInt64((product + 32767) / 65535)
                                }
                            }
                            codes[index] = UInt16((combined + count / 2) / count)
                            continue
                        }
                        weight = UInt32((sum + count / 2) / count)
                    }
                    codes[index] = UInt16(min(maximum, (UInt32(codes[index]) * weight + 32767) / 65535))
                }
            }
        }
        return codes
    }
}

public enum VectorMaskError: LocalizedError {
    case unavailableLayer, lockedPixels, rasterTooLarge, rasterizationFailed, outlineTooComplex

    public var errorDescription: String? {
        switch self {
        case .unavailableLayer: "The layer is unavailable."
        case .lockedPixels: "Unlock pixels and transparency to edit its vector mask."
        case .rasterTooLarge: "The vector mask is too large to rasterize."
        case .rasterizationFailed: "Couldn’t draw the vector mask."
        case .outlineTooComplex: "The path is too complex or contains coordinates outside the supported range."
        }
    }
}

private final class VectorCoverageTile: NSObject {
    let codes: [UInt16]
    init(_ codes: [UInt16]) { self.codes = codes }
}

private final class VectorCoverageKey: NSObject {
    let revision: UInt64
    let rect: IntRect
    let word: Bool
    init(_ revision: UInt64, rect: IntRect, word: Bool) {
        self.revision = revision
        self.rect = rect
        self.word = word
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(revision)
        hasher.combine(rect)
        hasher.combine(word)
        return hasher.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? Self else { return false }
        return revision == other.revision && rect == other.rect && word == other.word
    }
}

extension VectorMask {
    // Keys and contents are immutable. NSCache synchronizes its public operations.
    nonisolated(unsafe) private static let samples: NSCache<VectorCoverageKey, VectorCoverageTile> = {
        let cache = NSCache<VectorCoverageKey, VectorCoverageTile>()
        cache.totalCostLimit = 8 << 20
        cache.countLimit = 1024
        return cache
    }()

    package func sample(at point: IntPoint, word: Bool) -> Float {
        guard bounds.contains(point) else { return isInverted ? 1 : 0 }
        let size = 64
        let rect = IntRect(x: floorDiv(point.x, size) * size, y: floorDiv(point.y, size) * size,
                           width: size, height: size)
        return autoreleasepool {
            sample(at: point, in: rect, word: word)
        }
    }

    private func sample(at point: IntPoint, in rect: IntRect, word: Bool) -> Float {
        let key = VectorCoverageKey(revision, rect: rect, word: word)
        let tile: VectorCoverageTile
        if let cached = Self.samples.object(forKey: key) {
            tile = cached
        } else {
            guard let drawn = try? self.codes(in: rect, factor: 1, word: word) else { return 0 }
            tile = VectorCoverageTile(drawn)
            Self.samples.setObject(tile, forKey: key, cost: rect.area * 2)
        }
        let i = (point.y - rect.y) * rect.width + point.x - rect.x
        return Float(tile.codes[i]) / (word ? 65535 : 255)
    }

    func codes(in rect: IntRect, factor: Int, word: Bool) throws -> [UInt16] {
        let space = CGColorSpaceCreateDeviceGray()
        func draw<T>(_ data: inout [T], bits: Int, flags: UInt32) throws {
            let success = data.withUnsafeMutableBytes { bytes in
                guard let ctx = CGContext(data: bytes.baseAddress, width: rect.width, height: rect.height,
                                          bitsPerComponent: bits, bytesPerRow: rect.width * MemoryLayout<T>.stride,
                                          space: space, bitmapInfo: flags) else { return false }
                let scale = 1 / CGFloat(factor)
                ctx.translateBy(x: -Double(rect.x), y: Double(rect.height) + Double(rect.y))
                ctx.scaleBy(x: scale, y: -scale)
                ctx.concatenate(transform)
                ctx.setFillColor(gray: 1, alpha: 1)
                ctx.addPath(drawing)
                ctx.fillPath()
                return true
            }
            guard success else { throw VectorMaskError.rasterizationFailed }
        }
        if word {
            var words = [UInt16](repeating: 0, count: rect.area)
            try draw(&words, bits: 16, flags: CGBitmapInfo.byteOrder16Little.rawValue)
            return isInverted ? words.map { UInt16.max - $0 } : words
        }
        var bytes = [UInt8](repeating: 0, count: rect.area)
        try draw(&bytes, bits: 8, flags: 0)
        return isInverted ? bytes.map { UInt16(UInt8.max - $0) } : bytes.map(UInt16.init)
    }
}

public extension Document {
    /// Why a layer's vector mask can't change while the layer is locked as it is, or nil when it can.
    static func vectorMaskLockReason(_ locks: LayerLocks) -> String? {
        locks.contains(.pixels) || locks.contains(.transparency) ? VectorMaskError.lockedPixels.errorDescription : nil
    }

    /// Why the path tools can't change a layer's vector mask (nil: they can).
    package func vectorMaskOutlineReason(_ id: LayerID) -> String? {
        guard let layer = layer(id), let mask = layer.vectorMask else { return VectorMaskError.unavailableLayer.errorDescription }
        return Self.vectorMaskLockReason(layer.locks)
            ?? (mask.outline == nil ? VectorMaskError.outlineTooComplex.errorDescription : nil)
    }

    /// Install bounded geometry on the specified layer, retaining any pixel mask.
    mutating func setVectorMask(_ mask: VectorMask?, for id: LayerID) throws {
        let layer = try vectorMaskEditLayer(id)
        guard layer.vectorMask != mask else { return }
        if layer.vectorMask == nil, id == activeLayerID { choosesVectorMask = false }
        updateLayer(id) { $0.vectorMask = mask }
    }

    /// Remove the vector clip while preserving the pixel mask.
    mutating func removeVectorMask(for id: LayerID) throws {
        try setVectorMask(nil, for: id)
    }

    /// Enable or disable the vector clip while preserving its geometry.
    mutating func setVectorMaskEnabled(_ enabled: Bool, for id: LayerID) throws {
        var mask = try vectorMaskEditLayer(id).vectorMask
        mask?.isEnabled = enabled
        try setVectorMask(mask, for: id)
    }

    /// Control whether whole-layer geometry edits also move its vector clip.
    mutating func setVectorMaskLinked(_ linked: Bool, for id: LayerID) throws {
        var mask = try vectorMaskEditLayer(id).vectorMask
        mask?.isLinked = linked
        try setVectorMask(mask, for: id)
    }

    /// Replace the vector clip with a pixel mask holding the combined visible coverage.
    mutating func rasterizeVectorMask(for id: LayerID) throws {
        let layer = try vectorMaskEditLayer(id)
        guard let vector = layer.vectorMask else { return }
        let coverage = LayerCoverage(layer)
        let mask = vector.affectsCoverage ? try coverage.rasterized(word: bitDepth == .sixteen || bitDepth == .thirtyTwo) : layer.mask
        updateLayer(id) {
            $0.vectorMask = nil
            $0.mask = mask
        }
    }

    private func vectorMaskEditLayer(_ id: LayerID) throws -> Layer {
        guard let layer = layer(id) else { throw VectorMaskError.unavailableLayer }
        guard Self.vectorMaskLockReason(layer.locks) == nil else { throw VectorMaskError.lockedPixels }
        return layer
    }
}
