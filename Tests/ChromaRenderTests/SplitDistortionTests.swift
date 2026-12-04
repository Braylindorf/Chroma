import ChromaCore
import Foundation
import Testing
import Synchronization
import simd
@testable import ChromaRender

@Suite struct SplitDistortionTests {
    static let size = IntSize(width: 69, height: 57)
    static let filters: [Filter] = [
        .twirl(angle: 190), .pinch(amount: -81), .spherize(amount: 75),
        .radialBlur(amount: 60, zoom: false, center: CGPoint(x: 32.5 / 69, y: 31.5 / 57)),
        .radialBlur(amount: -50, zoom: true, center: CGPoint(x: 31.5 / 69, y: 32.5 / 57)),
        .wave(wavelength: 17, amplitude: 5000), .ripple(amount: 90_000, size: 2),
        .offset(dx: 31, dy: -37, wrap: true), .offset(dx: -23, dy: 31, wrap: false),
    ]

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f])
    func matchesWholeSourceWithOffsetSelectionAndTransparency(_ format: PixelFormat) throws {
        let offset = IntPoint(x: -2, y: 3)
        let source = IntRect(origin: offset, size: Self.size)
        let check = IntRect(size: Self.size).union(source)
        let colors = (0..<source.area).map { i -> SIMD4<Float> in
            let x = i % source.width, y = i / source.width
            let alpha: Float = (x / 3 + y / 5).isMultiple(of: 7) ? 0 : Float((x + y) % 3 + 2) / 4
            let red = Float((x + 2 * y) % 19) / 21
            let green = Float((2 * x + y) % 13) / 15
            return format == .rgba32f ? SIMD4((2 + red) * alpha, (-1 - green) * alpha, red * alpha, alpha)
                : SIMD4(red * alpha, green * alpha, 0.25 * alpha, alpha)
        }
        var raster = RasterContent(format: format, at: offset)
        if format == .rgba32f { raster.writeFloatPixels(colors, in: source, selection: nil) }
        else {
            let buffer = PixelBuffer(width: source.width, height: source.height, data: colors.flatMap {
                [Float16($0.x), Float16($0.y), Float16($0.z), Float16($0.w)]
            })
            raster.write(buffer, atDocument: offset)
        }
        let whole = FilterEngine(), split = FilterEngine(tileLimit: 16)
        var cover = GrayBuffer(size: Self.size, value: 179)
        for y in 0..<Self.size.height { cover[32, y] = 0 }
        let selection = Selection(mask: cover)

        for filter in Self.filters {
            for selected in [nil, selection] {
                var expected = raster, actual = raster
                try whole.apply(filter, to: &expected, canvas: Self.size, selection: selected)
                try split.apply(filter, to: &actual, canvas: Self.size, selection: selected)
                if format == .rgba16u {
                    var difference = 0
                    for y in check.minY..<check.maxY {
                        for x in check.minX..<check.maxX {
                            let p = IntPoint(x: x, y: y)
                            let a = SIMD4<Int32>(clamping: expected.exact16Pixel(at: p) ?? .zero)
                            let b = SIMD4<Int32>(clamping: actual.exact16Pixel(at: p) ?? .zero)
                            difference = max(difference, Int(simd_reduce_max(simd_abs(a &- b))))
                        }
                    }
                    #expect(difference <= 8, "\(filter.kind), selection \(selected != nil), max word difference \(difference)")
                } else {
                    func pixels(_ raster: RasterContent) -> [SIMD4<Float>] {
                        if format == .rgba32f { return raster.readFloatPixels(in: check) }
                        let region = raster.read(documentRect: check)
                        return (0..<check.area).map { region.pixel($0 % check.width, $0 / check.width) }
                    }
                    let a = pixels(expected), b = pixels(actual)
                    let difference = zip(a, b).reduce(Float(0)) { max($0, simd_reduce_max(simd_abs($1.0 - $1.1))) }
                    let tolerance: Float = format == .rgba32f ? 0.000025 : (format == .rgba16f ? 0.0005 : 0.004)
                    #expect(difference <= tolerance, "\(filter.kind), selection \(selected != nil), max difference \(difference)")
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func oversizedRasterCompletesGPURegionsAndCancelsWithoutPublishing(_ vertical: Bool) async throws {
        let size = vertical ? IntSize(width: 12, height: 17_000) : IntSize(width: 17_000, height: 12)
        let stripe = vertical ? PixelBuffer(width: 12, height: 3, fill: .white) : PixelBuffer(width: 3, height: 12, fill: .white)
        let origin = vertical ? IntPoint(x: 0, y: 200) : IntPoint(x: 200, y: 0)
        var raster = RasterContent(format: .rgba8)
        raster.write(stripe, atDocument: origin)
        let revision = raster.surface.storageRevision
        let completed = Mutex(0)
        let engine = FilterEngine(tileLimit: 16_384, splitRegionRendered: { completed.withLock { $0 += 1 } })
        let center = vertical ? CGPoint(x: 0.5, y: 0.4) : CGPoint(x: 0.4, y: 0.5)
        let filter = Filter.radialBlur(amount: 35, zoom: true, center: center)
        var edited = raster
        try engine.apply(filter, to: &edited, canvas: size, selection: nil)
        #expect(completed.withLock { $0 } > 1)
        #expect(edited.pixel(atDocument: origin) != raster.pixel(atDocument: origin))

        let finishedBeforeCancellation = Mutex(0)
        let cancelled = FilterEngine(tileLimit: 16_384, splitRegionRendered: {
            finishedBeforeCancellation.withLock { $0 += 1 }
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let original = raster
        let task = Task.detached {
            var candidate = original
            #expect(throws: CancellationError.self) {
                try cancelled.apply(filter, to: &candidate, canvas: size, selection: nil)
            }
            return candidate.surface.storageRevision
        }
        #expect(await task.value == revision)
        #expect(finishedBeforeCancellation.withLock { $0 } == 1)
    }

    /// Taps between an empty page and the tile beside it blend the two.
    @Test(arguments: [false, true])
    func edgesAgainstEmptyPagesStaySmooth(_ vertical: Bool) throws {
        let size = vertical ? IntSize(width: 24, height: 300) : IntSize(width: 300, height: 24)
        let stored = vertical ? IntRect(x: 0, y: Tile.size, width: 24, height: 40) : IntRect(x: Tile.size, y: 0, width: 40, height: 24)
        var raster = RasterContent(format: .rgba16f)
        raster.write(PixelBuffer(width: stored.width, height: stored.height, fill: .white), atDocument: stored.origin)
        for filter in [Filter.twirl(angle: 40), .radialBlur(amount: 30, zoom: true, center: CGPoint(x: 0.5, y: 0.5))] {
            var expected = raster, actual = raster
            try FilterEngine().apply(filter, to: &expected, canvas: size, selection: nil)
            try FilterEngine(tileLimit: 16).apply(filter, to: &actual, canvas: size, selection: nil)
            let a = expected.read(documentRect: IntRect(size: size)), b = actual.read(documentRect: IntRect(size: size))
            let difference = (0..<size.area).reduce(Float(0)) {
                max($0, abs(a.pixel($1 % size.width, $1 / size.width).w - b.pixel($1 % size.width, $1 / size.width).w))
            }
            #expect(difference <= 0.002, "\(filter.kind) \(difference)")
        }
    }

    @Test(arguments: [false, true])
    func masksMatchWholeSource(_ word: Bool) throws {
        let size = IntSize(width: 61, height: 49)
        var mask = LayerMask(size: size, fill: 87, origin: IntPoint(x: -3, y: 4))
        var codes = GrayMask16(size: size, value: 0)
        for y in 0..<size.height {
            for x in 0..<size.width {
                mask.buffer[x, y] = UInt8((x * 13 + y * 31) % 256)
                codes.data[y * size.width + x] = UInt16((x * 2003 + y * 4159) % 65536)
            }
        }
        if word { mask.setWordBuffer(codes) }
        let selection = Selection(mask: GrayBuffer(size: Self.size, value: 201))
        let whole = FilterEngine(), split = FilterEngine(tileLimit: 16)
        for filter in Self.filters {
            var expected = mask, actual = mask
            #expect(try whole.apply(filter, to: &expected, canvas: Self.size, selection: selection))
            #expect(try split.apply(filter, to: &actual, canvas: Self.size, selection: selection))
            #expect(expected.origin == actual.origin && expected.size == actual.size)
            var difference = 0
            for y in 0..<Self.size.height {
                for x in 0..<Self.size.width {
                    let p = IntPoint(x: x, y: y)
                    difference = max(difference, abs(Int(expected.code(atDocument: p)) - Int(actual.code(atDocument: p))))
                }
            }
            #expect(difference <= (word ? 4 : 257), "\(filter.kind), max mask word difference \(difference)")
        }
    }
}
