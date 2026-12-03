import ChromaCore
import ChromaRender
import ChromaTools
import CoreGraphics
import Foundation
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16FilterFamilyTests {
    nonisolated static let filters: [Filter] = [
        .boxBlur(radius: 2), .motionBlur(angle: 41, distance: 7.25),
        .surfaceBlur(radius: 3, threshold: 220), .sharpen,
        .unsharpMask(amount: 170, radius: 1.25, threshold: 6),
        .addNoise(amount: 11, gaussian: true, monochromatic: false, seed: 7851),
        .reduceNoise(strength: 6, preserveDetails: 37), .mosaic(cellSize: 5),
        .emboss(angle: -23, height: 2.75, amount: 140), .findEdges,
        .clouds(foreground: .init(r: 0.23, g: 0.91, b: 0.62, a: 0.72),
                background: .init(r: 0.78, g: 0.35, b: 0.42, a: 0.37), seed: 481),
        .vignette(amount: -51, midpoint: 16, feather: 91),
        .highPass(radius: 1.25), .minimum(radius: 2), .maximum(radius: 2),
        .ripple(amount: 41, size: 2), .wave(wavelength: 2.5, amplitude: 6.3),
        .offset(dx: 5, dy: -28, wrap: true), .offset(dx: 5, dy: -28, wrap: false),
    ]

    @Test(arguments: filters)
    func comparesFilterBandsWithDoubleReference(_ filter: Filter) throws {
        let size = IntSize(width: 330, height: 533)
        let first = IntPoint(x: 7, y: 511), second = IntPoint(x: 7, y: 512)
        let low = IntPoint(x: 7, y: 513)
        let neighbor = IntPoint(x: 8, y: 511), hidden = IntPoint(x: 8, y: 512)
        let distant = IntPoint(x: 282, y: 512)
        let hiddenWords = SIMD4<UInt16>(61291, 19793, 32717, 0)
        func words(_ point: IntPoint) -> SIMD4<UInt16> {
            if point == hidden { return hiddenWords }
            if point == distant { return SIMD4(60577, 15303, 56779, 33179) }
            guard point.x >= 0 && point.x < 21 else { return .zero }
            return SIMD4(UInt16((point.x * 7127 + point.y * 3191) % 65521),
                         UInt16((point.x * 4481 + point.y * 2511) % 65521),
                         UInt16((point.x * 141 + point.y * 1877) % 65521),
                         point == low ? 1 : UInt16(22367 + (point.x * 311 + point.y * 1471) % 41171))
        }
        let offset = IntPoint(x: 0, y: 0)
        var raster = RasterContent(format: .rgba16u, at: offset)
        raster.editExact16(in: IntRect(x: 0, y: 0, width: 21, height: size.height)) { p, _ in words(p) }
        raster.editExact16(in: IntRect(x: distant.x, y: distant.y, width: 1, height: 1)) { p, _ in words(p) }
        let other = TileCoord(x: 1, y: 2)
        let tile = try #require(raster.surface.tiles[other])
        var mask = GrayBuffer(size: size)
        mask[first.x, 5] = 173
        mask[first.x, first.y] = 139
        mask[second.x, second.y] = 211
        mask[low.x, low.y] = 255
        let layer = Layer(name: "Exact", content: .pixels(raster))
        var doc = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        doc.selection = Selection(mask: mask)
        let session = EditorSession(document: doc, name: filter.kind.displayName, app: AppModel())
        #expect(session.filterReason(filter.kind, observed: true) == nil)
        session.applyFilter(filter)
        let result = try #require(session.document.activeLayer?.raster)
        for p in [first, second, low] {
            let model = FilterReference(size: size, words: words)
            let base = model.sample(p)
            let output = model.render(filter, p)
            let mix = base + (output - base) * (Double(mask[p.x, p.y]) / 255)
            let expectedAlpha = Int((clamp(mix.w, 0, 1) * 65535).rounded())
            let actual = try #require(result.exact16Pixel(at: p))
            #expect(abs(Int(actual.w) - expectedAlpha) <= 1)
            if expectedAlpha > 0 {
                for c in 0..<3 {
                    let expected = Int((clamp(mix[c] / mix.w, 0, 1) * 65535).rounded())
                    #expect(abs(Int(actual[c]) - expected) <= 1, "channel \(c) at \(p), actual \(actual[c]) expected \(expected)")
                }
            } else {
                #expect(actual == SIMD4(words(p).x, words(p).y, words(p).z, 0))
            }
        }
        #expect(result.exact16Pixel(at: neighbor) == words(neighbor))
        #expect(result.exact16Pixel(at: hidden) == hiddenWords)
        #expect(result.surface.tiles[other]?.storage === tile.storage)
        #expect(result.surface.tiles[other]?.version == tile.version)
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: first) == words(first))
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: second) == result.exact16Pixel(at: second))
    }

    @Test func cloudsGeneratePixelsOnAnEmptyExactLayer() throws {
        let size = IntSize(width: 10, height: 530)
        let p = IntPoint(x: 5, y: 518)
        var raster = RasterContent(format: .rgba16u)
        let filter = Filter.clouds(foreground: .white, background: .black, seed: 4126)
        try FilterEngine().apply(filter, to: &raster, canvas: size, selection: nil)
        let model = FilterReference(size: size) { _ in .zero }
        let expected = Int((model.render(filter, p).x * 65535).rounded())
        let actual = try #require(raster.exact16Pixel(at: p))
        #expect(abs(Int(actual.x) - expected) <= 1)
        #expect(actual.x == actual.y && actual.x == actual.z && actual.w == .max)
    }

    @Test(arguments: [
        Filter.radialBlur(amount: 98, zoom: true, center: CGPoint(x: 0.51, y: 0.9)),
        .radialBlur(amount: -67, zoom: false, center: CGPoint(x: 0.31, y: 0.24)),
        .twirl(angle: 320), .pinch(amount: 95), .spherize(amount: -96), .spherize(amount: 85),
        .colorHalftone(maxRadius: 23.125), .median(radius: 3), .oilPaint(stylization: 4, cleanliness: 3.7),
    ])
    func gathersAndRankedSamplesMatchDoubleAcrossTileSeams(_ filter: Filter) throws {
        let size = IntSize(width: 350, height: 1096)
        let probes = [IntPoint(x: 120, y: 225), IntPoint(x: 164, y: 511),
                      IntPoint(x: 164, y: 512), IntPoint(x: 169, y: 516)]
        let hidden = IntPoint(x: 165, y: 512)
        let neighbor = IntPoint(x: 165, y: 511)
        func words(_ p: IntPoint) -> SIMD4<UInt16> {
            if p == hidden { return SIMD4(61573, 1023, 19203, 0) }
            if p == probes.last { return SIMD4(60317, 49401, 8537, 1) }
            return Self.pattern(p)
        }
        var original = RasterContent(format: .rgba16u)
        original.editExact16(in: IntRect(size: size)) { p, _ in words(p) }
        var mask = GrayBuffer(size: size)
        for (p, value) in zip(probes, [UInt8(255), 151, 211, 127]) { mask[p.x, p.y] = value }
        let layer = Layer(name: "Distant taps", content: .pixels(original))
        var document = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        document.selection = Selection(mask: mask)
        let session = EditorSession(document: document, name: "Distant taps", app: AppModel())
        #expect(session.filterReason(filter.kind, observed: true) == nil)
        session.applyFilter(filter)
        #expect(session.history.current.name == filter.kind.displayName)
        let edited = try #require(session.document.activeLayer?.raster)
        let reference = FilterReference(size: size, words: words)
        for p in probes {
            let base = reference.sample(p)
            let coverage = Double(mask[p.x, p.y]) / 255
            let value = base * (1 - coverage) + reference.render(filter, p) * coverage
            compare(try #require(edited.exact16Pixel(at: p)), with: value, original: words(p))
        }
        #expect(edited.exact16Pixel(at: neighbor) == words(neighbor))
        #expect(edited.exact16Pixel(at: hidden) == words(hidden))
        let other = TileCoord(x: 1, y: 2)
        #expect(edited.surface.tiles[other]?.version == original.surface.tiles[other]?.version)
        #expect(edited.surface.tiles[other]?.storage === original.surface.tiles[other]?.storage)
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: probes[0]) == words(probes[0]))
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: probes[0]) == edited.exact16Pixel(at: probes[0]))
    }

    @Test func medianUsesNativeRanksAndOilResolvesNearlyEqualVariances() throws {
        let size = IntSize(width: 5, height: 5)
        let p = IntPoint(x: 2, y: 2)
        // Changing (R,G) by (587,-299) retains luma exactly. The second term
        // changes the weighted luma by only 11/1000 of a code per step.
        let offsets = [4, 3, 4, 9, 0, 7, 8, 1, 0]
        func words(_ point: IntPoint) -> SIMD4<UInt16> {
            guard (1...3).contains(point.x), (1...3).contains(point.y) else { return SIMD4(1, 2, 3, 65535) }
            let i = (point.y - 1) * 3 + point.x - 1
            return SIMD4(UInt16(24127 + 587 * i + 2 * offsets[i]), UInt16(39539 - 299 * i - offsets[i]), 32639, 65535)
        }
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { point, _ in words(point) }
        let selected = Selection(rect: IntRect(origin: p, size: IntSize(width: 1, height: 1)), canvas: size)
        let engine = FilterEngine()
        var median = raster
        try engine.apply(.median(radius: 1), to: &median, canvas: size, selection: selected)
        // The fifth sample in the stable luma ordering is the first sample with offset 4.
        #expect(median.exact16Pixel(at: p) == words(IntPoint(x: 1, y: 1)))
        var oil = raster
        let filter = Filter.oilPaint(stylization: 1, cleanliness: 0)
        try engine.apply(filter, to: &oil, canvas: size, selection: selected)
        let reference = FilterReference(size: size, words: words)
        compare(try #require(oil.exact16Pixel(at: p)), with: reference.render(filter, p), original: words(p))
    }

    @Test func halftoneKeepsFractionalCellCentersFarFromTheCanvasOrigin() throws {
        let area = IntRect(x: 1_018_710, y: 1_129_043, width: 83, height: 81)
        let canvas = IntSize(width: 20, height: 10)
        var raster = RasterContent(format: .rgba16u, at: area.origin)
        raster.editExact16(in: area) { p, _ in Self.pattern(p) }
        let filter = Filter.colorHalftone(maxRadius: 12.4375)
        try FilterEngine().apply(filter, to: &raster, canvas: canvas, selection: nil)
        let reference = FilterReference(size: IntSize(width: area.maxX, height: area.maxY)) { p in
            area.contains(p) ? Self.pattern(p) : .zero
        }
        let inner = area.insetBy(dx: 15, dy: 15)
        for y in stride(from: inner.minY, to: inner.maxY, by: 5) {
            for x in stride(from: inner.minX, to: inner.maxX, by: 5) {
                let p = IntPoint(x: x, y: y)
                compare(try #require(raster.exact16Pixel(at: p)), with: reference.render(filter, p), original: Self.pattern(p))
            }
        }
    }

    private static func pattern(_ p: IntPoint) -> SIMD4<UInt16> {
        SIMD4(UInt16((p.x * 7127 + p.y * 3191) % 65521),
              UInt16((p.x * 4481 + p.y * 2511) % 65521),
              UInt16((p.x * 141 + p.y * 1877) % 65521),
              UInt16(22367 + (p.x * 311 + p.y * 1471) % 41171))
    }

    private func compare(_ actual: SIMD4<UInt16>, with expected: SIMD4<Double>, original: SIMD4<UInt16>) {
        let alpha = Int((clamp(expected.w, 0, 1) * 65535).rounded())
        #expect(abs(Int(actual.w) - alpha) <= 1)
        for i in 0..<3 {
            let code = alpha == 0 ? Int(original[i]) : Int((clamp(expected[i] / expected.w, 0, 1) * 65535).rounded())
            #expect(abs(Int(actual[i]) - code) <= 1)
        }
    }

    @Test func filterPreviewDrainsReleasedPaintAndCancelsToTheNativeTile() throws {
        let size = IntSize(width: 1500, height: 800)
        let layer = Layer.pixels("Exact", format: .rgba16u)
        let doc = Document(size: size, pixelFormat: .rgba16u, layers: [layer])
        let session = EditorSession(document: doc, name: "Filter preview", app: AppModel())
        var settings = BrushSettings()
        settings.diameter = 16
        settings.hardness = 1
        settings.opacity = 1
        settings.flow = 1
        settings.pressureControlsOpacity = false
        settings.pressureControlsSize = false
        session.options.paint.brush = settings
        session.foregroundColor = RGBA(SIMD4<Float>(61531, 31219, 13221, 65535) / 65535)
        session.setActiveTool(.brush)
        let event = ToolEvent(location: CGPoint(x: 21.5, y: 14.5))
        let tool = session.activeTool
        tool.mouseDown(event, session)
        tool.mouseUp(event, session)
        try #require(tool.hasPendingState)
        let preview = LayerPreview()
        #expect(preview.begin(session) == nil)
        #expect(!tool.hasPendingState && session.history.entries.count == 2)
        let coord = TileCoord(x: 0, y: 0)
        let tile = try #require(session.document.activeLayer?.raster?.surface.tiles[coord])
        let engine = FilterEngine()
        func update(_ radius: Float) throws {
            try session.updatePreview { d in
                let canvas = d.size
                try d.updateLayer(layer.id) { l in
                    try l.withPixels { try engine.apply(.boxBlur(radius: radius), to: &$0, canvas: canvas, selection: nil) }
                }
            }
        }
        try update(4)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage !== tile.storage)
        try update(0)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === tile.storage)
        try update(4)
        preview.cancel(session)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === tile.storage)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.version == tile.version)
        #expect(session.history.entries.count == 2)
    }
}

