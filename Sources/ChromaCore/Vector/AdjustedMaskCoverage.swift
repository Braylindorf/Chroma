import Accelerate
import Foundation

extension LayerCoverage {
    func adjustedValue(at point: IntPoint, word: Bool) -> Float {
        guard adjustedCrop.contains(point) else { return Float(adjustedOutside) }
        if vector == nil, let pixel, pixel.adjustments.padding == 0 {
            return Float(pixel.adjustments.coverage(Double(pixel.code(atDocument: point)) / 65535))
        }
        if let pixel, vector == nil, pixel.adjustments.step > 1 {
            return coarseValue(at: point, settings: pixel.adjustments, word: word) {
                pixel.featherCells(in: $0, step: pixel.adjustments.step)
            }
        }
        if let vector, pixel == nil, vector.adjustments.step > 1 {
            return coarseValue(at: point, settings: vector.adjustments, word: word) {
                try vector.codes(in: $0, factor: vector.adjustments.step, word: word)
                    .map { Double($0) / (word ? 65535 : 255) }
            }
        }
        let side = 128
        let rect = IntRect(x: floorDiv(point.x, side) * side, y: floorDiv(point.y, side) * side, width: side, height: side)
        return autoreleasepool {
            let key = AdjustedMaskKey(pixel: pixel, vector: vector, rect: rect, word: word)
            let tile: AdjustedMaskTile
            if let cached = Self.adjustedSamples.object(forKey: key) {
                tile = cached
            } else {
                guard let codes = try? adjustedCodes(in: rect, factor: 1, word: word) else { return Float(adjustedOutside) }
                tile = AdjustedMaskTile(codes)
                Self.adjustedSamples.setObject(tile, forKey: key, cost: rect.area * 2)
            }
            return Float(tile.codes[(point.y - rect.y) * side + point.x - rect.x]) / (word ? 65535 : 255)
        }
    }

    /// Box-average document samples into the requested display grid. The combined mask is
    /// evaluated before reduction, including where two soft edges cover different pixels.
    func adjustedCodes(in rect: IntRect, factor: Int, word: Bool) throws -> [UInt16] {
        let step = max(pixel?.adjustments.step ?? 1, vector?.adjustments.step ?? 1)
        let side = max(1, max(384, step * 32) / factor)
        var blocks: [IntRect] = []
        for y in stride(from: rect.minY, to: rect.maxY, by: side) {
            for x in stride(from: rect.minX, to: rect.maxX, by: side) {
                blocks.append(IntRect(x: x, y: y, width: min(side, rect.maxX - x), height: min(side, rect.maxY - y)))
            }
        }
        var result = [UInt16](repeating: 0, count: rect.area)
        var failures = [(any Error)?](repeating: nil, count: blocks.count)
        result.withUnsafeMutableBufferPointer { codes in
            failures.withUnsafeMutableBufferPointer { failures in
                nonisolated(unsafe) let codes = codes, failures = failures
                let run: @Sendable (Int) -> Void = { [blocks] index in
                    let block = blocks[index]
                    autoreleasepool {
                        do {
                            try write(block, factor: factor, word: word) {
                                codes.baseAddress! + ($0 - rect.y) * rect.width + block.x - rect.x
                            }
                        } catch { failures[index] = error }
                    }
                }
                // Blocks of a wide feather mostly read the same cells, so the first one fills the cache for the rest.
                if blocks.count > 1, step <= 2 { DispatchQueue.concurrentPerform(iterations: blocks.count, execute: run) }
                else { blocks.indices.forEach(run) }
            }
        }
        if let error = failures.lazy.compactMap({ $0 }).first { throw error }
        return result
    }

    private func write(_ block: IntRect, factor: Int, word: Bool,
                       row output: (Int) -> UnsafeMutablePointer<UInt16>) throws {
        let maximum = word ? 65535.0 : 255.0
        let source = IntRect(x: block.x * factor, y: block.y * factor, width: block.width * factor, height: block.height * factor)
        let pixelSamples = pixel.flatMap { mask in
            samples(in: source, bounds: mask.effectiveBounds, settings: mask.adjustments) { input in
                mask.adjustments.step == 1 ? mask.normalizedSamples(in: input)
                    : mask.featherCells(in: input, step: mask.adjustments.step)
            }
        }
        let vectorSamples = try vector.flatMap { mask in
            try samples(in: source, bounds: mask.effectiveBounds, settings: mask.adjustments) { input in
                try mask.codes(in: input, factor: mask.adjustments.step, word: word).map { Double($0) / maximum }
            }
        }
        let pixelOutside = pixel?.effectiveOutside ?? 1, vectorOutside = vector?.effectiveOutside ?? 1
        let baseConstant = pixelSamples.map { $0.constant } ?? pixelOutside
        let vectorConstant = vectorSamples.map { $0.constant } ?? vectorOutside
        if let baseConstant, let vectorConstant {
            let code = UInt16(clamp((baseConstant * vectorConstant * maximum).rounded(), 0, maximum))
            for y in block.minY..<block.maxY { output(y).update(repeating: code, count: block.width) }
            return
        }
        for y in block.minY..<block.maxY {
            let codes = output(y)
            for column in 0..<block.width {
                let px = source.x + column * factor, py = y * factor
                let value: Double
                switch (pixelSamples, vectorSamples) {
                case (nil, nil): value = pixelOutside * vectorOutside
                case (let samples?, nil): value = samples.average(x: px, y: py, factor: factor) * vectorOutside
                case (nil, let samples?): value = samples.average(x: px, y: py, factor: factor) * pixelOutside
                case (let base?, let outline?):
                    var sum = 0.0
                    for yy in py..<(py + factor) {
                        for xx in px..<(px + factor) {
                            sum += base.at(x: xx, y: yy) * outline.at(x: xx, y: yy)
                        }
                    }
                    value = sum / Double(factor * factor)
                }
                codes[column] = UInt16(clamp((value * maximum).rounded(), 0, maximum))
            }
        }
    }

