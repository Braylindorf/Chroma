import ChromaCore
import ChromaIO
import ChromaRender
import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing

/// CHROMA_IO_BENCH=import selects a system photo, or override it with CHROMA_IO_IMAGE.
/// CHROMA_IO_BENCH=native|psd and CHROMA_BENCH=simple|medium|complex measure save stages
/// in isolation from GPU painting, undo, and the process-wide high-water mark.
@MainActor
@Suite(.serialized) struct IOPerfBenchmarks {
    nonisolated static let mode = ProcessInfo.processInfo.environment["CHROMA_IO_BENCH"]

    @Test(.enabled(if: mode == "import")) func opensRealImage() throws {
        let defaultURL = URL(fileURLWithPath: "/System/Library/Desktop Pictures/Sonoma.heic")
        let url = ProcessInfo.processInfo.environment["CHROMA_IO_IMAGE"].map { URL(fileURLWithPath: $0) } ?? defaultURL
        let time = ContinuousClock.now
        let doc = try DocumentIO.read(from: url)
        #expect(!doc.size.isEmpty)
        #expect(doc.activeLayer?.raster?.surface.isEmpty == false)
        print("IOBENCH image=\(url.lastPathComponent) size=\(doc.size) format=\(doc.pixelFormat.rawValue) open_ms=\(ms(since: time))")
    }

    @Test(.enabled(if: mode == "native" || mode == "psd")) func measuresSaveAndOpen() throws {
        let mode = Self.mode ?? "native"
        let kind = ResourceBenchmarks.size ?? "simple"
        let doc = ResourceBenchmarks.makeProject(kind)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("io-perf-\(UUID()).\(mode == "psd" ? "psd" : "chroma")")
        defer { try? FileManager.default.removeItem(at: url) }
        let flat = mode == "psd" ? Compositor().flatten(doc) : nil
        let baseline = Self.footprint()
        let queue = DispatchQueue(label: "Chroma.IOPerf.memory")
        let peak = Mutex(baseline)
        let sampler = DispatchSource.makeTimerSource(queue: queue)
        sampler.schedule(deadline: .now(), repeating: .milliseconds(2))
        sampler.setEventHandler { @Sendable in peak.withLock { $0 = max($0, Self.footprint()) } }
        sampler.resume()
        defer { sampler.cancel() }

        var time = ContinuousClock.now
        if let flat {
            var options = ExportOptions()
            options.sixteenBit = doc.bitDepth == .sixteen
            try DocumentIO.writePSD(doc, flattened: flat, options: options, to: url)
        } else {
            try DocumentIO.writeNative(doc, to: url)
        }
        let save = ms(since: time)
        sampler.cancel()
        queue.sync {}
        let extra = Double(peak.withLock { max($0, Self.footprint()) } - baseline) / 1_048_576
        let length = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        time = .now
        let restored = try DocumentIO.read(from: url)
        let open = ms(since: time)
        #expect(restored.size == doc.size)
        #expect(restored.pixelFormat == doc.bitDepth.pixelFormat)
        print("IOBENCH \(kind) \(doc.pixelFormat.rawValue) mode=\(mode) save_ms=\(save) open_ms=\(open) file_mib=\(Double(length) / 1_048_576) extra_mib=\(extra)")
    }

    private func ms(since time: ContinuousClock.Instant) -> Double {
        let d = (ContinuousClock.now - time).components
        return Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15
    }

    private nonisolated static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        precondition(status == KERN_SUCCESS, "Cannot sample task memory")
        return info.phys_footprint
    }
}
