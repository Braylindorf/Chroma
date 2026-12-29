import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Testing

@Suite struct TransformImageTests {
    @Test func transformIdentityKeepsPixelsAndTileVersionsAndDoublesNearest() {
        var pixels = PixelBuffer(width: 2, height: 2, fill: selectionRed)
        pixels.setPixel(1, 1, selectionBlue.premultiplied)
        let raster = RasterContent(buffer: pixels, at: IntPoint(x: -2, y: 3))
        let rect = IntRect(origin: raster.offset, size: pixels.size)
        let identity = ImageOps.transform(raster, sourceRect: rect, to: rect.cgRect.corners, interpolation: .bicubic)
        #expect(identity.surface.maxVersion == raster.surface.maxVersion)
        #expect(identity.read(documentRect: rect) == pixels)
        let target = IntRect(x: 5, y: -3, width: 4, height: 4)
        let scaled = ImageOps.transform(raster, sourceRect: rect, to: target.cgRect.corners, interpolation: .nearestNeighbor)
        #expect(scaled.contentBounds() == target)
        let mapped = scaled.read(documentRect: target)
        for y in 0..<4 {
            for x in 0..<4 { #expect(mapped.pixel(x, y) == pixels.pixel(x / 2, y / 2)) }
        }
    }

    @Test func perspectiveMapsCornersAndAntialiasesSlopedEdges() throws {
        let pixels = PixelBuffer(width: 8, height: 6, fill: selectionRed)
        let source = pixels.bounds
        let quad = [CGPoint(x: 2, y: 1), CGPoint(x: 9, y: 0), CGPoint(x: 10, y: 8), CGPoint(x: 0, y: 7)]
        let map = try #require(ImageMapping(source: source, quad: quad))
        for (from, to) in zip(source.cgRect.corners, quad) { #expect(map.point(from).distance(to: to) < 1e-9) }
        let result = ImageOps.transform(RasterContent(buffer: pixels), sourceRect: source, to: quad, interpolation: .bilinear)
        let out = result.read(documentRect: IntRect(x: 0, y: 0, width: 10, height: 8))
        #expect(out.pixel(5, 4) == selectionRed.premultiplied)
        #expect(out.pixel(0, 0).w == 0)
        #expect(out.pixel(1, 2).w > 0 && out.pixel(1, 2).w < 1)
        #expect(out.pixel(1, 2).x == out.pixel(1, 2).w)
    }

    @Test func largeTransformKeepsDocumentCoordinatesAcrossBands() {
        let input = IntRect(x: -83, y: 17, width: 3073, height: 1409)
        var raster = RasterContent(format: .rgba8, at: input.origin)
        let split = input.height / 2
        raster.write(PixelBuffer(width: input.width, height: split, fill: selectionRed), atDocument: input.origin)
        raster.write(PixelBuffer(width: input.width, height: input.height - split, fill: selectionBlue),
                     atDocument: IntPoint(x: input.x, y: input.y + split))
        let target = IntRect(x: -231, y: -175, width: input.width * 2, height: input.height * 2)
        let result = ImageOps.transform(raster, sourceRect: input, to: target.cgRect.corners, interpolation: .nearestNeighbor)
        #expect(result.contentBounds() == target)
        #expect(result.surface.format == .rgba8)
        for offset in [0, 255, 256, 1407, 1408, 1535, 1536, target.height - 1] {
            let sample = result.pixel(atDocument: IntPoint(x: target.x + 20, y: target.y + offset))
            #expect(sample == (offset < split * 2 ? selectionRed : selectionBlue).premultiplied)
        }
    }
}

@MainActor
@Suite struct TransformToolTests {
    private let size = IntSize(width: 100, height: 80)

    @Test func moveUpdatesOffsetsAndLinkedMaskThenNudgesAndRespectsLock() throws {
        var layer = Layer.pixels("Offset", buffer: PixelBuffer(width: 30, height: 20, fill: selectionRed),
                                 at: IntPoint(x: 10, y: 15))
        layer.mask = LayerMask(size: size)
        let ctx = SelectionTestContext(Document(size: size, layers: [layer]))
        let move = ctx.tool(for: .move)
        move.mouseDown(pointer(30, 25), ctx)
        move.mouseDragged(pointer(37, 23), ctx)
        #expect(ctx.document.activeLayer?.raster?.offset == IntPoint(x: 17, y: 13))
        #expect(ctx.document.activeLayer?.mask?.origin == IntPoint(x: 7, y: -2))
        #expect(ctx.commits.isEmpty)
        move.mouseUp(pointer(37, 23), ctx)
        #expect(move.keyDown(.down, modifiers: .shift, ctx))
        #expect(ctx.document.activeLayer?.raster?.offset == IntPoint(x: 17, y: 23))
        ctx.document.updateLayer(layer.id) { $0.locks.insert(.position) }
        move.mouseDown(pointer(30, 25), ctx)
        move.mouseUp(pointer(40, 45), ctx)
        #expect(ctx.document.activeLayer?.raster?.offset == IntPoint(x: 17, y: 23))
        #expect(ctx.commits == ["Move", "Move"])
    }

    @Test(arguments: [false, true])
    func moveCarriesTheTransformPivotIndependentlyOfTheMaskLink(linked: Bool) throws {
        var layer = Layer.pixels("Offset", buffer: PixelBuffer(width: 30, height: 20, fill: selectionRed),
                                 at: IntPoint(x: 10, y: 15))
        layer.psdReferencePoint = SIMD2(12.125, 16.625)
        let origin = IntPoint(x: 12, y: 18)
        layer.mask = LayerMask(size: size, origin: origin)
        layer.mask?.isLinked = linked
        let ctx = SelectionTestContext(Document(size: size, layers: [layer]))
        let move = ctx.tool(for: .move)
        move.mouseDown(pointer(30, 25), ctx)
        move.mouseUp(pointer(37, 23), ctx)
        let moved = try #require(ctx.document.activeLayer)
        #expect(moved.psdReferencePoint == SIMD2(19.125, 14.625))
        #expect(moved.mask?.origin == (linked ? IntPoint(x: 19, y: 16) : origin))
        let doubled = ImageOps.resizeImage(ctx.document, to: IntSize(width: 200, height: 160), interpolation: .nearestNeighbor)
        #expect(doubled.activeLayer?.psdReferencePoint == SIMD2(38.25, 29.25))
        ctx.document.updateLayer(layer.id) { $0.locks = .all }
        move.mouseDown(pointer(30, 25), ctx)
        move.mouseUp(pointer(40, 45), ctx)
        #expect(ctx.document.activeLayer?.psdReferencePoint == moved.psdReferencePoint)
        #expect(ctx.document.activeLayer?.raster?.offset == moved.raster?.offset)
        #expect(ctx.commits == ["Move"])
    }

    @Test func aGroupPivotFollowsItsChildrenThroughNudgeAndFreeTransform() throws {
        let child = Layer.pixels("Subject", buffer: PixelBuffer(width: 20, height: 20, fill: selectionRed),
                                 at: IntPoint(x: 10, y: 10))
        var group = Layer.group("Group", children: [child])
        group.psdReferencePoint = SIMD2(12.125, 16.625)
        let ctx = SelectionTestContext(Document(size: size, layers: [group]))
        let move = ctx.tool(for: .move)
        #expect(move.keyDown(.right, modifiers: .shift, ctx))
        #expect(ctx.document.layer(child.id)?.raster?.offset == IntPoint(x: 20, y: 10))
        #expect(ctx.document.layer(group.id)?.psdReferencePoint == SIMD2(22.125, 16.625))

        ctx.options.selection.interpolation = .nearestNeighbor
        SelectionTools.beginFreeTransform(ctx)
        try #require(move.hasPendingState)
        move.mouseDown(pointer(40, 30), ctx)
        move.mouseUp(pointer(60, 50), ctx)
        #expect(move.keyDown(.return, modifiers: [], ctx))
        #expect(ctx.committedDocument.layer(child.id)?.raster?.contentBounds() == IntRect(x: 20, y: 10, width: 40, height: 40))
        #expect(ctx.committedDocument.layer(group.id)?.psdReferencePoint == SIMD2(24.25, 23.25))
        #expect(ctx.commits == ["Move", "Free Transform"])
    }

    @Test func aPivotAloneCannotMoveOrTransformAnEmptyGroup() {
        var group = Layer.group("Empty")
        group.psdReferencePoint = SIMD2(12.125, 16.625)
        let ctx = SelectionTestContext(Document(size: size, layers: [group]))
        let move = ctx.tool(for: .move)
        #expect(move.keyDown(.right, modifiers: [], ctx))
        SelectionTools.beginFreeTransform(ctx)
        #expect(!move.hasPendingState)
        #expect(ctx.document.layer(group.id)?.psdReferencePoint == group.psdReferencePoint)
        #expect(ctx.commits.isEmpty)
    }

    @Test func pivotFollowsProjectionAndTheReachableWarpSurface() throws {
        let rect = IntRect(x: 8, y: 4, width: 40, height: 20)
        let quad = [CGPoint.zero, CGPoint(x: 40, y: 0), CGPoint(x: 30, y: 20), CGPoint(x: 10, y: 20)]
        let map = try #require(ImageMapping(source: rect, quad: quad))
        var layer = Layer.pixels("Paint")
        layer.psdReferencePoint = SIMD2(48, 24)
        #expect(VectorMaskGeometry.apply(&layer, mapping: map))
        let moved = try #require(layer.psdReferencePoint)
        #expect(abs(moved.x - 30) < 1e-9 && abs(moved.y - 20) < 1e-9)
        let warp = try #require(WarpSurface(.identity, over: rect.cgRect, through: map.forward))
        layer.psdReferencePoint = SIMD2(18, 14)
        #expect(VectorMaskGeometry.bend(&layer, by: warp))
        #expect(layer.psdReferencePoint == warp.point(SIMD2(0.25, 0.5)))
        layer.psdReferencePoint = SIMD2(-100, 20)
        #expect(VectorMaskGeometry.bend(&layer, by: warp))
        #expect(layer.psdReferencePoint == SIMD2(-100, 20))
    }

    @Test func moveAutoSelectsTopOpaqueLayerAndMovesMultipleLayers() {
        let bottom = Layer.pixels("Bottom", buffer: PixelBuffer(width: 30, height: 20, fill: selectionRed))
        let top = Layer.pixels("Top", buffer: PixelBuffer(width: 10, height: 10, fill: selectionBlue),
                               at: IntPoint(x: 5, y: 5))
        var doc = Document(size: size, layers: [bottom, top])
        doc.setActiveLayer(bottom.id)
        let ctx = SelectionTestContext(doc)
        ctx.options.selection.autoSelectLayer = true
        let move = ctx.tool(for: .move)
        move.mouseDown(pointer(6, 6), ctx)
        move.mouseUp(pointer(6, 6), ctx)
        #expect(ctx.document.activeLayerID == top.id)
        #expect(ctx.commits.isEmpty)

        ctx.document.selectedLayerIDs.insert(bottom.id)
        move.mouseDown(pointer(6, 6), ctx)
        move.mouseUp(pointer(10, 9), ctx)
        #expect(ctx.document.layer(top.id)?.raster?.offset == IntPoint(x: 9, y: 8))
        #expect(ctx.document.layer(bottom.id)?.raster?.offset == IntPoint(x: 4, y: 3))
        #expect(ctx.commits == ["Move"])
    }

    @Test func moveLiftsSelectedPixelsAndPreservesTheRestOfTheLayer() throws {
        let layer = Layer.pixels("Pixels", buffer: PixelBuffer(width: 40, height: 30, fill: selectionRed))
        var doc = Document(size: size, layers: [layer])
        doc.selection = Selection(rect: IntRect(x: 5, y: 5, width: 10, height: 10), canvas: size)
        let ctx = SelectionTestContext(doc)
        let move = ctx.tool(for: .move)
        move.mouseDown(pointer(8, 8), ctx)
        move.mouseUp(pointer(58, 28), ctx)
        let raster = try #require(ctx.document.activeLayer?.raster)
        #expect(raster.pixel(atDocument: IntPoint(x: 8, y: 8)).w == 0)
        #expect(raster.pixel(atDocument: IntPoint(x: 18, y: 10)) == selectionRed.premultiplied)
        #expect(raster.pixel(atDocument: IntPoint(x: 58, y: 28)) == selectionRed.premultiplied)
        #expect(ctx.document.selection?.bounds == IntRect(x: 55, y: 25, width: 10, height: 10))
    }

    @Test func freeTransformPreviewsAndCommitsCornerScaleFromMenu() throws {
        let layer = Layer.pixels("Transform", buffer: PixelBuffer(width: 20, height: 20, fill: selectionRed),
                                 at: IntPoint(x: 10, y: 10))
        let ctx = SelectionTestContext(Document(size: size, layers: [layer]))
        ctx.options.selection.interpolation = .nearestNeighbor
        ctx.selectTool(.hand)
        SelectionTools.beginFreeTransform(ctx)

        let move = ctx.tool(for: .move)
        #expect(ctx.activeID == .move)
        #expect(move.hasPendingState)
        #expect(move.overlay(ctx).contains { if case .handles(let points) = $0 { points.count == 9 } else { false } })
        move.mouseDown(pointer(30, 30), ctx)
        move.mouseDragged(pointer(50, 45), ctx)
        #expect(ctx.document.activeLayer?.raster?.contentBounds() == IntRect(x: 10, y: 10, width: 40, height: 40))
        #expect(ctx.commits.isEmpty)
        move.mouseUp(pointer(50, 45), ctx)
        #expect(move.keyDown(.return, modifiers: [], ctx))
        #expect(ctx.commits == ["Free Transform"])
        #expect(!move.hasPendingState)
        #expect(ctx.committedDocument.activeLayer?.raster?.contentBounds() == IntRect(x: 10, y: 10, width: 40, height: 40))
    }

    /// Without a GPU preview, a box that is back where it began has nothing to show, which isn't a refusal.
    @Test func twoHalfTurnsBringTheAngleBack() throws {
        let layer = Layer.pixels("Transform", buffer: PixelBuffer(width: 20, height: 20, fill: selectionRed),
                                 at: IntPoint(x: 10, y: 10))
        let ctx = SelectionTestContext(Document(size: size, layers: [layer]))
        SelectionTools.beginFreeTransform(ctx)
        let readout = try #require(SelectionTools.transformReadout(ctx))
        for angle in [180.0, 0, 180, 0] {
            SelectionTools.turnOpenTransform(.half, in: ctx)
            #expect(readout.numbers.angle == angle && ctx.messages.isEmpty)
        }
    }

    @Test func freeTransformMovesSelectionAndEscapeRestoresSource() {
        let layer = Layer.pixels("Transform", buffer: PixelBuffer(width: 40, height: 40, fill: selectionRed))
        var doc = Document(size: size, layers: [layer])
        doc.selection = Selection(rect: IntRect(x: 8, y: 8, width: 20, height: 20), canvas: size)
        let ctx = SelectionTestContext(doc)
        SelectionTools.beginFreeTransform(ctx)

        let move = ctx.tool(for: .move)
        move.mouseDown(pointer(18, 18), ctx)
        move.mouseUp(pointer(63, 28), ctx)
        #expect(ctx.document.selection?.bounds == IntRect(x: 53, y: 18, width: 20, height: 20))
        #expect(ctx.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 18, y: 18)).w == 0)
        #expect(move.keyDown(.escape, modifiers: [], ctx))
        #expect(ctx.document.selection?.mask == doc.selection?.mask)
        #expect(ctx.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 18, y: 18)) == selectionRed.premultiplied)
        #expect(ctx.commits.isEmpty)
    }

    @Test func cropRatioReturnAndEscapeWithNondestructiveOffsets() throws {
        let layer = Layer.pixels("Photo", buffer: PixelBuffer(width: size.width, height: size.height, fill: .white))
        let ctx = SelectionTestContext(Document(size: size, layers: [layer]))
        ctx.options.selection.cropRatio = .square
        ctx.options.selection.deleteCroppedPixels = false
        let crop = ctx.tool(for: .crop)
        #expect(crop.overlay(ctx).contains { if case .path(_, .shield) = $0 { true } else { false } })
        crop.mouseDown(pointer(50, 40), ctx)
        crop.mouseUp(pointer(56, 44), ctx)
        #expect(crop.keyDown(.escape, modifiers: [], ctx))
        #expect(ctx.commits.isEmpty)
        #expect(crop.keyDown(.return, modifiers: [], ctx))
        #expect(ctx.document.size == IntSize(width: 80, height: 80))
        #expect(ctx.document.activeLayer?.raster?.offset == IntPoint(x: -10, y: 0))
        #expect(ctx.commits == ["Crop"])
    }

    @Test func transformModifierChangesRecomputeScaleAndCommandHandlesSkew() throws {
        let layer = Layer.pixels("Transform", buffer: PixelBuffer(width: 20, height: 20, fill: selectionRed),
                                 at: IntPoint(x: 10, y: 10))
        let ctx = SelectionTestContext(Document(size: size, layers: [layer]))
        SelectionTools.beginFreeTransform(ctx)
        let tool = ctx.tool(for: .move)
        tool.mouseDown(pointer(30, 30), ctx)
        tool.mouseDragged(pointer(50, 40), ctx)
        #expect(ctx.document.activeLayer?.raster?.contentBounds() == IntRect(x: 10, y: 10, width: 40, height: 40))
        tool.modifiersChanged(.shift, ctx)
        #expect(ctx.document.activeLayer?.raster?.contentBounds() == IntRect(x: 10, y: 10, width: 40, height: 30))
        tool.cancelPending(ctx)
        SelectionTools.beginFreeTransform(ctx)
        tool.mouseDown(pointer(20, 10, .command), ctx)
        tool.mouseUp(pointer(28, 14, .command), ctx)
        let handles = try #require(tool.overlay(ctx).compactMap { item -> [CGPoint]? in
            if case .handles(let points) = item { return points }
            return nil
        }.first)
        #expect(handles[0] == CGPoint(x: 18, y: 10))
        #expect(handles[2] == CGPoint(x: 38, y: 10))
        #expect(handles[4] == CGPoint(x: 30, y: 30))
        tool.commitPending(ctx)
        #expect(ctx.commits == ["Free Transform"])
    }

