import ChromaCore
import ChromaRender
import Darwin
import Foundation

/// Measurement helpers shared by the opt-in benchmarks (`ResourceBenchmarks`, `BenchFreshOpen`).
///
/// Every metric is printed as one `BENCH key=value` line; `scripts/bench.sh` collects them. Key suffixes
/// tell the gate what a number is: `_ms`/`_s` are times, `_mb` are memory or file sizes (lower is better),
/// `_per_s` are rates (higher is better); anything else is informational.
enum Bench {
    /// How many times single-shot timing blocks run; the median is reported. `CHROMA_BENCH_REPEATS` overrides.
    static let repeats = max(1, Int(ProcessInfo.processInfo.environment["CHROMA_BENCH_REPEATS"] ?? "") ?? 3)
    /// A repeated block stops early once its samples add up to this many seconds: multi-second
    /// operations have little relative noise, and repeating them would make the gate too slow to run.
    static let repeatTimeLimit = 6.0

    // MARK: Reporting

    static func report(_ key: String, _ value: Any) {
        if let d = value as? Double {
            print("BENCH \(key)=\(String(format: abs(d) < 10 ? "%.2f" : "%.1f", d))")
        } else {
            print("BENCH \(key)=\(value)")
        }
    }

    /// Reports `<prefix>_median_ms` and `<prefix>_p95_ms` for a set of frame times.
    static func reportFrames(_ prefix: String, _ times: [Double], max: Bool = false) {
        guard !times.isEmpty else { return }
        report("\(prefix)_median_ms", percentile(times, 0.5))
        report("\(prefix)_p95_ms", percentile(times, 0.95))
        if max { report("\(prefix)_max_ms", times.max() ?? 0) }
    }

    // MARK: Time

    static func seconds(since t: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - t
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
    static func ms(since t: ContinuousClock.Instant) -> Double { seconds(since: t) * 1000 }

    /// Milliseconds `body` takes.
    @discardableResult
    static func time(_ body: () throws -> Void) rethrows -> Double {
        let t = ContinuousClock.now
        try body()
        return ms(since: t)
    }

    /// Runs `body` up to `repeats` times (stopping early past `repeatTimeLimit`) and returns the
    /// median milliseconds. `body` returns the milliseconds it wants counted (so it can exclude setup).
    static func median(_ count: Int = repeats, _ body: () throws -> Double) rethrows -> Double {
        var samples: [Double] = []
        var total = 0.0
        while samples.count < count {
            let s = try body()
            samples.append(s)
            total += s / 1000
            if total > repeatTimeLimit { break }
        }
        return percentile(samples, 0.5)
    }

    /// Nearest-rank percentile (`q` in 0…1); the median of an even count is the upper middle.
    static func percentile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        if q == 0.5 {
            let n = sorted.count
            return n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
        }
        let rank = Int((q * Double(sorted.count)).rounded(.up)) - 1
        return sorted[min(max(rank, 0), sorted.count - 1)]
    }

    /// Waits for all GPU work submitted so far on the shared queue.
    static func fence() {
        guard let cb = MetalContext.shared.queue.makeCommandBuffer() else { return }
        cb.commit()
        cb.waitUntilCompleted()
    }

    /// Compiles shaders and creates pipelines once so the first measured frame doesn't include
    /// one-time app-launch work.
    static func warmUpMetal(format: PixelFormat) throws -> Double {
        try time {
            var d = Document(size: IntSize(width: 512, height: 512), pixelFormat: format, background: .white)
            d.layers.append(Layer.pixels("Warm", buffer: PixelBuffer(width: 64, height: 64, fill: .black), format: format))
            let c = Compositor()
            _ = try c.render(d)
            try c.renderViewportFrame(d, viewport: Viewport.fit(d.size, in: CGSize(width: 400, height: 300)),
                                      viewSize: CGSize(width: 400, height: 300), dirty: nil)
            _ = try c.thumbnail(d, maxDimension: 128)
            fence()
        }
    }

    // MARK: Memory

    static func vmInfo() -> task_vm_info_data_t {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return info
    }
    /// Physical footprint (what Activity Monitor's "Memory" column shows), including GPU allocations.
    static func footprintMB() -> Double { Double(vmInfo().phys_footprint) / 1_048_576 }
    static func peakFootprintMB() -> Double { Double(vmInfo().ledger_phys_footprint_peak) / 1_048_576 }

    static func fileMB(_ url: URL) -> Double {
        Double((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0) / 1_048_576
    }

    /// CPU-side pixel memory the documents hold: tile storages and mask buffers, each shared storage
    /// counted once across all `documents` (so history entries only add what they don't share).
    static func pixelMB(_ documents: [Document]) -> Double {
        var seen = Set<ObjectIdentifier>()
        var masks = Set<UnsafeRawPointer>()
        var bytes = 0
        for d in documents {
            for l in d.allLayers {
                if let r = l.raster {
                    for t in r.surface.tiles.values where seen.insert(ObjectIdentifier(t.storage)).inserted {
                        bytes += t.storage.byteCount
                    }
                }
                if let mask = l.mask {
                    func countMask<T>(_ samples: [T]) {
                        samples.withUnsafeBytes { raw in
                            if let base = raw.baseAddress, masks.insert(base).inserted { bytes += raw.count }
                        }
                    }
                    if let words = mask.wordBuffer { countMask(words.data) }
                    else { countMask(mask.buffer.data) }
                }
            }
        }
        return Double(bytes) / 1_048_576
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
