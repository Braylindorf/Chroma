import ChromaCore
import Synchronization

/// Float32 tiles of the pre-stroke composite. A bounded cache lets nearby dabs share
/// color readback without retaining a full-canvas image or converting through Float16.
final class Exact16CompositeSamples: Sendable {
    private struct TileSample {
        let pixels: ContentAwarePixels
        var access: Int
    }

    private struct Cache {
        var tiles: [TileCoord: TileSample] = [:]
        var clock = 0
        var failed = false
    }

    private let bounds: IntRect
    private let capacity: Int
    private let sample: ContentAwareSampler
    private let cache = Mutex(Cache())

    init(bounds: IntRect, capacity: Int = 8, sample: @escaping ContentAwareSampler) {
        self.bounds = bounds
        self.capacity = max(1, capacity)
        self.sample = sample
    }

    var failed: Bool { cache.withLock { $0.failed } }

    func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        guard bounds.contains(IntPoint(x: x, y: y)) else { return .zero }
        let coord = TileCoord(x: x / Tile.size, y: y / Tile.size)
        return withTile(at: coord) { $0[x, y] } ?? .zero
    }

    func region(_ rect: IntRect) -> ContentAwarePixels {
        var result = ContentAwarePixels(rect: rect, values: [SIMD4<Float>](repeating: .zero, count: rect.area))
        result.values.withUnsafeMutableBufferPointer { output in
            for coord in TiledSurface.tileCoords(covering: rect) {
                _ = withTile(at: coord) { input in
                    let hit = input.rect.intersection(rect)
                    guard !hit.isEmpty else { return }
                    input.values.withUnsafeBufferPointer { values in
                        guard let source = values.baseAddress, let target = output.baseAddress else { return }
                        for y in hit.minY..<hit.maxY {
                            let from = (y - input.rect.y) * input.rect.width + hit.x - input.rect.x
                            let to = (y - rect.y) * rect.width + hit.x - rect.x
                            (target + to).update(from: source + from, count: hit.width)
                        }
                    }
                }
            }
        }
        return result
    }

    @inline(__always)
    private func withTile<Value>(at coord: TileCoord, _ read: (ContentAwarePixels) -> Value) -> Value? {
        cache.withLock { cache in
            guard !cache.failed else { return nil }
            cache.clock += 1
            if let existing = cache.tiles[coord] {
                cache.tiles[coord]?.access = cache.clock
                return read(existing.pixels)
            }
            let rect = TiledSurface.tileRect(coord).intersection(bounds)
            do {
                let result = try sample(rect)
                guard result.count == rect.area else {
                    cache.failed = true
                    return nil
                }
                if cache.tiles.count == capacity, let oldest = cache.tiles.min(by: { $0.value.access < $1.value.access }) {
                    cache.tiles[oldest.key] = nil
                }
                let pixels = ContentAwarePixels(rect: rect, values: result)
                cache.tiles[coord] = TileSample(pixels: pixels, access: cache.clock)
                return read(pixels)
            } catch {
                cache.failed = true
                return nil
            }
        }
    }
}