    /// Type stays type, so its box can slant but not taper.
    @Test func cornerDragsKeepTypeUnderAnAffineMap() throws {
        let text = TextContent(string: "Type", fontSize: 20, origin: CGPoint(x: 20, y: 40))
        let ctx = SelectionTestContext(Document(size: size, layers: [
            Layer(name: "Type", content: .text(text, rendered: TextRenderer.render(text, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba8)))
        ]))
        SelectionTools.beginFreeTransform(ctx)
        let tool = ctx.tool(for: .move)
        func corners() throws -> [CGPoint] {
            let handles = try #require(tool.overlay(ctx).compactMap { item -> [CGPoint]? in
                if case .handles(let points) = item { return points }
                return nil
            }.first)
            return [handles[0], handles[2], handles[4], handles[6]]
        }
        let start = try corners()
        func drag(_ modifiers: ToolModifiers) {
            tool.mouseDown(pointer(start[0].x, start[0].y, modifiers), ctx)
            tool.mouseDragged(pointer(start[0].x + 5, start[0].y - 7, modifiers), ctx)
            tool.mouseUp(pointer(start[0].x + 5, start[0].y - 7, modifiers), ctx)
        }
        drag([.command, .option, .shift])
        #expect(ctx.messages.last == "Convert “Type” to a shape or rasterize it to use perspective.")
        #expect(try corners() == start)

        drag(.command)
        let slanted = try corners()
        #expect(slanted[0] != start[0])
        #expect(slanted[2] == start[2])
        #expect((slanted[0] + slanted[2]).distance(to: slanted[1] + slanted[3]) < 1e-9)
        tool.commitPending(ctx)
        guard case .text(let edited, _) = ctx.document.activeLayer?.content else { Issue.record("The layer should stay type"); return }
        #expect(edited.transform != text.transform)
        #expect(ctx.commits == ["Free Transform"])
    }

    @Test func freeTransformUpdatesEditableShapeTransform() {
        let shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 10, y: 10, width: 30, height: 24))
        let layer = Layer(name: "Shape", content: .shape(shape, rendered: RasterContent()))
        let ctx = SelectionTestContext(Document(size: size, layers: [layer]))
        SelectionTools.beginFreeTransform(ctx)
        let tool = ctx.tool(for: .move)
        tool.mouseDown(pointer(25, 22), ctx)
        tool.mouseUp(pointer(33, 35), ctx)
        tool.commitPending(ctx)
        guard case .shape(let edited, _) = ctx.document.activeLayer?.content
        else { Issue.record("The layer should remain an editable shape"); return }
        #expect(edited.rect == shape.rect)
        #expect(CGPoint(x: 10, y: 10).applying(edited.transform) == CGPoint(x: 18, y: 23))
        #expect(ctx.commits == ["Free Transform"])
    }

    @Test(arguments: [TransformMode.perspective, .distort, .scale])
    func cornerPerspectiveKeepsAnEditableShape(_ mode: TransformMode) throws {
        let bounds = CGRect(x: 10, y: 10, width: 40, height: 30)
        let shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: bounds)
        let layer = Layer(name: "Shape", content: .shape(shape, rendered: RasterContent()))
        let ctx = SelectionTestContext(Document(size: size, layers: [layer]))
        SelectionTools.beginFreeTransform(ctx, mode: mode)
        let tool = ctx.tool(for: .move)
        var modifiers: ToolModifiers = .control
        if mode == .scale { modifiers.formUnion([.command, .option, .shift]) }
        tool.mouseDown(pointer(50, 40, modifiers), ctx)
        tool.mouseDragged(pointer(58, 43, modifiers), ctx)
        tool.mouseUp(pointer(58, 43, modifiers), ctx)
        tool.commitPending(ctx)
        guard case .shape(let edited, let raster) = ctx.document.activeLayer?.content,
              case .cubicPath(let outline) = edited.kind else {
            Issue.record("A corner deformation should commit an editable cubic shape")
            return
        }
        #expect(edited.transform == .identity)
        #expect(outline.subpaths.count == 1)
        #expect(outline.subpaths.first?.anchors.count == 4)
        #expect(outline.subpaths.first?.anchors.allSatisfy { !$0.hasInHandle && !$0.hasOutHandle } == true)
        #expect(!raster.surface.isEmpty)
        #expect(ctx.commits == ["Free Transform"])
    }

    @Test func cropStraightensFromOutsideAndRetainsOffCanvasPixels() throws {
        var pixels = PixelBuffer(width: size.width, height: size.height, fill: .white)
        pixels.setPixel(5, 5, selectionRed.premultiplied)
        let ctx = SelectionTestContext(Document(size: size, layers: [Layer.pixels("Photo", buffer: pixels)]))
        ctx.options.selection.deleteCroppedPixels = false
        let crop = ctx.tool(for: .crop)
        crop.mouseDown(pointer(50, -30), ctx)
        crop.mouseUp(pointer(120, 40, .shift), ctx)
        #expect(crop.keyDown(.return, modifiers: [], ctx))
        #expect(ctx.document.size == size)
        let raster = try #require(ctx.document.activeLayer?.raster)
        let bounds = try #require(raster.contentBounds())
        #expect(bounds.size == IntSize(width: 80, height: 100))
        #expect(bounds.minY == -10)
        #expect(raster.pixel(atDocument: IntPoint(x: 15, y: 84)) == selectionRed.premultiplied)
    }

}
