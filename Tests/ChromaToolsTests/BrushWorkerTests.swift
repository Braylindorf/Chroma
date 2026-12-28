import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaTools

@MainActor
@Suite struct BrushWorkerTests {
    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f], [
        ToolID.brush, .pencil, .eraser, .cloneStamp, .spotHealing,
        .blur, .sharpen, .smudge, .dodge, .burn, .sponge,
    ])
    func workerMatchesSynchronousBytes(_ format: PixelFormat, _ id: ToolID) throws {
        let document = fixture(format)
        let main = context(document)
        let worker = context(document)
        let mainTool = BrushTool(id: id, rasterization: .synchronous)
        let workerTool = BrushTool(id: id, rasterization: .worker)

        for (tool, ctx) in [(mainTool, main), (workerTool, worker)] {
            if id == .cloneStamp { tool.mouseDown(paintEvent(85, 130, .option), ctx) }
            if id == .eraser { ctx.options.paint.eraserMode = .block }
            tool.mouseDown(paintEvent(154, 72, pressure: 0.7, tablet: true), ctx)
            tool.mouseDragged(paintEvent(240.25, 128, pressure: 0.9, tablet: true), ctx)
            tool.mouseDragged(paintEvent(263.125, 113.75, pressure: 0.4, tablet: true), ctx)
            tool.mouseDragged(paintEvent(310.5, 142, pressure: 0.75, tablet: true), ctx)
            tool.mouseUp(paintEvent(319.5, 155, pressure: 0, tablet: true), ctx)
            // Shift-click draws from the previous committed endpoint.
            click(tool, paintEvent(350.5, 97.5, .shift), ctx)
            #expect(!tool.hasPendingState)
        }

        #expect(main.actions == ["\(id.displayName) Tool", "\(id.displayName) Tool"])
        #expect(worker.actions == main.actions)
        try expectSameTiles(main, worker)
    }

    @Test(arguments: [false, true])
    func brushFeedbackTracksProductiveSamples(_ worker: Bool) async throws {
        let ctx = MockToolContext(width: 140)
        ctx.options.paint.brush = BrushSettings(diameter: 8, hardness: 1)
        ctx.options.paint.brush.smoothing = 0
        ctx.supportsBrushPreview = true
        let tool = BrushTool(id: .brush, rasterization: worker ? .worker : .synchronous)
        func event(_ x: Double, _ time: Double) -> ToolEvent {
            ToolEvent(location: CGPoint(x: x, y: 30.5), timestamp: time)
        }

        tool.mouseDown(event(10, 1), ctx)
        tool.mouseDragged(event(30, 2), ctx)
        try await waitForPaint { !ctx.previewTimestamps.isEmpty }
        #expect(ctx.paintTimestamps == [1])
        #expect(ctx.previewTimestamps == [2])
        // The worker must publish the newest productive event when several batches merge.
        tool.mouseDragged(event(50, 3), ctx)
        tool.mouseDragged(event(70, 4), ctx)
        tool.mouseUp(event(90, 5), ctx)
        #expect(ctx.paintTimestamps == (worker ? [1, 5] : [1, 3, 4, 5]))
        #expect(ctx.previewTimestamps == [2])
    }

    @Test func oversizedTailSkipsPreviewAndKeepsRealDabs() throws {
        let ctx = MockToolContext(width: 1024)
        let destination = try #require(PaintDestination(ctx))
        var layer = try #require(ctx.document.activeLayer)
        var settings = BrushSettings(diameter: 12, hardness: 1)
        settings.smoothing = 0
        let start = BrushSample(paintEvent(16.5, 32.5))
        let end = BrushSample(paintEvent(720.5, 32.5))
        let stroke = BrushStroke(destination: destination, settings: settings, start: start,
                                 shape: .ellipse, ink: .fixed(.paint(RGBA.black.premultiplied)))
        stroke.accept(.start(lineTo: nil))
        _ = stroke.apply(to: &layer)
        stroke.accept(.drag(end))
        #expect(stroke.previewTail(to: end, in: layer) == nil)
        stroke.accept(.finish(end, usePreviousPressure: false))
        _ = stroke.apply(to: &layer)
        #expect(layer.raster?.pixel(atDocument: IntPoint(x: 719, y: 32)).w == 1)
    }

    @Test func maskMatchesSynchronousWithOffsetAndFeathering() throws {
        let document = fixture(.rgba8)
        let main = context(document)
        let worker = context(document)
        for (mode, ctx) in [(BrushTool.Rasterization.synchronous, main), (.worker, worker)] {
            ctx.paintTarget = .mask
            let tool = BrushTool(id: .brush, rasterization: mode)
            tool.mouseDown(paintEvent(239.75, 104.5), ctx)
            tool.mouseDragged(paintEvent(255.75, 127.25), ctx)
            tool.mouseUp(paintEvent(288.5, 135.5), ctx)
            #expect(ctx.actions == ["Brush Tool"])
        }
        let a = try #require(main.committedDocument.activeLayer?.mask)
        let b = try #require(worker.committedDocument.activeLayer?.mask)
        #expect(a.origin == b.origin)
        #expect(a.buffer == b.buffer)
    }

    @Test(arguments: [false, true])
    func publishedMaskDabRetainsDamageAndSettings(word: Bool) throws {
        let size = IntSize(width: 256, height: 128)
        let dab = IntRect(x: 41, y: 59, width: 1, height: 1)
        var layer = Layer.pixels("Paint")
        var original = LayerMask(size: size)
        if word { original.promoteTo16Bit() }
        original.adjustments = MaskAdjustments(feather: 3)
        layer.mask = original
        layer.mask?.isLinked = false

        var edited = original
        _ = edited.editPaintTile(.init(x: 0, y: 0)) {
            $0[dab.y * Tile.size + dab.x] = 0
            return true
        }
        edited.touch(paintRect: dab)
        BrushWorker.Batch(dirty: dab, mask: edited).apply(to: &layer)

        let published = try #require(layer.mask)
        #expect(published.value(atDocument: dab.origin) == 0)
        #expect(published.paintDamage(since: original.revision) == original.adjustments.expanded(dab))
        #expect(published.coverageRevision(in: IntRect(x: 100, y: 100, width: 2, height: 2)) == original.revision)
        #expect(published.identity == original.identity && !published.isLinked && published.is16Bit == word)
    }

    @Test func automaticSixteenBitMaskPublishesDuringTheEvent() throws {
        let ctx = context(fixture(.rgba16f))
        ctx.paintTarget = .mask
        ctx.options.paint.brush.diameter = 600
        let origin = IntPoint(x: 235, y: 120)
        let original = try #require(ctx.document.activeLayer?.mask)
        let tool = BrushTool(id: .brush)
        tool.mouseDown(paintEvent(Double(origin.x) + 0.5, Double(origin.y) + 0.5), ctx)
        #expect(ctx.document.activeLayer?.mask?.value(atDocument: origin) != original.value(atDocument: origin))
        #expect(ctx.committedDocument.activeLayer?.mask?.revision == original.revision)
        tool.cancelPending(ctx)
        #expect(ctx.document.activeLayer?.mask?.revision == original.revision)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f]) func texturedNormalPaintMatchesGeneralBlend(_ format: PixelFormat) throws {
        var document = fixture(format)
        let target = try #require(document.activeLayerID)
        document.updateLayer(target) { $0.locks = [] }
        let fast = context(document)
        let reference = context(document)
        // Pass-through uses the same source-over math through the general path.
        reference.options.paint.brush.blendMode = .passThrough
        for ctx in [fast, reference] {
            let tool = BrushTool(id: .brush, rasterization: .synchronous)
            tool.mouseDown(paintEvent(167.5, 80.5, pressure: 0.82, tablet: true), ctx)
            tool.mouseDragged(paintEvent(250.75, 111.25, pressure: 0.63, tablet: true), ctx)
            tool.mouseUp(paintEvent(303.25, 134.5, pressure: 0.78, tablet: true), ctx)
            #expect(ctx.actions == ["Brush Tool"])
        }
        try expectSameTiles(fast, reference)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f]) func largeDabsMatchSynchronousBytes(_ format: PixelFormat) throws {
        let size = IntSize(width: 650, height: 560)
        let document = Document(size: size, pixelFormat: format)
        let main = context(document)
        let worker = context(document)
        for (mode, ctx) in [(BrushTool.Rasterization.synchronous, main), (.worker, worker)] {
            ctx.options.paint.retouch.diameter = 470
            ctx.options.paint.retouch.roundness = 1
            let tool = BrushTool(id: .smudge, rasterization: mode)
            tool.mouseDown(paintEvent(248, 265), ctx)
            tool.mouseDragged(paintEvent(310, 275), ctx)
            tool.mouseUp(paintEvent(380, 300), ctx)
            #expect(ctx.actions == ["Smudge Tool"])
        }
        try expectSameTiles(main, worker)
    }

    @Test func escapeDiscardsPublishedAndQueuedDabs() async throws {
        let document = fixture(.rgba8)
        let ctx = context(document)
        let tool = BrushTool(id: .brush, rasterization: .worker)
        let originalVersion = document.activeLayer?.raster?.surface.tiles.values.map(\.version).sorted()
        tool.mouseDown(paintEvent(198.5, 101.25), ctx)
        try await waitForPreview(ctx)
        #expect(ctx.committedDocument.activeLayer?.raster?.surface.tiles.values.map(\.version).sorted() == originalVersion)
        tool.mouseDragged(paintEvent(245.5, 192.5), ctx)
        tool.mouseDragged(paintEvent(310.5, 206.25), ctx)
        #expect(tool.keyDown(.escape, modifiers: [], ctx))
        // Drain a subsequent stroke on the same queue. Its result must match a
        // clean reference even if publication from the cancelled stroke is queued.
        let reference = context(document)
        let synchronous = BrushTool(id: .brush, rasterization: .synchronous)
        click(tool, paintEvent(270, 124), ctx)
        click(synchronous, paintEvent(270, 124), reference)
        await Task.yield()
        #expect(ctx.actions == ["Brush Tool"])
        #expect(ctx.dirty.allSatisfy { $0 != nil })
        #expect(ctx.document.activeLayer?.raster?.read(documentRect: document.bounds)
                == reference.document.activeLayer?.raster?.read(documentRect: document.bounds))
    }

    @Test func workerDoesNotOverwriteReplacedRaster() throws {
        let document = fixture(.rgba8)
        let ctx = context(document)
        let tool = BrushTool(id: .brush, rasterization: .worker)
        tool.mouseDown(paintEvent(198.5, 101.25), ctx)
        let id = try #require(document.activeLayerID)
        ctx.document.updateLayer(id) { layer in
            layer.withPixels { raster in
                raster.offset = IntPoint(x: 7, y: 19)
            }
        }
        tool.mouseUp(paintEvent(300.5, 130.75), ctx)
        #expect(ctx.document.activeLayer?.raster?.offset == IntPoint(x: 7, y: 19))
        #expect(ctx.actions.isEmpty)
        #expect(!tool.hasPendingState)
    }

    @Test func completedPaintCanBeResolvedBeforeUndo() throws {
        let document = fixture(.rgba8)
        let ctx = context(document)
        ctx.supportsDeferredBrushCommit = true
        let tool: any Tool = BrushTool(id: .brush, rasterization: .worker)
        tool.mouseDown(paintEvent(198.5, 101.25), ctx)
        tool.resolvePendingPaint(ctx, includeInProgress: false)
        #expect(tool.hasPendingState)
        #expect(ctx.actions.isEmpty)
        tool.mouseUp(paintEvent(310.5, 140.5), ctx)
        #expect(tool.hasPendingState)
        #expect(ctx.actions.isEmpty)
        tool.resolvePendingPaint(ctx, includeInProgress: false)
        #expect(!tool.hasPendingState)
        #expect(ctx.actions == ["Brush Tool"])
        #expect(ctx.reverts == 0)
    }

    @Test func airbrushRepeatsAndDeactivationCommits() async throws {
        let ctx = MockToolContext()
        ctx.options.paint.brush = BrushSettings(diameter: 20, hardness: 1)
        ctx.options.paint.brush.flow = 0.25
        ctx.options.paint.brush.airbrush = true
        let tool = BrushTool(id: .brush, rasterization: .worker)
        tool.mouseDown(paintEvent(20.5, 20.5), ctx)
        try await waitForPaint { ctx.pixel(20, 20).w > 0.25 }
        tool.deactivate(ctx)
        #expect(ctx.pixel(20, 20).w > 0.25)
        #expect(ctx.actions == ["Brush Tool"])
        #expect(!tool.hasPendingState)
    }

    private func waitForPreview(_ ctx: MockToolContext) async throws {
        try await waitForPaint { !ctx.dirty.isEmpty }
    }

    private func waitForPaint(_ condition: () -> Bool) async throws {
        // Other suites include long, synchronous debug rasterization on the main actor.
        let deadline = ContinuousClock.now.advanced(by: .seconds(180))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(condition())
    }

    private func fixture(_ format: PixelFormat) -> Document {
        let size = IntSize(width: 400, height: 232)
        var image = PixelBuffer(width: 390, height: 220)
        let width = image.width, height = image.height
        image.data.withUnsafeMutableBufferPointer { pixels in
            for y in 0..<height {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    let a = Float16(x.isMultiple(of: 3) ? 0.7 : 1)
                    pixels[i] = Float16((x + y) % 29) / 30 * a
                    pixels[i + 1] = Float16((2 * x + y) % 89) / 90 * a
                    pixels[i + 2] = 0.25 * a
                    pixels[i + 3] = a
                }
            }
        }
        let origin = IntPoint(x: -11, y: 3)
        var layer = Layer.pixels("Texture", buffer: image, at: origin, format: format)
        layer.locks = [.transparency]
        layer.mask = LayerMask(size: size, origin: origin)
        var document = Document(size: size, pixelFormat: format, layers: [layer])
        var selection = GrayBuffer(size: size)
        selection.paste(GrayBuffer(width: 270, height: 180, value: 180), at: IntPoint(x: 100, y: 40))
        document.selection = Selection(mask: selection)
        return document
    }

    private func context(_ document: Document) -> MockToolContext {
        let ctx = MockToolContext(document)
        var settings = BrushSettings(diameter: 72, hardness: 0.3, spacing: 0.18)
        settings.flow = 0.7
        settings.pressureControlsOpacity = true
        settings.roundness = 0.67
        settings.angle = 24
        ctx.options.paint.brush = settings
        ctx.options.paint.eraser = settings
        ctx.options.paint.cloneStamp = settings
        ctx.options.paint.healing = settings
        ctx.options.paint.retouch = settings
        ctx.options.paint.toning = settings
        ctx.options.paint.smudgeFingerPainting = true
        ctx.options.paint.pencil.diameter = 3
        ctx.foregroundColor = paintBlue
        return ctx
    }

    private func expectSameTiles(_ main: MockToolContext, _ worker: MockToolContext) throws {
        let mainTiles = try #require(main.committedDocument.activeLayer?.raster?.surface.tiles)
        let workerTiles = try #require(worker.committedDocument.activeLayer?.raster?.surface.tiles)
        #expect(Set(mainTiles.keys) == Set(workerTiles.keys))
        for (coord, mainTile) in mainTiles {
            let workerTile = try #require(workerTiles[coord])
            #expect(mainTile.withUnsafeBytes { a in workerTile.withUnsafeBytes { b in a.elementsEqual(b) } })
        }
    }
}
