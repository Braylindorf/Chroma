import ChromaCore
import CoreGraphics
import Testing
@testable import ChromaTools

@MainActor
@Suite struct PaintInterleavingTests {
    @Test(arguments: [ToolID.brush, .pencil, .eraser, .cloneStamp, .spotHealing,
                      .blur, .sharpen, .smudge, .dodge, .burn, .sponge])
    func brushFamiliesStopAfterSelectionChanges(_ id: ToolID) throws {
        let ctx = MockToolContext(background: RGBA(r: 0.3, g: 0.5, b: 0.6))
        let tool = BrushTool(id: id, rasterization: .synchronous)
        ctx.options.paint.smudgeFingerPainting = true
        if id == .cloneStamp {
            click(tool, paintEvent(8.5, 8.5, .option), ctx)
        }
        tool.mouseDown(paintEvent(24.5, 24.5), ctx)
        #expect(tool.hasPendingState)
        let selection = Selection(rect: IntRect(x: 1, y: 2, width: 10, height: 10), canvas: ctx.document.size)
        ctx.document.selection = selection
        tool.mouseDragged(paintEvent(30.5, 26.5), ctx)
        #expect(!tool.hasPendingState)
        tool.mouseUp(paintEvent(36.5, 25.5), ctx)
        #expect(ctx.document.selection == selection)
        #expect(ctx.actions.isEmpty)
        #expect(ctx.document.activeLayer?.raster?.surface.storageRevision
                == ctx.committedDocument.activeLayer?.raster?.surface.storageRevision)
    }

    enum Edit: CaseIterable {
        case hide, hideGroup, lockPixels, lockAlpha, move, delete, convert, changeFormat, resize, selectLayer, selectMask
    }

    @Test func paintDestinationFollowsTheLayerWhenItsPathChanges() throws {
        let target = Layer.pixels("Paint")
        let group = Layer.group("Group", children: [target])
        let root = Layer.group("Root", children: [group])
        var document = Document(size: IntSize(width: 64, height: 64), layers: [root])
        document.setActiveLayer(target.id)
        let ctx = MockToolContext(document)
        let destination = try #require(PaintDestination(ctx))
        func valid() -> Bool { destination.isCurrent(ctx, revision: destination.initialRevision) }
        #expect(valid())
        ctx.document.updateLayer(group.id) { $0.isVisible = false }
        #expect(!valid())
        ctx.document.updateLayer(group.id) { $0.isVisible = true }
        // A different layer now occupies the original path. Only the original ID can accept paint.
        let other = Layer.group("Other", children: [Layer.group("Nested", children: [Layer.pixels("Empty")])])
        ctx.document.layers.insert(other, at: 0)
        #expect(valid())
        ctx.document.updateLayer(root.id) { $0.isVisible = false }
        #expect(!valid())
        ctx.document.layers = [target]
        #expect(valid())
        ctx.document.layers = []
        #expect(!valid())
    }

    @Test(arguments: Edit.allCases)
    func queuedBrushBatchesRejectChangedDestination(_ edit: Edit) throws {
        let size = IntSize(width: 180, height: 130)
        let target = Layer.pixels("Paint", format: .rgba8)
        let group = Layer.group("Group", children: [target])
        let other = Layer.pixels("Other", format: .rgba8)
        var document = Document(size: size, layers: [group, other])
        document.setActiveLayer(target.id)
        let ctx = MockToolContext(document)
        ctx.supportsDeferredBrushCommit = true
        let tool = BrushTool(id: .brush, rasterization: .worker)
        tool.mouseDown(paintEvent(24.5, 24.5), ctx)
        tool.mouseDragged(paintEvent(110.5, 90.5), ctx)
        tool.mouseUp(paintEvent(150.5, 105.5), ctx)
        #expect(tool.hasPendingState)
        switch edit {
        case .hide:
            ctx.document.updateLayer(target.id) { $0.isVisible = false }
        case .hideGroup:
            ctx.document.updateLayer(group.id) { $0.isVisible = false }
        case .lockPixels:
            ctx.document.updateLayer(target.id) { $0.locks = [.pixels] }
        case .lockAlpha:
            ctx.document.updateLayer(target.id) { $0.locks = [.transparency] }
        case .move:
            ctx.document.updateLayer(target.id) { $0.withPixels { $0.offset = IntPoint(x: 12, y: 7) } }
        case .delete:
            ctx.document.removeLayer(target.id)
        case .convert:
            ctx.document.updateLayer(target.id) {
                $0.content = .text(TextContent(string: "Text"), rendered: RasterContent(format: .rgba8))
            }
        case .changeFormat:
            ctx.document.pixelFormat = .rgba16f
        case .resize:
            ctx.document.size = IntSize(width: 220, height: 170)
        case .selectLayer:
            ctx.document.setActiveLayer(other.id)
        case .selectMask:
            ctx.document.updateLayer(target.id) { $0.mask = LayerMask(size: size) }
            ctx.paintTarget = .mask
        }
        tool.resolvePendingPaint(ctx, includeInProgress: false)
        #expect(!tool.hasPendingState)
        #expect(ctx.actions.isEmpty)
        #expect(ctx.dirty.isEmpty)
        #expect(ctx.document.layer(target.id)?.raster?.surface.isEmpty ?? true)
    }

    @Test(arguments: [ToolID.brush, .gradient])
    func escapeRollsBackOnlyThePaintPreview(_ id: ToolID) throws {
        let size = IntSize(width: 52, height: 40)
        let removed = Layer.pixels("Other")
        let target = Layer.pixels("Paint")
        let ctx = MockToolContext(Document(size: size, layers: [removed, target]))
        let tool = try #require(PaintTools.make(id))
        tool.mouseDown(paintEvent(10.5, 10.5), ctx)
        tool.mouseDragged(paintEvent(25.5, 10.5), ctx)
        #expect(ctx.pixel(10, 10).w == 1)
        ctx.document.removeLayer(removed.id)
        ctx.document.updateLayer(target.id) { $0.name = "Renamed" }

        #expect(tool.keyDown(.escape, modifiers: [], ctx))
        #expect(ctx.document.layer(removed.id) == nil)
        #expect(ctx.document.activeLayer?.name == "Renamed")
        #expect(ctx.pixel(10, 10).w == 0)
        #expect(ctx.actions.isEmpty)
        #expect(ctx.dirty.allSatisfy { $0 != nil })
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func deferredGradientUsesTheLastEndpoint(_ format: PixelFormat) throws {
        let size = IntSize(width: 110, height: 65)
        let ctx = MockToolContext(Document(size: size, pixelFormat: format, background: nil))
        ctx.supportsDeferredBrushCommit = true
        ctx.foregroundColor = paintRed
        ctx.options.paint.gradientPreset = .foregroundToTransparent
        ctx.options.paint.gradientDither = false
        let tool = try #require(PaintTools.make(.gradient))
        tool.mouseDown(paintEvent(5.5, 12.5), ctx)
        tool.mouseDragged(paintEvent(100.5, 12.5), ctx)
        tool.mouseDragged(paintEvent(80.5, 12.5), ctx)
        tool.mouseUp(paintEvent(20.5, 12.5), ctx)
        #expect(ctx.actions.isEmpty)
        #expect(tool.hasPendingState)
        tool.resolvePendingPaint(ctx, includeInProgress: false)
        #expect(ctx.actions == ["Gradient Tool"])
        #expect(ctx.color(5, 12) == paintRed)
        #expect(ctx.pixel(28, 12).w == 0)
        #expect(!tool.hasPendingState)
    }

    @Test(arguments: [ToolID.gradient, .paintBucket])
    func deferredAreaPaintCannotOverwriteAReplacement(_ id: ToolID) throws {
        let ctx = MockToolContext(width: 128, height: 96)
        let target = try #require(ctx.document.activeLayerID)
        ctx.supportsDeferredBrushCommit = true
        let tool = try #require(PaintTools.make(id))
        tool.mouseDown(paintEvent(10.5, 10.5), ctx)
        tool.mouseDragged(paintEvent(50.5, 10.5), ctx)
        tool.mouseUp(paintEvent(50.5, 10.5), ctx)
        #expect(tool.hasPendingState)
        ctx.document.updateLayer(target) { $0.content = .solidColor(paintBlue) }
        tool.resolvePendingPaint(ctx, includeInProgress: false)
        #expect(ctx.document.activeLayer?.kind == .solidColor)
        #expect(ctx.actions.isEmpty)
        #expect(ctx.dirty.isEmpty)
        #expect(!tool.hasPendingState)
    }

    @Test(arguments: [ToolID.gradient, .paintBucket])
    func deferredAreaPaintPublishesWithoutAnotherInput(_ id: ToolID) async throws {
        let ctx = MockToolContext(width: 100, height: 70)
        ctx.supportsDeferredBrushCommit = true
        let tool = try #require(PaintTools.make(id))
        tool.mouseDown(paintEvent(10.5, 10.5), ctx)
        tool.mouseUp(paintEvent(50.5, 10.5), ctx)
        #expect(ctx.actions.isEmpty)
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while tool.hasPendingState, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(!tool.hasPendingState)
        #expect(ctx.pixel(10, 10).w == 1)
        #expect(ctx.actions == ["\(id.displayName) Tool"])
    }

    @Test(arguments: [ToolID.pencil, .gradient, .paintBucket])
    func paintsGroupMaskWithoutRasterizingTheGroup(_ id: ToolID) throws {
        let size = IntSize(width: 40, height: 30)
        let child = Layer.pixels("Child")
        var group = Layer.group("Group", children: [child])
        group.mask = LayerMask(size: size)
        let ctx = MockToolContext(Document(size: size, layers: [group]))
        let tool = try #require(PaintTools.make(id))
        let point = paintEvent(4.5, 6.5), end = paintEvent(24.5, 6.5)
        func paint() {
            tool.mouseDown(point, ctx)
            tool.mouseUp(id == .gradient ? end : point, ctx)
        }
        paint()
        #expect(ctx.actions.isEmpty)
        ctx.paintTarget = .mask
        paint()
        #expect(ctx.document.activeLayer?.kind == .group)
        #expect(ctx.document.activeLayer?.mask?.value(atDocument: point.pixel) == 0)
        #expect(ctx.document.layer(child.id)?.raster?.surface.isEmpty == true)
        #expect(ctx.actions.count == 1)
    }

    @Test(arguments: [ToolID.brush, .pencil])
    func stationaryPenPressureCanStartAMark(_ id: ToolID) {
        let ctx = MockToolContext()
        ctx.options.paint.brush.pressureControlsOpacity = true
        ctx.options.paint.pencil.pressureControlsOpacity = true
        let tool = BrushTool(id: id, rasterization: .synchronous)
        tool.mouseDown(paintEvent(18.5, 16.5, pressure: 0, tablet: true), ctx)
        #expect(ctx.pixel(18, 16).w == 0)
        tool.mouseDragged(paintEvent(18.5, 16.5, pressure: 0.8, tablet: true), ctx)
        tool.mouseUp(paintEvent(18.5, 16.5, pressure: 0, tablet: true), ctx)
        #expect(ctx.pixel(18, 16).w > 0.75)
        #expect(ctx.actions.count == 1)
    }

    @Test(arguments: [ToolID.spotHealing, .blur, .paintBucket])
    func missingMergedSampleLeavesTheLayerUntouched(_ id: ToolID) throws {
        let ctx = MockToolContext(background: .white)
        ctx.merged = PixelBuffer(size: .zero)
        ctx.options.paint.healingSampleAllLayers = true
        ctx.options.paint.retouchSampleAllLayers = true
        ctx.options.paint.fillSampleAllLayers = true
        let tool = try #require(PaintTools.make(id))
        click(tool, paintEvent(18.5, 16.5), ctx)
        #expect(ctx.color(18, 16) == .white)
        #expect(ctx.actions.isEmpty)
    }

    @Test func farOffCanvasRasterCanPaintWithoutExpandingItsMask() throws {
        let size = IntSize(width: 50, height: 40)
        let far = IntPoint(x: 600_000, y: 700_000)
        var layer = Layer.pixels("Offset", at: far)
        layer.mask = LayerMask(size: size, origin: far)
        let ctx = MockToolContext(Document(size: size, layers: [layer]))
        ctx.paintTarget = .mask
        let tool = try #require(PaintTools.make(.pencil))
        let point = paintEvent(7.5, 8.5)
        click(tool, point, ctx)
        #expect(ctx.document.activeLayer?.mask?.origin == far)
        #expect(ctx.actions.isEmpty)
        #expect(ctx.messages.count == 1)

        ctx.paintTarget = .pixels
        click(tool, point, ctx)
        #expect(ctx.pixel(7, 8).w == 1)
        #expect(ctx.document.activeLayer?.raster?.offset == far)
        #expect(ctx.actions.count == 1)
    }
}