    private func samples(in rect: IntRect, bounds: IntRect, settings: MaskAdjustments,
                         read: (IntRect) throws -> [Double]) rethrows -> FeatherPlane? {
        guard bounds.intersects(rect) else { return nil }
        let step = settings.step
        let cells: IntRect
        if step == 1 {
            cells = rect
        } else {
            let half = step / 2
            let x = floorDiv(rect.minX - half, step), y = floorDiv(rect.minY - half, step)
            cells = IntRect(x: x, y: y, width: floorDiv(rect.maxX - 1 - half, step) + 2 - x,
                            height: floorDiv(rect.maxY - 1 - half, step) + 2 - y)
        }
        return try blurred(cells, settings: settings, read: read)
    }

    private func blurred(_ cells: IntRect, settings: MaskAdjustments,
                         read: (IntRect) throws -> [Double]) rethrows -> FeatherPlane {
        let halo = settings.boxWidths.reduce(0) { $0 + $1 / 2 }
        let input = cells.insetBy(dx: -halo, dy: -halo)
        let raw = try read(input)
        if !settings.boxWidths.isEmpty, let first = raw.first {
            var low = 0.0, high = 0.0
            vDSP_minvD(raw, 1, &low, vDSP_Length(raw.count))
            vDSP_maxvD(raw, 1, &high, vDSP_Length(raw.count))
            if low == high {
                return FeatherPlane(rect: cells, step: settings.step, values: [settings.coverage(first)])
            }
        }
        let values = FeatherBlur.crop(raw, size: input.size, widths: settings.boxWidths)
        return FeatherPlane(rect: cells, step: settings.step,
                            values: settings.density == 1 ? values : values.map(settings.coverage))
    }

    private func coarseValue(at point: IntPoint, settings: MaskAdjustments, word: Bool,
                             read: (IntRect) throws -> [Double]) -> Float {
        let side = 32
        let step = settings.step
        let x = floorDiv(point.x - step / 2, step), y = floorDiv(point.y - step / 2, step)
        let rect = IntRect(x: floorDiv(x, side) * side, y: floorDiv(y, side) * side, width: side + 1, height: side + 1)
        return autoreleasepool {
            let key = AdjustedMaskKey(pixel: pixel, vector: vector, rect: rect, word: word)
            let tile: FeatherPlane
            if let cached = Self.blurredCells.object(forKey: key) {
                tile = cached
            } else {
                guard let plane = try? blurred(rect, settings: settings, read: read) else { return Float(adjustedOutside) }
                Self.blurredCells.setObject(plane, forKey: key, cost: rect.area * MemoryLayout<Double>.stride)
                tile = plane
            }
            let maximum = word ? 65535.0 : 255.0
            return Float(clamp((tile.at(x: point.x, y: point.y) * maximum).rounded(), 0, maximum) / maximum)
        }
    }

    /// Sparse thumbnail taps avoid building a full display tile around each narrow-feather sample.
    package func thumbnailValue(at point: IntPoint) -> Float {
        let settings = pixel?.adjustments ?? vector?.adjustments ?? .standard
        guard settings.step <= 2, settings.padding > 0, adjustedCrop.contains(point) else {
            return value(at: point, word: true)
        }
        let rect = IntRect(origin: point, size: IntSize(width: 1, height: 1))
        guard let samples = try? adjustedCodes(in: rect, factor: 1, word: true), let code = samples.first else {
            return Float(adjustedOutside)
        }
        return Float(code) / 65535
    }

    nonisolated(unsafe) private static let blurredCells: NSCache<AdjustedMaskKey, FeatherPlane> = {
        let cache = NSCache<AdjustedMaskKey, FeatherPlane>()
        cache.totalCostLimit = 8 << 20
        return cache
    }()

