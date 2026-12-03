import ChromaCore
import ChromaTools
import CoreGraphics
import Foundation
@testable import ChromaUI
import Testing

/// Scalar reference in document coordinates, including the footprint rule at transformed edges.
enum Exact16ResamplingReference {
    static func sample(_ destination: IntPoint, from rect: IntRect, interpolation: Interpolation, area: Bool = false,
                       inverse: (Double, Double) -> CGPoint, read: (Int, Int) -> SIMD4<Double>) -> SIMD4<Double> {
        let dx = Double(destination.x), dy = Double(destination.y)
        let first = inverse(dx, dy), last = inverse(dx + 1, dy + 1)
        func inside(_ p: CGPoint) -> Bool {
            p.x >= Double(rect.minX) && p.x < Double(rect.maxX) && p.y >= Double(rect.minY) && p.y < Double(rect.maxY)
        }
        if area {
            let footprint = (last.x - first.x) * (last.y - first.y)
            var sum = SIMD4<Double>.zero
            for sy in rect.minY..<rect.maxY {
                let y = Double(sy)
                let height = max(0, min(last.y, y + 1) - max(first.y, y))
                for sx in rect.minX..<rect.maxX {
                    let x = Double(sx)
                    let width = max(0, min(last.x, x + 1) - max(first.x, x))
                    sum += read(sx, sy) * (width * height / footprint)
                }
            }
            return sum
        }
        var point = inverse(dx + 0.5, dy + 0.5)
        var coverage = 1.0
        if ![first, last, inverse(dx + 1, dy), inverse(dx, dy + 1)].allSatisfy(inside) {
            let covered = (0..<16).map { index in
                inverse(dx + (Double(index % 4) + 0.5) / 4, dy + (Double(index / 4) + 0.5) / 4)
            }.filter(inside)
            guard !covered.isEmpty else { return .zero }
            point = CGPoint(x: covered.map(\.x).reduce(0, +) / Double(covered.count),
                            y: covered.map(\.y).reduce(0, +) / Double(covered.count))
            coverage = Double(covered.count) / 16
        }
        func edge(_ x: Int, _ y: Int) -> SIMD4<Double> {
            read(min(max(x, rect.minX), rect.maxX - 1), min(max(y, rect.minY), rect.maxY - 1))
        }
        if interpolation == .nearestNeighbor {
            return edge(Int(floor(point.x)), Int(floor(point.y))) * coverage
        }
        let x = Int(floor(point.x - 0.5)), y = Int(floor(point.y - 0.5))
        func weight(_ distance: Double) -> Double {
            let t = abs(distance)
            if interpolation == .bilinear { return max(0, 1 - t) }
            if t <= 1 { return 1 - 2.5 * pow(t, 2) + 1.5 * pow(t, 3) }
            if t < 2 { return -0.5 * (t - 1) * pow(t - 2, 2) }
            return 0
        }
        let offsets = interpolation == .bilinear ? 0...1 : -1...2
        var result = SIMD4<Double>.zero
        var lo = [Double](repeating: .infinity, count: 4)
        var hi = [Double](repeating: -.infinity, count: 4)
        for j in offsets {
            for i in offsets {
                let value = edge(x + i, y + j)
                result += value * (weight(point.x - Double(x + i) - 0.5) * weight(point.y - Double(y + j) - 0.5))
                for c in 0..<4 { lo[c] = min(lo[c], value[c]); hi[c] = max(hi[c], value[c]) }
            }
        }
        if interpolation == .bicubic {
            for c in 0..<4 { result[c] = min(hi[c], max(lo[c], result[c])) }
        }
        return result * coverage
    }

    static func associated(_ words: SIMD4<UInt16>) -> SIMD4<Double> {
        let alpha = Double(words.w) / 65535
        return SIMD4(Double(words.x) * alpha / 65535, Double(words.y) * alpha / 65535,
                     Double(words.z) * alpha / 65535, alpha)
    }

    static func code(_ value: Double) -> UInt16 {
        UInt16((min(1, max(0, value)) * 65535).rounded())
    }