private struct FilterReference {
    typealias Sample = SIMD4<Double>
    typealias Color = SIMD3<Double>
    let size: IntSize
    let words: (IntPoint) -> SIMD4<UInt16>

    func sample(_ p: IntPoint) -> Sample {
        let clamped = IntPoint(x: clamp(p.x, 0, size.width - 1), y: clamp(p.y, 0, size.height - 1))
        let pixel = SIMD4<Double>(words(clamped)) / 65535
        return Sample(pixel.x * pixel.w, pixel.y * pixel.w, pixel.z * pixel.w, pixel.w)
    }

    private func color(_ s: Sample) -> Color { s.w > 0 ? Color(s.x, s.y, s.z) / s.w : .zero }
    private func luma(_ c: Color) -> Double { c.x * 0.299 + c.y * 0.587 + c.z * 0.114 }
    private func associated(_ c: Color, _ a: Double) -> Sample {
        Sample(clamp(c.x, 0, 1) * a, clamp(c.y, 0, 1) * a, clamp(c.z, 0, 1) * a, a)
    }

    func render(_ filter: Filter, _ p: IntPoint) -> Sample {
        let original = sample(p)
        let c = color(original)
        func at(_ x: Int, _ y: Int) -> Sample { sample(IntPoint(x: p.x + x, y: p.y + y)) }
        func againstCenter(_ v: Sample) -> Color { Color(v.x, v.y, v.z) + c * (1 - v.w) }
        func bilinear(_ x: Double, _ y: Double) -> Sample {
            let i = Int(floor(x)), j = Int(floor(y)), tx = x - floor(x), ty = y - floor(y)
            let upper = at(i, j) * (1 - tx) + at(i + 1, j) * tx
            let lower = at(i, j + 1) * (1 - tx) + at(i + 1, j + 1) * tx
            return upper * (1 - ty) + lower * ty
        }
        func bilateral(_ r: Int, _ cutoff: Double, linear: Bool) -> Sample {
            var sum = Sample.zero, weights = 0.0
            for y in -r...r {
                for x in -r...r where x * x + y * y <= r * r {
                    let v = at(x, y)
                    let d = (color(v) - c) * min(v.w, original.w)
                    let tone = max(abs(d.x), abs(d.y), abs(d.z), abs(v.w - original.w)) / cutoff
                    let spatial = exp(-2 * Double(x * x + y * y) / Double(r * r))
                    let weight = spatial * (linear ? max(0, 1 - tone) : exp(-tone * tone / 2))
                    sum += v * weight
                    weights += weight
                }
            }
            return sum / weights
        }
        func gaussian(_ r: Double) -> Color {
            let extent = Int(ceil(r * 3))
            var sum = Sample.zero
            for y in -extent...extent {
                for x in -extent...extent { sum += at(x, y) * exp(-Double(x * x + y * y) / (2 * r * r)) }
            }
            return color(sum)
        }
        switch filter {
        case .boxBlur(let radius):
            let r = Int(radius)
            var avg = Sample.zero
            for y in -r...r { for x in -r...r { avg += at(x, y) } }
            return avg / Double((2 * r + 1) * (2 * r + 1))
        case .motionBlur(let angle, let distance):
            let samples = Int(ceil(distance)) + 1
            let r = Double(angle) * .pi / 180
            var total = Sample.zero
            for i in 0..<samples {
                let along = (Double(i) + 0.5 - Double(samples) / 2) * Double(distance) / Double(samples)
                total += bilinear(along * cos(r), along * sin(r))
            }
            return total / Double(samples)
        case .radialBlur(let amount, let zoom, let center):
            let k = Double(amount) / 100
            let n = Int(ceil(abs(k) * 48)) + 8
            let x = Double(p.x) + 0.5 - Double(center.x) * Double(size.width)
            let y = Double(p.y) + 0.5 - Double(center.y) * Double(size.height)
            let angle = atan2(y, x), radius = hypot(x, y)
            var total = Sample.zero
            for i in 0..<n {
                let t = (Double(i) + 0.5) / Double(n)
                let rad = zoom ? radius * (1 - k * t * 0.75) : radius
                let turn = zoom ? angle : angle + k * (t - 0.5) * .pi
                total += bilinear(rad * cos(turn) - x, rad * sin(turn) - y)
            }
            return total / Double(n)
        case .twirl, .pinch, .spherize:
            let x = (Double(p.x) + 0.5) / Double(size.width) * 2 - 1
            let y = (Double(p.y) + 0.5) / Double(size.height) * 2 - 1
            let radius = hypot(x, y)
            guard radius > 0, radius < 1 else { return original }
            var angle = atan2(y, x)
            let distance: Double
            switch filter {
            case .twirl(let degrees):
                angle -= Double(degrees) * .pi / 180 * pow(1 - radius, 2)
                distance = radius
            case .pinch(let amount):
                distance = pow(radius, 1 - 0.65 * Double(amount) / 100)
            case .spherize(let amount):
                let k = abs(Double(amount)) / 100
                let mapped = amount > 0 ? asin(radius) * 2 / .pi : sin(radius * .pi / 2)
                distance = radius * (1 - k) + mapped * k
            default:
                preconditionFailure("Invalid distortion")
            }
            let dx = (distance * cos(angle) - x) * Double(size.width) / 2
            let dy = (distance * sin(angle) - y) * Double(size.height) / 2
            return bilinear(dx, dy)
        case .colorHalftone(let maxRadius):
            let r = Double(maxRadius)
            let x = Double(p.x) + 0.5, y = Double(p.y) + 0.5
            func lighten(_ low: Double, _ high: Double, _ value: Double) -> Double {
                let t = clamp((value - low) / (high - low), 0, 1)
                return t * t * (3 - 2 * t)
            }
            var output = Color.zero
            for (channel, degrees) in [108.0, 162.0, 90.0].enumerated() {
                let angle = Double(degrees) * .pi / 180
                let cosine = cos(angle), sine = sin(angle)
                let u = cosine * x - sine * y, v = sine * x + cosine * y
                let cx = 2 * r * floor(u / (2 * r)) + r
                let cy = 2 * r * floor(v / (2 * r)) + r
                let sample = bilinear(cosine * cx + sine * cy - x, cosine * cy - sine * cx - y)
                let ink = sample.w * (1 - color(sample)[channel])
                let radius = r * sqrt(ink)
                let dot = 1 - lighten(max(0, radius - 0.5), radius + 0.5, hypot(u - cx, v - cy))
                let full = lighten(0.7, 1, ink)
                output[channel] = (1 - full) * (1 - dot * min(1, 2 * radius))
            }
            return associated(output, original.w)
        case .median(let radius):
            let r = Int(radius)
            let step = max(1, (r + 5) / 6), extent = r / step
            var taps: [(tone: Double, order: Int, color: Sample)] = []
            for y in -extent...extent {
                for x in -extent...extent {
                    let pixel = at(x * step, y * step)
                    taps.append((luma(Color(pixel.x, pixel.y, pixel.z)), taps.count, pixel))
                }
            }
            taps.sort { $0.tone == $1.tone ? $0.order < $1.order : $0.tone < $1.tone }
            return taps[taps.count / 2].color
        case .oilPaint(let stylization, let cleanliness):
            let radius = Int(stylization)
            var quadrants: [(variance: Double, mean: Sample)] = []
            for (dx, dy) in [(-1, -1), (1, -1), (-1, 1), (1, 1)] {
                var samples: [Sample] = []
                for y in 0...radius {
                    for x in 0...radius { samples.append(at(x * dx, y * dy)) }
                }
                let count = Double(samples.count)
                let mean = samples.reduce(.zero, +) / count
                let center = luma(Color(mean.x, mean.y, mean.z))
                var variance = 0.0
                for pixel in samples {
                    let error = luma(Color(pixel.x, pixel.y, pixel.z)) - center
                    variance += error * error / count
                }
                quadrants.append((variance, mean))
            }
            let best = quadrants.min { $0.variance < $1.variance }?.mean ?? original
            let mean = quadrants.map(\.mean).reduce(.zero, +) / 4
            let blend = Double(cleanliness) / 10 * 0.65
            return best * (1 - blend) + mean * blend
        case .surfaceBlur(let radius, let threshold): return bilateral(Int(radius), Double(threshold) / 255, linear: true)
        case .sharpen:
            let neighbors = at(0, -1) + at(0, 1) + at(-1, 0) + at(1, 0)
            return associated(2 * c - againstCenter(neighbors / 4), original.w)
        case .unsharpMask(let amount, let radius, let threshold):
            var d = c - gaussian(Double(radius))
            for channel in 0..<3 where abs(d[channel]) < Double(threshold) / 255 { d[channel] = 0 }
            return associated(c + Double(amount) / 100 * d, original.w)
        case .highPass(let radius):
            return associated(0.5 + c - gaussian(Double(radius)), original.w)
        case .addNoise(let amount, _, _, let seed):
            let keys = [seed, seed ^ 0x632be59b, seed ^ 0x94d049bb]
            let channels = keys.map { key in
                let u = max(random(p, key), 1 / 16_777_216)
                return sqrt(-2 * log(u)) * cos(2 * .pi * random(p, key ^ 0x68bc21eb)) / 3
            }
            let noise = Color(channels[0], channels[1], channels[2]) * (Double(amount) / 100)
            return associated(c + noise, original.w)
        case .reduceNoise(let s, let preserve):
            let strength = Double(s) / 10
            let cutoff = (0.25 - 0.225 * Double(preserve) / 100) * (0.25 + 0.75 * strength)
            let smooth = color(bilateral(4, cutoff, linear: false))
            return associated(c * (1 - strength) + smooth * strength, original.w)
        case .mosaic(let cell):
            let x0 = p.x / cell * cell, y0 = p.y / cell * cell
            var total = Sample.zero, count = 0.0
            for y in y0..<min(y0 + cell, size.height) {
                for x in x0..<min(x0 + cell, size.width) {
                    total += sample(IntPoint(x: x, y: y))
                    count += 1
                }
            }
            return total / count
        case .emboss(let angle, let height, let amount):
            let radians = Double(angle) * .pi / 180
            let x = cos(radians) * Double(height), y = sin(radians) * Double(height)
            let change = againstCenter(bilinear(x, y)) - againstCenter(bilinear(-x, -y))
            return associated(Color(repeating: 0.5 + luma(change) * Double(amount) / 100), original.w)
        case .findEdges:
            var dx = 0.0, dy = 0.0
            for y in -1...1 {
                for x in -1...1 {
                    let l = luma(againstCenter(at(x, y)))
                    dx += Double(x * (y == 0 ? 2 : 1)) * l
                    dy += Double(y * (x == 0 ? 2 : 1)) * l
                }
            }
            return associated(Color(repeating: 1 - min(1, hypot(dx, dy) / 2)), original.w)
        case .clouds(let fg, let bg, let seed):
            let a = SIMD4<Double>(fg.simd), b = SIMD4<Double>(bg.simd)
            let t = clouds(p, seed)
            return Sample(a.x * a.w, a.y * a.w, a.z * a.w, a.w) * t
                + Sample(b.x * b.w, b.y * b.w, b.z * b.w, b.w) * (1 - t)
        case .vignette(let amount, let midpoint, let feather):
            let x = (Double(p.x) + 0.5) * 2 / Double(size.width) - 1
            let y = (Double(p.y) + 0.5) * 2 / Double(size.height) - 1
            let t = clamp((hypot(x, y) - Double(midpoint) / 100) / (0.009 * Double(feather)), 0, 1)
            return associated(c * (1 + Double(amount) / 100 * t * t * (3 - 2 * t)), original.w)
        case .ripple(let amount, let size):
            let frequency = 2 * Double.pi / (Double(size) * 8)
            let radius = Double(amount) * 0.03
            return bilinear(sin((Double(p.y) + 0.5) * frequency) * radius,
                            sin((Double(p.x) + 0.5) * frequency) * radius)
        case .wave(let wavelength, let amplitude):
            let cycles = (Double(p.x) + 0.5) / Double(wavelength)
            return bilinear(0, sin(cycles * 2 * .pi) * Double(amplitude))
        case .offset(let dx, let dy, let wrap):
            var source = IntPoint(x: p.x - dx, y: p.y - dy)
            let bounds = IntRect(size: size)
            if wrap {
                if !bounds.contains(p) { return original }
                source = IntPoint(x: (source.x % size.width + size.width) % size.width,
                                  y: (source.y % size.height + size.height) % size.height)
            }
            return bounds.contains(source) ? sample(source) : .zero
        case .minimum(let r), .maximum(let r):
            var result = original
            for y in -Int(r)...Int(r) {
                for x in -Int(r)...Int(r) {
                    let pixel = at(x, y)
                    for channel in 0..<4 {
                        result[channel] = filter.kind == .minimum ? min(result[channel], pixel[channel])
                                                                 : max(result[channel], pixel[channel])
                    }
                }
            }
            return result
        default: preconditionFailure("Missing filter reference")
        }
    }