    nonisolated(unsafe) private static let adjustedSamples: NSCache<AdjustedMaskKey, AdjustedMaskTile> = {
        let cache = NSCache<AdjustedMaskKey, AdjustedMaskTile>()
        cache.totalCostLimit = 8 << 20
        cache.countLimit = 256
        return cache
    }()
}

/// A rectangle of coverage at cell centers, addressed in document coordinates.
private final class FeatherPlane: NSObject, Sendable {
    let rect: IntRect
    let step: Int
    let values: [Double]

    init(rect: IntRect, step: Int, values: [Double]) {
        self.rect = rect
        self.step = step
        self.values = values
    }

    var constant: Double? { values.count == 1 ? values[0] : nil }

    @inline(__always) func at(x: Int, y: Int) -> Double {
        if let constant { return constant }
        if step == 1 { return values[(y - rect.y) * rect.width + x - rect.x] }
        return interpolate(x: Double(x) + 0.5, y: Double(y) + 0.5)
    }

    @inline(__always) private func interpolate(x: Double, y: Double) -> Double {
        let fx = x / Double(step) - 0.5, fy = y / Double(step) - 0.5
        let ix = Int(fx.rounded(.down)), iy = Int(fy.rounded(.down))
        let tx = fx - Double(ix), ty = fy - Double(iy)
        let index = (iy - rect.y) * rect.width + ix - rect.x
        let a = values[index], b = values[index + rect.width]
        let top = a + (values[index + 1] - a) * tx
        let bottom = b + (values[index + rect.width + 1] - b) * tx
        return top + (bottom - top) * ty
    }

    @inline(__always) func average(x: Int, y: Int, factor: Int) -> Double {
        if let constant { return constant }
        if factor == 1 { return at(x: x, y: y) }
        if factor < step, step.isMultiple(of: factor) {
            // The display box is within one bilinear segment in both axes.
            return interpolate(x: Double(x) + Double(factor) / 2, y: Double(y) + Double(factor) / 2)
        }
        if step > 1, factor.isMultiple(of: step) {
            // Split at cell centers so each quadrant is integrated by its midpoint.
            let half = step / 2
            var sum = 0.0
            for row in stride(from: y, to: y + factor, by: half) {
                for column in stride(from: x, to: x + factor, by: half) {
                    sum += interpolate(x: Double(column) + Double(half) / 2, y: Double(row) + Double(half) / 2)
                }
            }
            let count = factor / half
            return sum / Double(count * count)
        }
        var sum = 0.0
        for row in y..<(y + factor) {
            for column in x..<(x + factor) { sum += at(x: column, y: row) }
        }
        return sum / Double(factor * factor)
    }
}

private final class AdjustedMaskTile: NSObject {
    let codes: [UInt16]
    init(_ codes: [UInt16]) { self.codes = codes }
}

private final class AdjustedMaskKey: NSObject {
    private struct Fields: Hashable {
        let pixel: UInt64?
        let origin: IntPoint?
        let outside: UInt8?
        let vector: UInt64?
        let rect: IntRect
        let word: Bool
    }

    private let fields: Fields
    init(pixel: LayerMask?, vector: VectorMask?, rect: IntRect, word: Bool) {
        fields = Fields(pixel: pixel?.revision, origin: pixel?.origin, outside: pixel?.defaultValue,
                        vector: vector?.revision, rect: rect, word: word)
    }
    override var hash: Int { fields.hashValue }
    override func isEqual(_ object: Any?) -> Bool { (object as? Self)?.fields == fields }
}

/// Prepares one operation tile. Standard masks read the original plane directly.
package struct MaskBakeTile: Sendable {
    private let coverage: LayerCoverage
    private let rect: IntRect
    private let codes: [UInt16]?
    private let word: Bool

    package init(_ coverage: LayerCoverage, in rect: IntRect, word: Bool) {
        self.coverage = coverage
        self.rect = rect
        self.word = word
        codes = coverage.isAdjusted ? try? coverage.adjustedCodes(in: rect, factor: 1, word: word) : nil
    }

    package func value(at point: IntPoint) -> Float {
        if let codes {
            return Float(codes[(point.y - rect.y) * rect.width + point.x - rect.x]) / (word ? 65535 : 255)
        }
        if !coverage.isAdjusted, coverage.vector == nil { return coverage.pixel?.coverage(atDocument: point) ?? 1 }
        return coverage.value(at: point, word: word)
    }

    package func wordCode(at point: IntPoint) -> UInt16 {
        if let codes { return codes[(point.y - rect.y) * rect.width + point.x - rect.x] }
        if !coverage.isAdjusted, coverage.vector == nil { return coverage.pixel?.code(atDocument: point) ?? 65535 }
        return UInt16((coverage.value(at: point, word: true) * 65535).rounded())
    }
}
