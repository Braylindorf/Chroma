import ChromaCore
import ChromaRender
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite(.serialized) struct Exact16ComputedEditTests {
    private let size = IntSize(width: 64, height: 32)
    private let coord = TileCoord(x: 0, y: 0)

    @Test func gradientInterpolatesStopsAndRestoresAnUnchangedFinalPreview() throws {
        let session = session { _ in SIMD4(183, 15011, 33017, 24001) }
        let p = IntPoint(x: 4, y: 8)
        let neighbor = IntPoint(x: 5, y: 8)
        let original = try #require(session.document.activeLayer?.raster)
        var selection = GrayBuffer(size: size)
        selection[p.x, p.y] = 173
        session.setSelection(Selection(mask: selection), name: "Select")
        session.setActiveTool(.gradient)
        #expect(session.observedToolUnavailableReason(.gradient) == nil)
        session.options.paint.gradientBlendMode = .normal
        session.options.paint.gradientPreset = .custom
        session.options.paint.gradientDither = false
        session.options.paint.gradientOpacity = 0.75
        let front = RGBA(r: 0.27191, g: 0.81131, b: 0.53153, a: 0.42123)
        let clear = RGBA(r: 0.90023, g: 0.14141, b: 0.31313, a: 0)
        session.options.paint.customGradient = Gradient(stops: [
            .init(location: 0, color: front, midpoint: 0.31), .init(location: 1, color: clear)
        ])

        let down = ToolEvent(location: CGPoint(x: 0.5, y: 8.5))
        let across = ToolEvent(location: CGPoint(x: 8.5, y: 8.5))
        let short = ToolEvent(location: CGPoint(x: 2.5, y: 8.5))
        let tool = session.activeTool
        let initialEntry = session.history.current.id
        tool.mouseDown(down, session)
        tool.mouseDragged(across, session)
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: p) != original.exact16Pixel(at: p))
        tool.mouseUp(short, session)
        session.endPendingToolEdits()
        #expect(session.history.current.id == initialEntry)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === original.surface.tiles[coord]?.storage)

        tool.mouseDown(down, session)
        tool.mouseUp(across, session)
        session.endPendingToolEdits()
        let baseline = SIMD4<Double>(try #require(original.exact16Pixel(at: p))) / 65535
        let u = 0.5 + 0.5 * (0.5 - 0.31) / (1 - 0.31)
        let a = SIMD4<Double>(front.simd), b = SIMD4<Double>(clear.simd)
        let source = a + (b - a) * u
        let alpha = source.w * 0.75 * 173 / 255
        let expected = associated(source, alpha: alpha) + associated(baseline, alpha: baseline.w) * (1 - alpha)
        compare(try #require(session.document.activeLayer?.raster?.exact16Pixel(at: p)), expected: expected)
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: neighbor) == original.exact16Pixel(at: neighbor))
    }

    @Test func invertUsesStraightColorAndByteSelectionWeights() throws {
        let target = IntPoint(x: 12, y: 11)
        let hidden = IntPoint(x: 12, y: 10)
        let original = SIMD4<UInt16>(1909, 51127, 45781, 3)
        let invisible = SIMD4<UInt16>(103, 703, 42989, 0)
        let session = session { $0 == hidden ? invisible : original }
        var mask = GrayBuffer(size: size)
        mask[target.x, target.y] = 113
        mask[hidden.x, hidden.y] = 255
        session.setSelection(Selection(mask: mask), name: "Select")
        #expect(session.inkReason(.adjustment(.invert)) == nil)
        session.runAdjustment(.invert)
        let raster = try #require(session.document.activeLayer?.raster)
        let result = try #require(raster.exact16Pixel(at: target))
        for channel in 0..<3 {
            let old = Double(original[channel])
            let expected = Int((old + (65535 - old * 2) * 113 / 255).rounded())
            #expect(abs(Int(result[channel]) - expected) <= 1)
        }
        #expect(result.w == original.w)
        #expect(raster.exact16Pixel(at: hidden) == invisible)
        #expect(raster.exact16Pixel(at: .zero) == original)
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: target) == original)
    }

    @Test(arguments: [1.25, 9.0])
    func gaussianUsesFloat32AcrossBothAxesAndPyramid(radius: Double) throws {
        func words(_ x: Int) -> SIMD4<UInt16> {
            SIMD4(UInt16(177 + (x * 3497) % 65344), UInt16(32171 + (x * 1237) % 29000),
                  UInt16(51555 - (x * 817) % 50000), UInt16(1 + (x * 9203) % 65000))
        }
        let session = session { words($0.x) }
        let target = IntPoint(x: 31, y: 14)
        let neighbor = IntPoint(x: 32, y: 14)
        var mask = GrayBuffer(size: size)
        mask[target.x, target.y] = 113
        session.setSelection(Selection(mask: mask), name: "Select")
        #expect(session.filterReason(.gaussianBlur, observed: true) == nil)
        session.applyFilter(.gaussianBlur(radius: Float(radius)))
        let result = try #require(session.document.activeLayer?.raster)
        let original = words(target.x)
        func value(_ x: Int) -> SIMD4<Double> {
            let p = SIMD4<Double>(words(min(max(x, 0), size.width - 1))) / 65535
            return associated(p, alpha: p.w)
        }
        let scale = radius > 8 ? 2 : 1
        let s = Double(scale)
        let variance = scale == 1 ? 0 : (s * s - 1) / 12 + s * s / 6
        let sigma = sqrt(radius * radius - variance) / s
        let extent = scale == 1 ? Int(ceil(3 * sigma)) : max(1, Int(floor(3 * sigma - 1)))
        let weights = (-extent...extent).map { exp(-pow(Double($0) / sigma, 2) / 2) }
        func blur(_ x: Int) -> SIMD4<Double> {
            var total = SIMD4<Double>.zero
            for (i, weight) in weights.enumerated() {
                let at = (x + i - extent) * scale
                let source = scale == 1 ? value(at) : (value(at) + value(at + 1)) / 2
                total += source * weight
            }
            return total / weights.reduce(0, +)
        }
        let position = (Double(target.x) + 0.5) / s - 0.5
        let base = Int(floor(position))
        let fraction = position - Double(base)
        let filtered = blur(base) * (1 - fraction) + blur(base + 1) * fraction
        let expected = value(target.x) + (filtered - value(target.x)) * (113.0 / 255)
        let encoded = try #require(result.exact16Pixel(at: target))
        #expect(encoded != original)
        compare(encoded, expected: expected)
        #expect(result.exact16Pixel(at: neighbor) == words(neighbor.x))
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: target) == original)
    }

    @Test(arguments: [1.25, 9.0])
    func gaussianBandsSampleTheOriginalAcrossASelectionSeam(radius: Double) throws {
        let size = IntSize(width: 9, height: 540)
        let beforeSeam = IntPoint(x: 4, y: 504)
        let afterSeam = IntPoint(x: 4, y: 505)
        let hiddenPoint = IntPoint(x: 272, y: 19)
        let hidden = SIMD4<UInt16>(58239, 133, 61233, 0)
        func words(_ y: Int) -> SIMD4<UInt16> {
            let row = min(max(y, 0), size.height - 1)
            return SIMD4(UInt16(57217 - (row * 89) % 42000), UInt16(27 + (row * 133) % 52000),
                         UInt16(34705 + (row * 427) % 26000), UInt16((row * 643) % 35800 + 1))
        }
        var raster = RasterContent(format: .rgba16u, at: IntPoint(x: -2, y: -7))
        raster.editExact16(in: IntRect(size: size)) { p, _ in words(p.y) }
        raster.editExact16(in: IntRect(origin: hiddenPoint, size: IntSize(width: 1, height: 1))) { _, _ in hidden }
        let other = TileCoord(x: 1, y: 0)
        let untouched = try #require(raster.surface.tiles[other])
        var mask = GrayBuffer(size: size)
        mask[4, 16] = 255
        mask[beforeSeam.x, beforeSeam.y] = 255
        mask[afterSeam.x, afterSeam.y] = 101
        try FilterEngine().apply(.gaussianBlur(radius: Float(radius)), to: &raster,
                                 canvas: size, selection: Selection(mask: mask))

        let scale = radius > 8 ? 2 : 1
        let factor = Double(scale)
        let variance = scale == 1 ? 0 : (factor * factor - 1) / 12 + factor * factor / 6
        let sigma = sqrt(radius * radius - variance) / factor
        let extent = scale == 1 ? Int(ceil(3 * sigma)) : Int(floor(3 * sigma - 1))
        let weights = (-extent...extent).map { exp(-0.5 * pow(Double($0) / sigma, 2)) }
        func associatedAt(_ y: Int) -> SIMD4<Double> {
            let sample = SIMD4<Double>(words(y)) / 65535
            return associated(sample, alpha: sample.w)
        }
        func axis(_ center: Int) -> SIMD4<Double> {
            var sum = SIMD4<Double>.zero
            for (tap, weight) in zip(-extent...extent, weights) {
                let y = (center + tap) * scale
                let sample = scale == 1 ? associatedAt(y) : (associatedAt(y) + associatedAt(y + 1)) / 2
                sum += sample * weight
            }
            return sum / weights.reduce(0, +)
        }
        for point in [beforeSeam, afterSeam] {
            let source = (Double(point.y) + 0.5) / factor - 0.5
            let y = Int(floor(source))
            let fraction = source - Double(y)
            let blurred = axis(y) * (1 - fraction) + axis(y + 1) * fraction
            let original = associatedAt(point.y)
            let expected = original + (blurred - original) * (Double(mask[point.x, point.y]) / 255)
            let actual = try #require(raster.exact16Pixel(at: point))
            compare(actual, expected: expected)
            #expect(raster.exact16Pixel(at: IntPoint(x: point.x + 1, y: point.y)) == words(point.y))
        }
        #expect(raster.exact16Pixel(at: hiddenPoint) == hidden)
        #expect(raster.surface.tiles[other]?.storage === untouched.storage)
        #expect(raster.surface.tiles[other]?.version == untouched.version)
    }

    private func compare(_ actual: SIMD4<UInt16>, expected: SIMD4<Double>) {
        let straight = SIMD4(expected.x / expected.w, expected.y / expected.w, expected.z / expected.w, expected.w)
        for c in 0..<4 {
            let code = Int((min(max(straight[c], 0), 1) * 65535).rounded())
            #expect(abs(Int(actual[c]) - code) <= 1)
        }
    }

    private func associated(_ color: SIMD4<Double>, alpha: Double) -> SIMD4<Double> {
        SIMD4(color.x * alpha, color.y * alpha, color.z * alpha, alpha)
    }

    private func session(_ makeWord: (IntPoint) -> SIMD4<UInt16>) -> EditorSession {
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { point, _ in makeWord(point) }
        let layer = Layer(name: "Exact", content: .pixels(raster))
        let document = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        return EditorSession(document: document, name: "Exact", app: AppModel())
    }
}
