import ChromaCore
import CoreGraphics
import Dispatch
import Metal
import Testing
@testable import ChromaTools

@MainActor
@Suite struct PaintAreaTests {
    @Test(arguments: [IntSize(width: 1, height: 65_536), IntSize(width: 65_536, height: 1),
                      IntSize(width: 256, height: 256), IntSize(width: 259, height: 263)])
    func bucketClipsCoverageToTheFillArea(size: IntSize) {
        let area = IntRect(origin: IntPoint(x: 17, y: 21), size: size)
        let flood = FloodFill(area: area, selection: nil, seed: area.origin, tolerance: 0)
        let mask = flood.coverage(contiguous: false, antialias: false) { _, _ in 0 }
        #expect(mask.bounds == IntRect(size: size))
        #expect(mask.storedBytes == area.area)
        #expect((0..<size.height).allSatisfy { y in (0..<size.width).allSatisfy { x in mask[x, y] == 255 } })
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func bucketLimitsCoverageToTheReachedIsland(format: PixelFormat) throws {
        let size = IntSize(width: 8192, height: 8192)
        let island = IntRect(x: 510, y: 510, width: 16, height: 16)
        let layer = Layer.pixels("Island", buffer: PixelBuffer(width: 16, height: 16, fill: .white),
                                 at: island.origin, format: format)
        let raster = try #require(layer.raster)
        let flood = FloodFill(area: IntRect(size: size), selection: nil, seed: island.origin, tolerance: 0)
        let coverage = flood.coverage(from: .raster(raster), contiguous: true, antialias: true)
        #expect(coverage.bounds == island)
        #expect(coverage.tileCount == 4)
        let ctx = MockToolContext(Document(size: size, pixelFormat: format, layers: [layer]))
        let bucket = try #require(PaintTools.make(.paintBucket))
        click(bucket, paintEvent(510, 510), ctx)
        #expect(ctx.dirty == [island])
        #expect(ctx.document.activeLayer?.raster?.surface.tiles.count == 1)
        #expect(ctx.color(525, 525) == .black)
    }

    /// The flood keeps the last tile it read, so check it against single lookups where tiles meet, repeat and are missing.
    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f], [true, false])
    func bucketMatchesSinglePixelLookupsAcrossTiles(format: PixelFormat, contiguous: Bool) throws {
        let levels: [Float] = [0.2, 0.2, 0.4, 0.52, 1]
        var state: UInt32 = 7
        var source = PixelBuffer(width: 300, height: 290)
        for y in 0..<source.height {
            for x in 0..<source.width {
                state = state &* 1_664_525 &+ 1_013_904_223
                source.setPixel(x, y, RGBA(white: levels[Int(state >> 16) % levels.count]).premultiplied)
            }
        }
        let raster = try #require(Layer.pixels("Source", buffer: source, at: IntPoint(x: -37, y: 241), format: format).raster)
        let area = IntRect(x: -60, y: 200, width: 700, height: 350)
        var selection = GrayBuffer(width: 640, height: 550, value: 255)
        for y in 0..<550 { selection[100, y] = y.isMultiple(of: 9) ? 255 : 0 }
        let canvas = area.intersection(selection.bounds)
        for seed in [IntPoint(x: 40, y: 300), IntPoint(x: 600, y: 210)] {
            let flood = FloodFill(area: canvas, selection: selection, seed: seed, tolerance: 0.3)
            let single = PaintImage.raster(raster)
            func sample(_ x: Int, _ y: Int) -> SIMD4<Float> {
                let pixel = single.pixel(x, y)
                return format == .rgba8 ? SIMD4<Float>(SIMD4<Float16>(pixel)) : pixel
            }
            let reference = sample(seed.x, seed.y)
            let expected = flood.coverage(contiguous: contiguous, antialias: true) { x, y in
                if let words = raster.exact16Pixel(at: IntPoint(x: x + canvas.x, y: y + canvas.y)),
                   let start = raster.exact16Pixel(at: seed) {
                    return ColorMatch.distance(ColorMatch.associatedCodes(words), ColorMatch.associatedCodes(start))
                }
                return ColorMatch.distance(sample(x + canvas.x, y + canvas.y), reference)
            }
            let actual = flood.coverage(from: single, contiguous: contiguous, antialias: true)
            #expect(actual.bounds == expected.bounds && !actual.bounds.isEmpty)
            #expect(actual.tileCount == expected.tileCount)
            let same = (0..<canvas.height).allSatisfy { y in (0..<canvas.width).allSatisfy { actual[$0, y] == expected[$0, y] } }
            #expect(same)
        }
    }

    @Test func bucketSamplesEachPixelOnce() {
        let flood = FloodFill(area: IntRect(x: 0, y: 0, width: 300, height: 40), selection: nil,
                              seed: .zero, tolerance: 0)
        var samples = 0
        let mask = flood.coverage(contiguous: true, antialias: true) { x, y in
            samples += 1
            return x % 3 == 1 && y % 3 == 1 ? 1 : 0
        }
        #expect(samples == 300 * 40)
        #expect(mask[1, 1] == 0 && mask[2, 1] == 255)
    }

    @Test func bucketToleranceContiguousAndGlobal() throws {
        var source = PixelBuffer(width: 9, height: 3, fill: .white)
        for y in 0..<3 {
            for (x, v) in [(1, Float(0.12)), (2, 0.18), (3, 0.27), (4, 0.3), (7, 0.15)] {
                source.setPixel(x, y, RGBA(white: v).premultiplied)
            }
        }
        let layer = Layer.pixels("Source", buffer: source)
        let doc = Document(size: source.size, layers: [layer])
        let ctx = MockToolContext(doc)
        let tool = try #require(PaintTools.make(.paintBucket))
        ctx.foregroundColor = paintRed
        ctx.options.paint.fillTolerance = 17
        ctx.options.paint.fillAntiAlias = false
        click(tool, paintEvent(1.5, 1.5), ctx)
        #expect(ctx.color(1, 1) == paintRed)
        #expect(ctx.color(2, 1) == paintRed)
        #expect(ctx.pixel(3, 1) == source.pixel(3, 1))
        #expect(ctx.pixel(7, 1) == source.pixel(7, 1))

        let other = MockToolContext(doc)
        other.foregroundColor = paintBlue
        other.options.paint.fillTolerance = 17
        other.options.paint.fillContiguous = false
        other.options.paint.fillAntiAlias = false
        click(tool, paintEvent(1.5, 1.5), other)
        #expect(other.color(7, 1) == paintBlue)
        #expect(other.pixel(4, 1) == source.pixel(4, 1))
        #expect(other.actions == ["Paint Bucket Tool"])
    }

    @Test func bucketSamplesCompositeWithSoftEdgeAndSelection() throws {
        var merged = PixelBuffer(width: 7, height: 3, fill: .white)
        for y in 0..<3 {
            merged.setPixel(1, y, RGBA(white: 0.15).premultiplied)
            merged.setPixel(2, y, RGBA(white: 0.24).premultiplied)
            merged.setPixel(3, y, RGBA(white: 0.15).premultiplied)
        }
        let ctx = MockToolContext(width: 7, height: 3)
        ctx.merged = merged
        ctx.document.selection = Selection(rect: IntRect(x: 1, y: 0, width: 3, height: 2), canvas: merged.size)
        ctx.foregroundColor = paintBlue
        ctx.options.paint.fillSampleAllLayers = true
        ctx.options.paint.fillTolerance = 20
        ctx.options.paint.fillOpacity = 0.75
        let tool = try #require(PaintTools.make(.paintBucket))
        click(tool, paintEvent(1.5, 0.5), ctx)
        #expect(ctx.composites == 1)
        #expect(ctx.pixel(1, 0).w == 0.75)
        #expect(ctx.pixel(2, 0).w > 0 && ctx.pixel(2, 0).w < 0.75)
        #expect(ctx.pixel(3, 0).w == 0)
        #expect(ctx.pixel(1, 2).w == 0)
    }

    @Test(arguments: [true, false])
    func bucketIncludesExactByteToleranceBoundary(_ contiguous: Bool) throws {
        var source = PixelBuffer(width: 4, height: 1)
        for (x, byte) in [143, 144, 145, 144].enumerated() {
            source.setPixel(x, 0, RGBA(white: Float(byte) / 255).premultiplied)
        }
        let layer = Layer.pixels("Byte colors", buffer: source, format: .rgba8)
        let ctx = MockToolContext(Document(size: source.size, layers: [layer]))
        ctx.foregroundColor = paintRed
        ctx.options.paint.fillTolerance = 1
        ctx.options.paint.fillContiguous = contiguous
        ctx.options.paint.fillAntiAlias = false
        let tool = try #require(PaintTools.make(.paintBucket))
        click(tool, paintEvent(0.5, 0.5), ctx)
        #expect(ctx.color(1, 0) == paintRed)
        #expect(ctx.color(2, 0) != paintRed)
        #expect((ctx.color(3, 0) == paintRed) == !contiguous)
    }

    @Test(arguments: GradientStyle.allCases)
    func gradientColorsByStyle(_ style: GradientStyle) throws {
        let ctx = MockToolContext(width: 40, height: 32)
        ctx.options.paint.gradientStyle = style
        ctx.options.paint.gradientDither = false
        ctx.foregroundColor = paintRed
        ctx.backgroundColor = paintBlue
        let tool = try #require(PaintTools.make(.gradient))
        tool.mouseDown(paintEvent(12.5, 12.5), ctx)
        tool.mouseDragged(paintEvent(20.5, 12.5), ctx)
        #expect(ctx.actions.isEmpty)
        #expect(!tool.overlay(ctx).isEmpty)
        #expect(ctx.color(12, 12) == paintRed)
        let sample: (Int, Int, Float)
        switch style {
        case .linear:
            #expect(ctx.color(20, 20) == paintBlue)
            sample = (16, 20, 0.5)
        case .radial:
            #expect(ctx.color(12, 20) == paintBlue)
            sample = (12, 16, 0.5)
        case .reflected:
            #expect(ctx.color(4, 25) == paintBlue)
            sample = (8, 20, 0.5)
        case .diamond:
            #expect(ctx.color(16, 16) == paintBlue)
            sample = (14, 14, 0.5)
        case .angle:
            #expect(ctx.color(20, 12) == paintRed)
            sample = (12, 16, 0.25)
        }
        #expect(abs(ctx.color(sample.0, sample.1).b - sample.2) < 0.001)
        tool.mouseUp(paintEvent(20.5, 12.5), ctx)
        #expect(ctx.actions == ["Gradient Tool"])
        #expect(tool.overlay(ctx).isEmpty)
    }

    /// A click, or a drag back to its start, has no axis to paint along.
    @Test(arguments: [false, true])
    func gradientWithoutLengthDrawsNothing(draggedBack: Bool) throws {
        for style in GradientStyle.allCases {
            let ctx = MockToolContext(width: 24, height: 16, background: paintBlue)
            ctx.foregroundColor = paintRed
            ctx.options.paint.gradientStyle = style
            let before = ctx.document.activeLayer?.raster?.surface.tiles.mapValues(\.version)
            let tool = try #require(PaintTools.make(.gradient))
            tool.mouseDown(paintEvent(8.5, 8.5), ctx)
            if draggedBack {
                tool.mouseDragged(paintEvent(16.5, 8.5), ctx)
                #expect(ctx.color(8, 8) != paintBlue)
                tool.mouseDragged(paintEvent(8.5, 8.5), ctx)
            }
            // Shift redraws the preview without moving the pointer.
            for modifiers: ToolModifiers in [.shift, []] { tool.modifiersChanged(modifiers, ctx) }
            for (x, y) in [(1, 1), (8, 8), (20, 12)] { #expect(ctx.color(x, y) == paintBlue, "\(style) before release") }
            #expect(ctx.document.activeLayer?.raster?.surface.tiles.mapValues(\.version) == before)
            tool.mouseUp(paintEvent(8.5, 8.5), ctx)
            #expect(ctx.actions.isEmpty)
            #expect(!tool.hasPendingState)
            for (x, y) in [(1, 1), (8, 8), (20, 12)] { #expect(ctx.color(x, y) == paintBlue) }
            #expect(ctx.document.activeLayer?.raster?.surface.tiles.mapValues(\.version) == before)
        }
    }

    enum GradientTarget: CaseIterable { case rgba8, rgba16u, rgba16f, rgba32f, mask, wordMask }

    /// Returning to the start shows the original again while the button is down, in each kind of storage. The rest of the
    /// drag still draws, including to the endpoint it had before.
    @Test(arguments: GradientTarget.allCases, [false, true])
    func gradientDraggedBackShowsTheOriginal(_ target: GradientTarget, deferred: Bool) async throws {
        let size = IntSize(width: 96, height: 64)
        let format: PixelFormat = switch target {
        case .rgba8, .mask: .rgba8
        case .rgba16u, .wordMask: .rgba16u
        case .rgba16f: .rgba16f
        case .rgba32f: .rgba32f
        }
        var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: size.width, height: size.height, fill: paintBlue), format: format)
        if target == .mask || target == .wordMask {
            var mask = LayerMask(size: size, fill: 90)
            if target == .wordMask { mask.promoteTo16Bit() }
            layer.mask = mask
        }
        for style in GradientStyle.allCases {
            let ctx = MockToolContext(Document(size: size, pixelFormat: format, layers: [layer]))
            ctx.supportsDeferredBrushCommit = deferred
            ctx.paintTarget = layer.mask == nil ? .pixels : .mask
            ctx.foregroundColor = paintRed
            ctx.options.paint.gradientStyle = style
            ctx.options.paint.gradientDither = false
            func showsOriginal() -> Bool {
                let shown = ctx.document.activeLayer
                return shown?.raster?.surface.storageRevision == layer.raster?.surface.storageRevision
                    && shown?.mask?.revision == layer.mask?.revision && shown?.mask?.code(atDocument: .zero) == layer.mask?.code(atDocument: .zero)
                    && ctx.color(40, 30) == RGBA(premultiplied: layer.raster?.pixel(atDocument: IntPoint(x: 40, y: 30)) ?? .zero)
            }
            let tool = GradientTool()
            var renders: DispatchGroup? {
                Mirror(reflecting: tool).descendant("gesture", "some", "worker", "some", "tasks") as? DispatchGroup
            }
            let start = paintEvent(20.5, 20.5), away = paintEvent(70.5, 20.5)
            /// Lets the worker finish and its result reach the tool.
            func settle() async {
                await withCheckedContinuation { turn in
                    if let renders { renders.notify(queue: .main) { turn.resume() } } else { turn.resume() }
                }
            }
            tool.mouseDown(start, ctx)
            #expect((renders != nil) == deferred)
            tool.mouseDragged(away, ctx)
            await settle()
            #expect(!showsOriginal())
            let invalidations = ctx.dirty.count
            tool.mouseDragged(start, ctx)
            #expect(showsOriginal(), "\(style) back at the start")
            #expect(ctx.dirty.count == invalidations + 1, "the canvas redraws the area the gradient covered")
            await settle()
            #expect(showsOriginal())

            // The render of an earlier point finishes after the pointer is back.
            tool.mouseDragged(away, ctx)
            tool.mouseDragged(start, ctx)
            await settle()
            #expect(showsOriginal(), "\(style) after a late render")

            tool.mouseDragged(away, ctx)
            tool.mouseUp(away, ctx)
            await settle()
            #expect(ctx.actions == ["Gradient Tool"])
            #expect(!tool.hasPendingState && !showsOriginal())

            let direct = MockToolContext(Document(size: size, pixelFormat: format, layers: [layer]))
            direct.paintTarget = ctx.paintTarget
            direct.foregroundColor = paintRed
            direct.options = ctx.options
            let other = GradientTool()
            other.mouseDown(start, direct)
            other.mouseUp(away, direct)
            for point in [IntPoint(x: 0, y: 0), IntPoint(x: 45, y: 20), IntPoint(x: 90, y: 60)] {
                #expect(ctx.document.activeLayer?.raster?.pixel(atDocument: point)
                        == direct.document.activeLayer?.raster?.pixel(atDocument: point))
                #expect(ctx.document.activeLayer?.mask?.code(atDocument: point)
                        == direct.document.activeLayer?.mask?.code(atDocument: point))
            }
        }
    }

    @Test func gradientPreviewResetsBaseAndShiftConstrainsAngle() throws {
        let ctx = MockToolContext(width: 48, height: 24)
        ctx.foregroundColor = paintRed
        ctx.options.paint.gradientPreset = .foregroundToTransparent
        ctx.options.paint.gradientDither = false
        let tool = try #require(PaintTools.make(.gradient))
        tool.mouseDown(paintEvent(4.5, 4.5), ctx)
        tool.mouseDragged(paintEvent(28.5, 7.5, .shift), ctx)
        let line = try #require(tool.overlay(ctx).first)
        if case .line(let origin, let endpoint, .accent) = line {
            #expect(origin.y == endpoint.y)
        } else { Issue.record("Expected a gradient line") }
        #expect(ctx.pixel(19, 4).w > 0)
        tool.mouseDragged(paintEvent(12.5, 4.5), ctx)
        #expect(ctx.pixel(19, 4).w == 0)
        #expect(ctx.pixel(4, 4).w == 1)
        #expect(tool.keyDown(.escape, modifiers: [], ctx))
        #expect(ctx.pixel(4, 4).w == 0)
        #expect(ctx.actions.isEmpty)
    }

    @Test func gradientPresetReverseOpacityAndCustomMidpoint() throws {
        let ctx = MockToolContext(width: 32, height: 4)
        ctx.options.paint.gradientPreset = .custom
        ctx.options.paint.customGradient = Gradient(stops: [
            .init(location: 0, color: paintBlue, midpoint: 0.25),
            .init(location: 1, color: paintRed),
        ])
        ctx.options.paint.gradientDither = false
        ctx.options.paint.gradientOpacity = 0.5
        ctx.options.paint.gradientReverse = true
        let tool = try #require(PaintTools.make(.gradient))
        tool.mouseDown(paintEvent(0.5, 0.5), ctx)
        tool.mouseUp(paintEvent(16.5, 0.5), ctx)
        #expect(ctx.color(0, 0) == paintRed.withAlpha(0.5))
        #expect(ctx.color(16, 0) == paintBlue.withAlpha(0.5))
        #expect(ctx.pixel(12, 0) == SIMD4(0.25, 0, 0.25, 0.5))
    }

    @Test(arguments: GradientStyle.allCases)
    func metalGradientMatchesCPUWithFeatheredSelection(_ style: GradientStyle) throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let ctx = MockToolContext(width: 384, height: 360, background: RGBA(white: 0.25, a: 0.5))
        let layer = try #require(ctx.document.activeLayerID)
        ctx.document.updateLayer(layer) { $0.locks = .transparency }
        var mask = GrayBuffer(size: ctx.document.size, value: 255)
        mask[198, 205] = 128
        mask[201, 205] = 0
        ctx.document.selection = Selection(mask: mask)
        ctx.options.paint.gradientStyle = style
        ctx.options.paint.gradientPreset = .foregroundToTransparent
        ctx.options.paint.gradientOpacity = 0.7
        ctx.options.paint.gradientReverse = true
        let destination = try #require(PaintDestination(ctx))
        let paint = GradientPaint(ctx.options.paint, foreground: paintRed, background: paintBlue)
        let axis = GradientAxis(start: CGPoint(x: 180.5, y: 180.5), end: CGPoint(x: 240.5, y: 195.5), style: style)
        let metal = try #require(GradientMetal(destination: destination, paint: paint))
        let base = try #require(ctx.document.activeLayer)
        let gpu = try #require(metal.render(axis, from: base))
        #expect(gpu.dirty != nil)
        var reference = base
        #expect(destination.render(into: &reference, in: destination.bounds, mode: paint.mode,
                                   opacity: paint.opacity, color: { paint.pixel($0, $1, axis: axis) }) != nil)
        let cpu = try #require(reference.raster)
        for point in [IntPoint(x: 198, y: 205), IntPoint(x: 201, y: 205),
                      IntPoint(x: 180, y: 180), IntPoint(x: 140, y: 111),
                      IntPoint(x: 200, y: 200), IntPoint(x: 340, y: 290)] {
            let expected = cpu.pixel(atDocument: point)
            let actual = gpu.image.pixel(point.x, point.y)
            for channel in 0..<4 { #expect(abs(expected[channel] - actual[channel]) < 0.001) }
            #expect(actual.w == 0.5)
        }
    }

    @Test func metalFloatGradientEvaluatesStopsAndKeepsSignedBase() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let before = SIMD4<Float>(4096.25, -1.125, 0.3456789, 0.5)
        let size = IntSize(width: 512, height: 320)
        var layer = Layer.pixels("Float gradient", format: .rgba32f)
        layer.withPixels { $0.surface.fill(premultiplied: before, in: IntRect(size: size)) }
        layer.locks.insert(.transparency)
        let ctx = MockToolContext(Document(size: size, pixelFormat: .rgba32f, layers: [layer]))
        var selected = GrayBuffer(size: size, value: 255)
        selected[21, 20] = 128
        ctx.document.selection = Selection(mask: selected)
        let low: Float = 0.0475, high: Float = 0.0477
        ctx.options.paint.gradientPreset = .custom
        ctx.options.paint.customGradient = Gradient(stops: [
            .init(location: 0, color: .black),
            .init(location: low, color: .black),
            .init(location: high, color: .white),
            .init(location: 1, color: .white),
        ])
        ctx.options.paint.gradientDither = false
        let destination = try #require(PaintDestination(ctx))
        let paint = GradientPaint(ctx.options.paint, foreground: .black, background: .white, float32: true)
        let axis = GradientAxis(start: CGPoint(x: 20.5, y: 20.5), end: CGPoint(x: 41.5, y: 20.5), style: .linear)
        let metal = try #require(GradientMetal(destination: destination, paint: paint))
        let result = try #require(metal.render(axis, from: layer))
        let v = (1.0 / 21 - Double(low)) / (Double(high) - Double(low))
        let k = 128.0 / 255
        let expected = SIMD4<Double>(before) * (1 - k) + SIMD4(v * k / 2, v * k / 2, v * k / 2, k / 2)
        let actual = result.image.pixel(21, 20)
        #expect(abs(actual.x - Float(expected.x)) <= Float(expected.x).ulp)
        #expect(abs(actual.y - Float(expected.y)) < 0.000025)
        #expect(abs(actual.z - Float(expected.z)) < 0.000025)
        #expect(actual.w == before.w)
    }

    @Test func eyedropperAveragesSampleSquareAndTargetsBackground() throws {
        var image = PixelBuffer(width: 5, height: 5, fill: .black)
        image.setPixel(2, 2, RGBA.white.premultiplied)
        let ctx = MockToolContext(Document(size: image.size, layers: [.pixels("Sample", buffer: image)]))
        ctx.options.paint.eyedropperSampleSize = 3
        ctx.options.paint.eyedropperSampleAllLayers = false
        let tool = try #require(PaintTools.make(.eyedropper))
        tool.mouseDown(paintEvent(2.5, 2.5), ctx)
        #expect(abs(ctx.foregroundColor.r - 1 / 9) < 0.0001)
        #expect(tool.overlay(ctx).count == 1)
        tool.mouseDragged(paintEvent(0.5, 0.5, .option), ctx)
        #expect(ctx.backgroundColor == .black)
        tool.mouseUp(paintEvent(0.5, 0.5, .option), ctx)
        #expect(tool.overlay(ctx).isEmpty)
        #expect(ctx.composites == 0)

        ctx.options.paint.eyedropperSampleAllLayers = true
        ctx.merged = PixelBuffer(width: 5, height: 5, fill: paintBlue)
        tool.mouseDown(paintEvent(2.5, 2.5), ctx)
        #expect(ctx.foregroundColor == paintBlue)
        #expect(tool.keyDown(.escape, modifiers: [], ctx))
        #expect(abs(ctx.foregroundColor.r - 1 / 9) < 0.0001)
        #expect(ctx.composites == 0 && ctx.compositeSamples == 1, "it reads only the sample square")
        #expect(ctx.actions.isEmpty)
    }

    @Test func factoryRoutesAllPaintTools() throws {
        for id: ToolID in [.brush, .pencil, .eraser, .cloneStamp, .spotHealing, .blur, .sharpen,
                           .smudge, .dodge, .burn, .sponge, .paintBucket, .gradient, .eyedropper] {
            let tool = try #require(PaintTools.make(id))
            #expect(tool.id == id)
            #expect(!(ToolFactory.make(id) is PlaceholderTool))
        }
        #expect(PaintTools.make(.move) == nil)
    }
}