    private func random(_ p: IntPoint, _ seed: UInt32) -> Double {
        var h = UInt32(truncatingIfNeeded: p.x) &* 0x9e3779b9 ^ UInt32(truncatingIfNeeded: p.y) &* 0x85ebca6b ^ seed
        h = (h ^ (h >> 16)) &* 0x7feb352d
        h = (h ^ (h >> 15)) &* 0x846ca68b
        return Double((h ^ (h >> 16)) >> 8) / 16_777_216
    }

    private func clouds(_ p: IntPoint, _ seed: UInt32) -> Double {
        var total = 0.0
        for octave in 0..<6 {
            let scale = Double(1 << octave) / 96
            let x = (Double(p.x) + 0.5) * scale, y = (Double(p.y) + 0.5) * scale
            let i = Int(floor(x)), j = Int(floor(y))
            let dx = x - floor(x), dy = y - floor(y)
            let u = dx * dx * (3 - 2 * dx), v = dy * dy * (3 - 2 * dy)
            let key = seed &+ UInt32(octave) &* 0x9e3779b9
            let a = random(IntPoint(x: i, y: j), key), b = random(IntPoint(x: i + 1, y: j), key)
            let c = random(IntPoint(x: i, y: j + 1), key), d = random(IntPoint(x: i + 1, y: j + 1), key)
            total += (((1 - u) * a + u * b) * (1 - v) + ((1 - u) * c + u * d) * v) / Double(1 << (octave + 1))
        }
        return total * 64 / 63
    }
}
