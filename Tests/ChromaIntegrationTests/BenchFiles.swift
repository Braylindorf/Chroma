import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import Foundation
import Metal
import Synchronization
import Testing

extension Bench {
    /// Samples physical footprint during each timed file operation. Report the highest
    /// observed growth among repeats, since a subsequent run may reuse already-resident pages.
    static func fileOperation(_ name: String, excluding renderWait: (() -> Double)? = nil,
                              _ body: () throws -> Void) rethrows {
        var peak = 0.0
        var fileTimes: [Double] = []
        let elapsed = try median {
            let sampler = FileFootprintSampler()
            defer { peak = max(peak, sampler.finish()) }
            let total = try time(body)
            fileTimes.append(max(0, total - (renderWait?() ?? 0)))
            return total
        }
        report("\(name)_ms", percentile(fileTimes, 0.5))
        report("\(name)_peak_mb", peak)
        if renderWait != nil { report("\(name)_total_ms", elapsed) }
    }
}

final class FileFootprintSampler: Sendable {
    private let start = Bench.footprintMB()
    private let stop = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)
    private let peak = Mutex(0.0)

    init() {
        DispatchQueue.global(qos: .utility).async { [self] in
            var high = start
            repeat {
                high = max(high, Bench.footprintMB())
            } while stop.wait(timeout: .now() + .milliseconds(1)) == .timedOut
            peak.withLock { $0 = high }
            finished.signal()
        }
    }

    func finish() -> Double {
        let end = Bench.footprintMB()
        stop.signal()
        finished.wait()
        return max(end, peak.withLock { $0 }) - start
    }
}


/// Keeps the legacy PNG encode timing comparable by excluding time spent waiting for composite rows.
/// The total timing and peak include rendering and encoding together as the app does.
final class TimedExportSource: CompositeBandSource {
    private let source: any CompositeBandSource
    private(set) var waitMilliseconds = 0.0
    var size: IntSize { source.size }
    var materializedPixels: PixelBuffer? { source.materializedPixels }

    init(_ source: any CompositeBandSource) { self.source = source }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        let start = ContinuousClock.now
        try source.withBand(containing: row) { band in
            waitMilliseconds += Bench.ms(since: start)
            try consume(band)
        }
    }
}

@Suite(.serialized) struct CompositeExportTests {
    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "Metal is unavailable"),
          arguments: [PixelFormat.rgba8, .rgba16f], [1920, 2953])
    func matchesFullCompositeAcrossChunkAndBandBoundaries(format: PixelFormat, width: Int) throws {
        let size = IntSize(width: width, height: 1043)
        let sizeOfLayer = IntSize(width: 180, height: 580)
        let fill = RGBA(r: 0.24, g: 0.81, b: 0.37, a: 0.63)
        let pixels = PixelBuffer(width: sizeOfLayer.width, height: sizeOfLayer.height, fill: fill)
        let origin = IntPoint(x: width == 2953 ? 1960 : 900, y: 450)
        var layer = Layer.pixels("Styled", buffer: pixels, at: origin, format: format)
        var style = LayerStyle()
        var shadow = DropShadowEffect()
        shadow.size = 35
        shadow.distance = 28
        style.dropShadow = shadow
        layer.style = style
        layer.mask = LayerMask(size: sizeOfLayer, fill: 190, origin: origin)
        let group = Layer(name: "Isolated", content: .group(GroupContent(children: [layer])))
        let doc = Document(size: size, pixelFormat: format,
                           layers: [group, Layer(name: "Invert", content: .adjustment(.invert))])
        let expected = Compositor().flatten(doc)
        try #require(expected.size == size)

        let source = try Compositor.exportSource(for: doc)
        #expect((source.materializedPixels == nil) == (width == 2953))
        // Visit the tail first, then restart and cross both reuse boundaries.
        try source.withBand(containing: size.height - 1) { #expect($0.rows.contains(size.height - 1)) }
        try expected.data.withUnsafeBufferPointer { flat in
            let base = try #require(flat.baseAddress)
            var y = 0
            while y < size.height {
                try source.withBand(containing: y) { band in
                    let identical = band.rows.allSatisfy { row in
                        memcmp(band.row(row), base + row * size.width * 4, expected.bytesPerRow) == 0
                    }
                    #expect(identical, "rows \(band.rows)")
                    y = band.rows.upperBound
                }
            }
        }
    }
}