    static func encoded(_ value: SIMD4<Double>) -> SIMD4<UInt16> {
        let alpha = code(value.w)
        guard alpha > 0 else { return .zero }
        return SIMD4(code(value.x / value.w), code(value.y / value.w), code(value.z / value.w), alpha)
    }
}

@MainActor @Suite struct Exact16ResamplingTests {
    private typealias Reference = Exact16ResamplingReference
    private let source = IntRect(x: -2, y: 1, width: 12, height: 9)
    private let maskRect = IntRect(x: 2, y: 2, width: 6, height: 5)

    @Test(arguments: [Interpolation.nearestNeighbor, .bilinear, .bicubic], [false, true])
    func imageSizeResamplesWordsAndPreservesHistory(method: Interpolation, down: Bool) throws {
        let session = fixture()
        let before = try #require(session.document.activeLayer?.raster)
        let mask = try #require(session.document.activeLayer?.mask)
        let oldSize = session.document.size
        let size = down ? IntSize(width: 7, height: 6) : IntSize(width: 29, height: 24)
        let sx = Double(size.width) / Double(oldSize.width), sy = Double(size.height) / Double(oldSize.height)
        let inverse = { (x: Double, y: Double) in CGPoint(x: x / sx, y: y / sy) }
        #expect(session.inkReason(.imageSize) == nil)
        session.activeDialog = .imageSize
        #expect(session.activeDialog == .imageSize)
        session.resizeImage(to: oldSize, interpolation: method, resolution: 144)
        #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)]?.storage ===
                before.surface.tiles[.init(x: 0, y: 0)]?.storage)
        #expect(session.document.activeLayer?.mask?.revision == mask.revision)
        session.resizeImage(to: size, interpolation: method, resolution: 300)
        let after = try #require(session.document.activeLayer?.raster)
        let afterMask = try #require(session.document.activeLayer?.mask)
        #expect(session.document.size == size)
        #expect(session.document.resolution == 300)
        #expect(after.surface.format == .rgba16u)
        let affine = CGAffineTransform(scaleX: sx, y: sy)
        #expect(after.declaredExtent?.offset(by: after.offset) == IntRect(enclosing: source.cgRect.applying(affine)))
        let mapped = IntRect(enclosing: source.cgRect.applying(affine))
        let area = method == .bicubic && down
        for y in mapped.minY..<mapped.maxY {
            for x in mapped.minX..<mapped.maxX {
                let point = IntPoint(x: x, y: y)
                var nearest = SIMD4<UInt16>.zero
                let value = Reference.sample(point, from: source, interpolation: method, area: area, inverse: inverse) { x, y in
                    nearest = before.exact16Pixel(at: IntPoint(x: x, y: y)) ?? .zero
                    return Reference.associated(nearest)
                }
                let expected = method == .nearestNeighbor
                    ? SIMD4(nearest.x, nearest.y, nearest.z, Reference.code(value.w)) : Reference.encoded(value)
                try compare(after.exact16Pixel(at: point), expected: expected, at: point)
            }
        }
        #expect(after.exact16Pixel(at: .init(x: mapped.maxX, y: mapped.minY)) == .zero)
        #expect(afterMask.identity == mask.identity)
        let maskBounds = IntRect(enclosing: maskRect.cgRect.applying(affine))
        #expect(afterMask.wordBuffer != nil)
        #expect(afterMask.origin == maskBounds.origin)
        for y in maskBounds.minY..<maskBounds.maxY {
            for x in maskBounds.minX..<maskBounds.maxX {
                let point = IntPoint(x: x, y: y)
                let value = Reference.sample(point, from: maskRect, interpolation: method, area: area, inverse: inverse) { x, y in
                    SIMD4(Double(mask.code(atDocument: IntPoint(x: x, y: y))) / 65535, 0, 0, 1)
                }
                let expected = Reference.code(value.x + Double(mask.defaultValue) / 255 * (1 - value.w))
                #expect(abs(Int(afterMask.code(atDocument: point)) - Int(expected)) <= 1)
            }
        }
        session.undo()
        #expect(session.document.activeLayer?.mask?.wordBuffer == mask.wordBuffer)
        #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)]?.storage ===
                before.surface.tiles[.init(x: 0, y: 0)]?.storage)
        session.redo()
        #expect(session.document.activeLayer?.mask?.wordBuffer == afterMask.wordBuffer)
        #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)]?.storage ===
                after.surface.tiles[.init(x: 0, y: 0)]?.storage)
    }

    @Test func imageSizeWaitsForPendingBrush() throws {
        let session = fixture(canvas: .init(width: 1200, height: 1000))
        session.setActiveTool(.brush)
        session.options.paint.brush.diameter = 2
        session.options.paint.brush.hardness = 1
        session.app.foregroundColor = .white
        let event = ToolEvent(location: CGPoint(x: 11.5, y: 7.5))
        let tool = session.activeTool
        tool.mouseDown(event, session)
        tool.mouseUp(event, session)
        try #require(tool.hasPendingState)
        let old = session.document.size
        session.resizeImage(to: .init(width: old.width * 2, height: old.height * 2), interpolation: .nearestNeighbor, resolution: 72)
        #expect(!tool.hasPendingState)
        #expect(session.history.entries.count == 3)
        let resized = try #require(session.document.activeLayer?.raster)
        let copied = try #require(resized.exact16Pixel(at: .init(x: 22, y: 14)))
        #expect(copied.w > 0)
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: .init(x: 11, y: 7)) == copied)
    }

    @Test func bicubicTransformResolvesWordPrecisionAtLargeOffsets() throws {
        let source = IntRect(x: 6201, y: -4403, width: 281, height: 273)
        var raster = RasterContent(format: .rgba16u, at: source.origin)
        raster.editExact16(in: source) { p, _ in
            let x = p.x - source.x, y = p.y - source.y
            let alpha: UInt16 = switch (x * 13 + y * 7) % 7 {
            case 0: 0
            case 1: 1
            case 2: 5
            case 3: 65_535
            default: UInt16(truncatingIfNeeded: x * 719 + y * 1543)
            }
            return SIMD4(UInt16(truncatingIfNeeded: x * 451 + y * 32771),
                         UInt16(truncatingIfNeeded: x * 32789 + y * 1187),
                         UInt16(truncatingIfNeeded: x * 1567 + y * 1933), alpha)
        }
        let t = CGAffineTransform(a: 1.137, b: 0.29, c: -0.24, d: 1.108, tx: -31.19, ty: 5.83)
        let inverse = t.inverted()
        let r = source.cgRect
        let quad = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                    CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)].map { $0.applying(t) }
        let output = ImageOps.transform(raster, sourceRect: source, to: quad, interpolation: .bicubic)
        let bounds = IntRect(enclosing: r.applying(t))
        for y in stride(from: bounds.minY, to: bounds.maxY, by: 7) {
            for x in stride(from: bounds.minX, to: bounds.maxX, by: 5) {
                let p = IntPoint(x: x, y: y)
                let expected = Reference.sample(p, from: source, interpolation: .bicubic, inverse: {
                    CGPoint(x: $0, y: $1).applying(inverse)
                }) { sx, sy in
                    Reference.associated(raster.exact16Pixel(at: .init(x: sx, y: sy)) ?? .zero)
                }
                try compare(output.exact16Pixel(at: p), expected: Reference.encoded(expected), at: p)
            }
        }
    }

    @Test func oversizedWordMaskRefusesTheEntireResize() throws {
        let session = fixture()
        let baseline = try #require(session.document.activeLayer?.raster)
        let mask = try #require(session.document.activeLayer?.mask)
        let entry = session.history.current.id
        let size = session.document.size
        let resolution = session.document.resolution
        session.resizeImage(to: .init(width: 300_000, height: 300_000), interpolation: .bilinear, resolution: 300)
        #expect(session.history.current.id == entry)
        #expect(session.document.size == size)
        #expect(session.document.resolution == resolution)
        #expect(session.document.activeLayer?.mask?.revision == mask.revision)
        let coord = TileCoord(x: 0, y: 0)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === baseline.surface.tiles[coord]?.storage)
    }

    @Test(arguments: [false, true])
    func arbitraryRotationResamplesExactPlanes(straightenLayer: Bool) throws {
        let session = fixture()
        let before = try #require(session.document.activeLayer?.raster)
        let mask = try #require(session.document.activeLayer?.mask)
        let oldSize = session.document.size
        let angle = straightenLayer ? -atan2(3.0, 8.0) : 31.0 * .pi / 180
        let sine = sin(angle), cosine = cos(angle)
        let from: CGPoint
        let to: CGPoint
        session.options.selection.interpolation = .bilinear
        if straightenLayer {
            from = CGPoint(x: source.cgRect.midX, y: source.cgRect.midY)
            to = from
            session.setActiveTool(.ruler)
            let start = ToolEvent(location: CGPoint(x: 3, y: 4))
            let end = ToolEvent(location: CGPoint(x: 11, y: 7))
            session.activeTool.mouseDown(start, session)
            session.activeTool.mouseDragged(end, session)
            session.activeTool.mouseUp(end, session)
            try #require(session.straightenLayerUnavailableReason == nil)
            session.straightenActiveLayer()
        } else {
            let width = Double(oldSize.width), height = Double(oldSize.height)
            from = CGPoint(x: width / 2, y: height / 2)
            to = CGPoint(x: ceil(width * abs(cosine) + height * abs(sine)) / 2,
                         y: ceil(width * abs(sine) + height * abs(cosine)) / 2)
            #expect(session.inkReason(.rotate) == nil)
            session.activeDialog = .rotateCanvas
            #expect(session.activeDialog == .rotateCanvas)
            session.rotateCanvas(.arbitrary(degrees: 31))
            #expect(session.document.size == .init(width: Int(2 * to.x), height: Int(2 * to.y)))
        }
        let inverse = { (x: Double, y: Double) in
            CGPoint(x: from.x + (x - to.x) * cosine + (y - to.y) * sine,
                    y: from.y - (x - to.x) * sine + (y - to.y) * cosine)
        }
        let after = try #require(session.document.activeLayer?.raster)
        let afterMask = try #require(session.document.activeLayer?.mask)
        let bounds = try #require(after.declaredExtent?.offset(by: after.offset))
        for y in (bounds.minY - 1)...bounds.maxY {
            for x in (bounds.minX - 1)...bounds.maxX {
                let point = IntPoint(x: x, y: y)
                let result = Reference.sample(point, from: source, interpolation: .bilinear, inverse: inverse) { x, y in
                    Reference.associated(before.exact16Pixel(at: .init(x: x, y: y)) ?? .zero)
                }
                try compare(after.exact16Pixel(at: point), expected: Reference.encoded(result), at: point)
                let value = Reference.sample(point, from: maskRect, interpolation: .bilinear, inverse: inverse) { x, y in
                    SIMD4(Double(mask.code(atDocument: .init(x: x, y: y))) / 65535, 0, 0, 1)
                }
                let expected = Reference.code(value.x + Double(mask.defaultValue) / 255 * (1 - value.w))
                #expect(abs(Int(afterMask.code(atDocument: point)) - Int(expected)) <= 1)
            }
        }
        let coord = TileCoord(x: 0, y: 0)
        session.undo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === before.surface.tiles[coord]?.storage)
        #expect(session.document.activeLayer?.mask?.wordBuffer == mask.wordBuffer)
        session.redo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === after.surface.tiles[coord]?.storage)
        #expect(session.document.activeLayer?.mask?.wordBuffer == afterMask.wordBuffer)
    }

    @Test func rotatingCropFiltersOnceThenClipsNativeWords() throws {
        let session = fixture()
        let doc = session.document
        let before = try #require(doc.activeLayer?.raster)
        let mask = try #require(doc.activeLayer?.mask)
        let w = Double(doc.size.width), h = Double(doc.size.height)
        let cx = w / 2, cy = h / 2
        let a: Double = 0.37
        let sine = sin(a), cosine = cos(a)
        let cw = ceil(w * cosine + h * sine) / 2, ch = ceil(w * sine + h * cosine) / 2
        let sx = (cw - cx).rounded(), sy = (ch - cy).rounded()
        let inverse = { (x: Double, y: Double) -> CGPoint in
            CGPoint(x: cx + (x + sx - cw) * cosine - (y + sy - ch) * sine,
                    y: cy + (x + sx - cw) * sine + (y + sy - ch) * cosine)
        }
        session.viewport = Viewport(zoom: 8, center: CGPoint(x: cx, y: cy))
        session.options.selection.interpolation = .bilinear
        session.options.selection.deleteCroppedPixels = true
        session.setActiveTool(.crop)
        let start = ToolEvent(location: CGPoint(x: cx + 20, y: cy), modifiers: .control)
        let end = ToolEvent(location: CGPoint(x: cx + 20 * cosine, y: cy + 20 * sine), modifiers: .control)
        let tool = session.activeTool
        tool.mouseDown(start, session)
        tool.mouseDragged(end, session)
        tool.mouseUp(end, session)
        try #require(tool.keyDown(.return, modifiers: [], session))
        #expect(session.history.entries.count == 2)
        #expect(session.document.size == doc.size)
        let actual = try #require(session.document.activeLayer?.raster)
        let actualMask = try #require(session.document.activeLayer?.mask)
        for y in 0..<doc.size.height {
            for x in 0..<doc.size.width {
                let p = IntPoint(x: x, y: y)
                let value = Reference.sample(p, from: source, interpolation: .bilinear, inverse: inverse) { sx, sy in
                    Reference.associated(before.exact16Pixel(at: .init(x: sx, y: sy)) ?? .zero)
                }
                try compare(actual.exact16Pixel(at: p), expected: Reference.encoded(value), at: p)
                let words = Reference.sample(p, from: maskRect, interpolation: .bilinear, inverse: inverse) { sx, sy in
                    SIMD4(Double(mask.code(atDocument: .init(x: sx, y: sy))) / 65535, 0, 0, 1)
                }
                let expected = Reference.code(words.x + Double(mask.defaultValue) / 255 * (1 - words.w))
                #expect(abs(Int(actualMask.code(atDocument: p)) - Int(expected)) <= 1)
            }
        }
        session.undo()
        #expect(session.document.activeLayer?.mask?.wordBuffer == mask.wordBuffer)
        let coord = TileCoord(x: 0, y: 0)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === before.surface.tiles[coord]?.storage)
        session.redo()
        #expect(session.document.activeLayer?.mask?.wordBuffer == actualMask.wordBuffer)
    }

    private func fixture(canvas: IntSize = .init(width: 17, height: 13)) -> EditorSession {
        var raster = RasterContent(format: .rgba16u, at: source.origin)
        raster.declaredExtent = IntRect(size: source.size)
        raster.editExact16(in: source) { point, _ in
            let x = point.x - source.x, y = point.y - source.y
            let alpha: UInt16 = if y < 3 { 2 } else if (x + y).isMultiple(of: 4) { 0 } else { UInt16(11003 + 1019 * x + 227 * y) }
            return SIMD4(UInt16(53029 + 617 * x), UInt16(899 + 1991 * y), UInt16(43139 - 773 * x), alpha)
        }
        var layer = Layer(name: "Exact", content: .pixels(raster))
        var mask = LayerMask(size: .zero, fill: 173, origin: maskRect.origin)
        mask.setWordBuffer(GrayMask16(size: maskRect.size, data: (0..<maskRect.area).map { UInt16(1739 + 1381 * $0) }))
        layer.mask = mask
        let document = Document(size: canvas, pixelFormat: .rgba16f, layers: [layer])
        return EditorSession(document: document, name: "Resampling", app: AppModel())
    }

    private func compare(_ words: SIMD4<UInt16>?, expected: SIMD4<UInt16>, at point: IntPoint) throws {
        let words = try #require(words)
        for c in 0..<4 { #expect(abs(Int(words[c]) - Int(expected[c])) <= 1, "\(point), channel \(c)") }
    }
}
