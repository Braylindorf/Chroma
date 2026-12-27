import AppKit
import ChromaCore
@testable import ChromaRender
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Metal
import simd
import SwiftUI
import Testing

/// Warp in a real session: what the canvas shows during a bend, and what the commit leaves.
@MainActor
@Suite(.serialized) struct WarpWorkflowTests {
    private static let size = IntSize(width: 200, height: 180)
    private static let rect = IntRect(x: 42, y: 43, width: 72, height: 60)

    private func picture(_ rect: IntRect = Self.rect) -> PixelBuffer {
        var picture = PixelBuffer(size: rect.size)
        for y in 0..<rect.height {
            for x in 0..<rect.width {
                let color = RGBA(r: Float(x) / Float(rect.width), g: Float(y) / Float(rect.height),
                                 b: (x / 9 + y / 9).isMultiple(of: 2) ? 0.6 : 0.3, a: x < 6 ? 0.4 : 1)
                picture.setPixel(x, y, color.premultiplied)
            }
        }
        return picture
    }

    private func pixels(_ name: String = "Picture", format: PixelFormat = .rgba8, at rect: IntRect = Self.rect) -> Layer {
        Layer.pixels(name, buffer: picture(rect), at: rect.origin, format: format)
    }

    private func session(_ layers: [Layer], mode: ColorMode = .rgb, size: IntSize = Self.size) -> EditorSession {
        let defaults = TestDefaults.make("warp")
        let app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        app.toolOptions.selection.interpolation = .bilinear
        let format = layers.lazy.compactMap { $0.raster?.surface.format }.first ?? .rgba8
        var document = ChromaCore.Document(size: size, pixelFormat: format, layers: layers)
        document.colorMode = mode
        document.setActiveLayer(layers[0].id)
        let session = EditorSession(document: document, name: "Warp", app: app, viewDefaults: defaults)
        session.viewport = Viewport(zoom: 1)
        return session
    }

    private func drag(_ session: EditorSession, from: CGPoint, by delta: CGPoint) {
        let tool = session.activeTool
        tool.mouseDown(ToolEvent(location: from, modifiers: .control), session)
        tool.mouseDragged(ToolEvent(location: from + delta, modifiers: .control, timestamp: 1), session)
        tool.mouseUp(ToolEvent(location: from + delta, modifiers: .control, timestamp: 2), session)
    }

    private func choose(_ style: WarpStyle, _ session: EditorSession) throws {
        SelectionTools.setWarpStyle(style, box: try #require(SelectionTools.transformReadout(session)?.box), in: session)
    }

    private func enter(_ value: Double, for field: TransformField, _ session: EditorSession) throws {
        SelectionTools.enterTransformNumber(value, for: field, box: try #require(SelectionTools.transformReadout(session)?.box), in: session)
    }

    private func frame(_ session: EditorSession, _ worker: CanvasPreparation, _ grid: DisplayGrid = .full) throws -> PixelBuffer {
        let frame = try #require(try worker.prepare(session.document, dirty: .zero, selection: session.document.selection,
                                                    pixelFormat: .rgba16Float,
                                                    target: CanvasTarget(rect: session.document.bounds, grid: grid),
                                                    transform: session.transformPreview))
        let context = MetalContext.shared, source = frame.image
        let texture = try context.makeTexture(width: source.width, height: source.height)
        let command = try context.makeFrameCommand(label: "Read Warp test frame")
        let blit = try #require(command.makeBlitCommandEncoder())
        blit.copy(from: source, origin: .init(), size: .init(width: texture.width, height: texture.height, depth: 1),
                  to: texture, origin: .init())
        blit.endEncoding()
        try command.complete()
        return context.readback(texture)
    }

    private func error(_ a: PixelBuffer, _ b: PixelBuffer) -> (largest: Float, at: IntPoint, over: Int) {
        var largest: Float = 0, at = IntPoint.zero, over = 0
        for y in 0..<min(a.height, b.height) {
            for x in 0..<min(a.width, b.width) {
                let difference = simd_abs(a.pixel(x, y) - b.pixel(x, y)).max()
                if difference > 0.025 { over += 1 }
                if difference > largest { (largest, at) = (difference, IntPoint(x: x, y: y)) }
            }
        }
        return (largest, at, over)
    }

    /// Commits the open warp, and checks that it looks as it did, is one step and can be undone.
    private func commit(_ session: EditorSession, tolerance: Float = 0.025, atMost odd: Int = 0, _ comment: Comment? = nil,
                        _ location: SourceLocation = #_sourceLocation) throws {
        let worker = CanvasPreparation(compositor: Compositor())
        let sample = try #require(session.transformPreview, sourceLocation: location)
        #expect(sample.warp != nil, comment, sourceLocation: location)
        let before = session.document, steps = session.history.entries.count
        let preview = try frame(session, worker)
        session.activeTool.commitPending(session)
        #expect(session.transformPreview == nil && !session.isFreeTransforming, comment, sourceLocation: location)
        #expect(session.history.entries.count == steps + 1 && session.history.current.name == "Warp", comment, sourceLocation: location)
        let committed = try frame(session, worker), bent = session.document
        let miss = error(preview, committed)
        #expect(miss.largest <= tolerance || (miss.over <= odd && miss.largest <= 0.07), "\(comment?.description ?? "") at \(miss.at), \(miss.over) pixels", sourceLocation: location)
        session.undo()
        let restored = try frame(session, worker)
        #expect(error(preview, restored).largest > 0.1, comment, sourceLocation: location)
        for layer in before.allLayers {
            #expect(session.document.layer(layer.id)?.raster?.surface.storageRevision == layer.raster?.surface.storageRevision,
                    comment, sourceLocation: location)
            #expect(session.document.layer(layer.id)?.mask?.revision == layer.mask?.revision, comment, sourceLocation: location)
        }
        session.redo()
        #expect(error(committed, try frame(session, worker)).largest == 0, comment, sourceLocation: location)
        #expect(session.document.selection?.mask == bent.selection?.mask, comment, sourceLocation: location)
    }

    // MARK: Preview and commit

    @Test(arguments: WarpStyle.presets) func aPresetPreviewsItsCommit(_ style: WarpStyle) throws {
        for (bend, horizontal, vertical) in [(50.0, 0.0, 0.0), (-35, 20, 0), (100, 0, -40), (0, -30, 25)] {
            let session = session([pixels()])
            session.beginLayerTransform(.warp)
            try choose(style, session)
            try enter(bend, for: .bend, session)
            try enter(horizontal, for: .horizontalDistortion, session)
            try enter(vertical, for: .verticalDistortion, session)
            try commit(session, "\(style) \(bend) \(horizontal) \(vertical)")
        }
    }

    @Test(arguments: [(PixelFormat.rgba8, ColorMode.rgb), (.rgba16u, .rgb), (.rgba16f, .rgb), (.rgba32f, .rgb),
                      (.rgba8, .grayscale), (.rgba16u, .grayscale), (.rgba16u, .lab)])
    func everyDepthAndModeKeepsItsStorage(_ format: PixelFormat, _ mode: ColorMode) throws {
        let session = session([pixels(format: format)], mode: mode)
        session.beginLayerTransform(.warp)
        drag(session, from: CGPoint(x: 78, y: 73), by: CGPoint(x: 13.4, y: -17.2))
        try commit(session)
        #expect(session.document.activeLayer?.raster?.surface.format == format)
        #expect(session.document.pixelFormat == format && session.document.colorMode == mode)
    }

    /// The grid goes where the box is: in perspective, scaled and turned, or after more of both.
    @Test func theGridFollowsTheBox() throws {
        let session = session([pixels()])
        session.beginLayerTransform(.scale)
        drag(session, from: CGPoint(x: 114, y: 103), by: CGPoint(x: 18, y: 12))
        session.beginLayerTransform(.perspective)
        drag(session, from: try #require(session.transformPreview?.quad[1]), by: CGPoint(x: 2, y: 9))
        let quad = try #require(session.transformPreview?.quad)
        session.beginLayerTransform(.warp)
        let grid = try #require(session.transformPreview?.grid)
        #expect(session.transformPreview?.quad == quad && session.transformPreview?.warp == nil)
        for (handle, corner) in zip(grid.handles, quad) { #expect(handle.distance(to: corner) < 1e-9) }
        drag(session, from: grid.handles[4], by: CGPoint(x: -3, y: -14))
        #expect(session.transformPreview?.quad == quad, "bending leaves the box where it is")
        let dragged = try #require(session.transformPreview?.warp?.handles[4])
        #expect(dragged.distance(to: grid.handles[4] + CGPoint(x: -3, y: -14)) < 1e-6, "the handle stays under the pointer")
        session.beginLayerTransform(.rotate)
        #expect(session.transformPreview?.grid == nil && session.transformPreview?.warp != nil)
        drag(session, from: TransformPreview.rotationHandle(for: quad, zoom: 1), by: CGPoint(x: 14, y: 5))
        let turned = try #require(session.transformPreview)
        #expect(turned.quad != quad && turned.warp != nil)
        try enter(80, for: .width, session)
        session.turnActiveLayer(.clockwise90)
        try commit(session)
    }

    /// A press inside takes the surface by that point, and a corner takes what is beside it.
    @Test func handlesAndTheSurfaceStayUnderThePointer() throws {
        let session = session([pixels()])
        session.beginLayerTransform(.warp)
        let rest = try #require(WarpSurface(.identity, over: Self.rect.cgRect, through: matrix_identity_double3x3))
        // A click or a press outside the grid does nothing.
        drag(session, from: CGPoint(x: 80, y: 70), by: .zero)
        drag(session, from: CGPoint(x: 150, y: 150), by: CGPoint(x: -40, y: -50))
        #expect(session.transformPreview == nil && SelectionTools.transformReadout(session)?.warpStyle == .flat)

        drag(session, from: CGPoint(x: 91.5, y: 60.25), by: CGPoint(x: 12.5, y: -9))
        var surface = try #require(session.transformPreview?.warp)
        let place = SIMD2((91.5 - 42) / 72, (60.25 - 43) / 60)
        #expect(simd_distance(surface.point(place), SIMD2(104, 51.25)) < 1e-9)
        #expect(SelectionTools.transformReadout(session)?.warpStyle == .custom)
        // The same point again, from where it is now.
        drag(session, from: CGPoint(x: 104, y: 51.25), by: CGPoint(x: -3, y: 20))
        surface = try #require(session.transformPreview?.warp)
        #expect(simd_distance(surface.point(place), SIMD2(101, 71.25)) < 1e-6)

        session.activeTool.cancelPending(session)
        session.beginLayerTransform(.warp)
        drag(session, from: rest.handles[2], by: CGPoint(x: 21, y: 13))
        surface = try #require(session.transformPreview?.warp)
        let moved = zip(surface.controls, rest.controls).map { $0 - $1 }
        for (index, travel) in moved.enumerated() {
            let goes = [15, 14, 11, 10].contains(index)
            #expect(simd_distance(travel, goes ? SIMD2(21, 13) : .zero) < 1e-9, "\(index)")
        }
        drag(session, from: surface.handles[5], by: CGPoint(x: -4, y: -19))
        let next = try #require(session.transformPreview?.warp)
        #expect(zip(next.controls, surface.controls).enumerated().allSatisfy { index, pair in
            simd_distance(pair.0 - pair.1, index == 2 ? SIMD2(-4, -19) : .zero) < 1e-9
        }, "an edge point goes alone")
        try commit(session)
    }

    /// A point of the grid snaps to a guide, and Control or an unsnapped drag leaves it alone.
    @Test func handlesSnap() throws {
        for snaps in [true, false] {
            let session = session([pixels()])
            session.modifyWithoutHistory { $0.guides = [Guide(orientation: .vertical, position: 130)] }
            session.beginLayerTransform(.warp)
            let tool = session.activeTool, modifiers: ToolModifiers = snaps ? [] : .control
            tool.mouseDown(ToolEvent(location: CGPoint(x: 114, y: 43), modifiers: modifiers), session)
            tool.mouseDragged(ToolEvent(location: CGPoint(x: 128.4, y: 20), modifiers: modifiers, timestamp: 1), session)
            #expect(session.transformPreview?.warp?.handles[1].x == (snaps ? 130 : 128.4))
            tool.modifiersChanged(snaps ? .control : [], session)
            #expect(session.transformPreview?.warp?.handles[1].x == (snaps ? 128.4 : 130))
        }
    }

    // MARK: What is bent

    enum Mask: CaseIterable { case bytes, words, outline, both }

    private func add(_ mask: Mask, to layer: inout Layer, linked: Bool) throws {
        if mask != .outline {
            var pixels = LayerMask(size: IntSize(width: 50, height: 44), origin: IntPoint(x: 50, y: 50))
            let ramp = (0..<(50 * 44)).map { UInt16(($0 % 50) * 1300) }
            if mask == .words { pixels.setWordBuffer(GrayMask16(size: IntSize(width: 50, height: 44), data: ramp)) } else {
                pixels.buffer = GrayBuffer(width: 50, height: 44, data: ramp.map { UInt8($0 >> 8) })
            }
            pixels.defaultValue = 60
            pixels.isLinked = linked
            pixels.touch()
            layer.mask = pixels
        }
        if mask == .outline || mask == .both {
            let points = [CGPoint(x: 48, y: 50), CGPoint(x: 106, y: 56), CGPoint(x: 96, y: 98), CGPoint(x: 60, y: 92)]
            let path = VectorPath(name: "Clip", subpaths: [Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)])
            layer.vectorMask = try #require(VectorMask(path: path, isLinked: linked))
        }
    }

    @Test(arguments: Mask.allCases, [PixelFormat.rgba8, .rgba16u])
    func linkedMasksBendWithTheLayer(_ mask: Mask, _ format: PixelFormat) throws {
        for linked in [true, false] {
            var layer = pixels(format: format)
            try add(mask, to: &layer, linked: linked)
            let session = session([layer])
            session.beginLayerTransform(.warp)
            try choose(.arc, session)
            // A vector mask is previewed from its outline on both sides, so its edges are the same.
            try commit(session, "\(mask) \(linked)")
            let after = try #require(session.document.activeLayer)
            #expect((after.mask?.revision != layer.mask?.revision) == (linked && layer.mask != nil))
            #expect((after.vectorMask != layer.vectorMask) == (linked && layer.vectorMask != nil))
            #expect(after.mask?.is16Bit == layer.mask?.is16Bit && after.mask?.defaultValue == layer.mask?.defaultValue)
        }
    }

    @Test(arguments: [false, true]) func styledLinkedMasksPreviewTheirWarp(pixelHides: Bool) throws {
        var layer = pixels(format: .rgba16u)
        try add(.both, to: &layer, linked: true)
        layer.layerMaskHidesEffects = pixelHides
        layer.vectorMaskHidesEffects = !pixelHides
        layer.style = LayerStyle()
        layer.style?.dropShadow = DropShadowEffect()
        layer.style?.dropShadow?.distance = 12
        layer.style?.dropShadow?.size = 5
        let session = session([layer])
        session.beginLayerTransform(.warp)
        try choose(.arc, session)
        try commit(session, tolerance: 0.029, atMost: 12)
    }

    /// Several layers, and a group with its own mask, clipped layers and an adjustment, share one grid.
    @Test(arguments: [false, true]) func severalLayersShareOneGrid(_ grouped: Bool) throws {
        let first = pixels("First", at: IntRect(x: 30, y: 40, width: 60, height: 50))
        var second = pixels("Second", at: IntRect(x: 84, y: 70, width: 50, height: 44))
        second.opacity = 0.7
        var adjustment = Layer(name: "Invert", content: .adjustment(.invert))
        var mask = LayerMask(size: IntSize(width: 30, height: 30), origin: IntPoint(x: 70, y: 60))
        mask.defaultValue = 0
        mask.touch()
        adjustment.mask = mask
        var clip = pixels("Clipped", at: IntRect(x: 36, y: 60, width: 40, height: 20))
        clip.isClippingMask = true
        let session: EditorSession
        if grouped {
            var group = Layer.group("Group", children: [first, clip, second, adjustment])
            var around = LayerMask(size: IntSize(width: 80, height: 60), origin: IntPoint(x: 40, y: 46))
            around.defaultValue = 0
            around.touch()
            group.mask = around
            session = self.session([group])
        } else {
            session = self.session([first, second])
            session.modifyWithoutHistory { $0.selectedLayerIDs = [first.id, second.id] }
        }
        session.beginLayerTransform(.warp)
        #expect(session.activeTool.overlay(session).contains { if case .handles(let points) = $0 { points.count == 12 } else { false } })
        drag(session, from: CGPoint(x: 80, y: 75), by: CGPoint(x: 11, y: -19))
        drag(session, from: CGPoint(x: 30, y: 40), by: CGPoint(x: -8, y: 12))
        try commit(session)
        for layer in [first, second] {
            #expect(session.document.layer(layer.id)?.raster?.surface.storageRevision != layer.raster?.surface.storageRevision)
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f]) func selectedPixelsBendAlone(_ format: PixelFormat) throws {
        for feathered in [false, true] {
            let session = session([pixels(format: format)])
            let area = IntRect(x: 56, y: 52, width: 44, height: 40)
            var selection = Selection(rect: area, canvas: Self.size)
            if feathered {
                var mask = selection.mask
                for y in area.minY..<area.maxY { mask[area.minX, y] = 120 }
                selection = Selection(mask: mask)
            }
            session.modifyWithoutHistory { $0.selection = selection }
            session.beginLayerTransform(.warp)
            try choose(.bulge, session)
            try enter(80, for: .bend, session)
            try commit(session, "\(format) feathered \(feathered)")
            let after = session.document, raster = try #require(after.activeLayer?.raster)
            // It reaches further out, its selection goes along and what wasn't selected stays.
            let bounds = try #require(after.selection?.bounds)
            #expect(bounds.minY < area.minY - 8 && bounds.maxY > area.maxY + 8 && abs(bounds.minX - area.minX) <= 1)
            let before = try #require(session.history.entries[0].document.activeLayer?.raster)
            #expect(raster.pixel(atDocument: IntPoint(x: 46, y: 70)) == before.pixel(atDocument: IntPoint(x: 46, y: 70)))
            session.activeTool.cancelPending(session)
            #expect(session.document.selection?.bounds == bounds)
        }
    }

    /// A shape stays an outline that can be edited, with its fill, stroke and 16-bit drawing.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u]) func shapesKeepTheirOutlines(_ format: PixelFormat) throws {
        for kind in [ShapeKind.ellipse, .rectangle(cornerRadius: 9), .polygon(sides: 5, starInset: 0.4)] {
            var shape = ShapeContent(kind: kind, rect: CGRect(x: 48, y: 50, width: 70, height: 54), fill: RGBA(r: 0.8, g: 0.2, b: 0.1, a: 1))
            shape.stroke = .black
            shape.strokeWidth = 4
            let space = ColorProfile.sRGB.cgColorSpace
            let layer = Layer(name: "Shape", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: space, format: format)))
            let session = session([layer])
            session.beginLayerTransform(.warp)
            try choose(.flag, session)
            // Until it is applied the shape is bent as pixels. Then its outline is bent and its stroke is drawn anew, as wide as
            // it was, so only what is well inside and outside is the same.
            let worker = CanvasPreparation(compositor: Compositor()), preview = try frame(session, worker)
            session.activeTool.commitPending(session)
            #expect(session.history.current.name == "Warp")
            guard case .shape(let bent, _) = session.document.activeLayer?.content else { Issue.record("not a shape"); continue }
            #expect(bent.kind.isCubicPath && bent.fill == shape.fill && bent.stroke == shape.stroke && bent.strokeWidth == 4)
            let committed = try frame(session, worker)
            var same = 0
            for y in 0..<committed.height {
                for x in 0..<committed.width where simd_abs(preview.pixel(x, y) - committed.pixel(x, y)).max() < 0.08 { same += 1 }
            }
            #expect(Double(same) > 0.97 * Double(committed.width * committed.height), "\(kind)")
            session.undo()
            guard case .shape(let before, _) = session.document.activeLayer?.content else { Issue.record("not a shape"); continue }
            #expect(before == shape)
        }
    }

    /// A folded grid covers everything between its outlines, and shows what is below where its top sheet is clear.
    @Test func foldsHaveNoHoles() throws {
        var solid = PixelBuffer(width: Self.rect.width, height: Self.rect.height, fill: RGBA(r: 1, g: 0, b: 0, a: 1))
        for y in 0..<solid.height { for x in 40..<solid.width { solid.setPixel(x, y, SIMD4(0, 0, 1, 1)) } }
        let session = session([Layer.pixels("Solid", buffer: solid, at: Self.rect.origin)])
        session.beginLayerTransform(.warp)
        for (handle, travel) in [(2, CGPoint(x: -60, y: -50)), (5, CGPoint(x: 30, y: 44)), (10, CGPoint(x: 26, y: 30))] {
            drag(session, from: try #require((session.activeTool as? MoveTool)?.openBox as? FreeTransform).grid!.handles[handle], by: travel)
        }
        let surface = try #require(session.transformPreview?.warp), mesh = WarpMesh(surface)
        #expect(mesh.outlines.filter { $0 & WarpMesh.diagonal != 0 || $0 & WarpMesh.right != 0 }.count > mesh.rows, "it folds")
        try commit(session)
        let raster = try #require(session.document.activeLayer?.raster)
        // Every quarter of a pixel that some part of the surface lands in, found without its net.
        let wide = Self.size.width * 2
        var reached = [Bool](repeating: false, count: wide * Self.size.height * 2)
        for v in 0...640 {
            for u in 0...640 {
                let p = surface.point(SIMD2(Double(u), Double(v)) / 640) * 2
                if p.x >= 0, p.y >= 0, p.x < Double(wide), p.y < Double(Self.size.height * 2) { reached[Int(p.y) * wide + Int(p.x)] = true }
            }
        }
        var inside = 0, holes: [IntPoint] = []
        for y in 1..<(Self.size.height - 1) {
            for x in 1..<(Self.size.width - 1) {
                let whole = (0..<4).allSatisfy { reached[(y * 2 + $0 / 2) * wide + x * 2 + $0 % 2] }
                // An outline can clip a corner of a quarter.
                guard whole, (-1...2).allSatisfy({ j in (-1...2).allSatisfy { i in reached[(y * 2 + j) * wide + x * 2 + i] } }) else { continue }
                inside += 1
                if raster.pixel(atDocument: IntPoint(x: x, y: y)).w < 0.93 { holes.append(IntPoint(x: x, y: y)) }
            }
        }
        #expect(holes.isEmpty, "\(holes.prefix(5))")
        #expect(inside > 1000)
    }

    /// A layer over many tiles and several parts of the canvas is bent in blocks that meet.
    @Test func largeLayersMeetAcrossTiles() throws {
        let rect = IntRect(x: 40, y: 30, width: 1220, height: 760)
        let session = session([pixels(at: rect)], size: IntSize(width: 1400, height: 900))
        session.beginLayerTransform(.warp)
        try choose(.twist, session)
        // On an edge this long, one of a pixel's sixteen samples can fall on the other side in Float32.
        try commit(session, atMost: 3)
        let raster = try #require(session.document.activeLayer?.raster), bounds = try #require(raster.contentBounds())
        #expect(bounds.width > 1150 && bounds.height > 700)
        #expect(raster.pixel(atDocument: IntPoint(x: 512, y: 512)).w == 1 && raster.pixel(atDocument: IntPoint(x: 767, y: 256)).w == 1)
    }

    /// The canvas draws one frame after another from what it has, at any zoom.
    @Test func framesFollowTheDragAndTheZoom() throws {
        let rect = IntRect(x: 40, y: 30, width: 900, height: 700)
        var fine = PixelBuffer(size: rect.size)
        for y in 0..<rect.height { for x in 0..<rect.width { fine.setPixel(x, y, (x + y).isMultiple(of: 2) ? SIMD4(1, 1, 1, 1) : SIMD4(0, 0, 0, 1)) } }
        var layer = Layer.pixels("Fine", buffer: fine, at: rect.origin)
        layer.mask = LayerMask(size: IntSize(width: 700, height: 600), origin: IntPoint(x: 100, y: 60))
        layer.mask?.defaultValue = 0
        layer.mask?.touch()
        let session = session([layer], size: IntSize(width: 1024, height: 768))
        session.beginLayerTransform(.warp)
        let worker = CanvasPreparation(compositor: Compositor())
        func fresh(_ grid: DisplayGrid) throws -> PixelBuffer { try frame(session, CanvasPreparation(compositor: Compositor()), grid) }
        for (handle, travel) in [(1, CGPoint(x: 40, y: 90)), (3, CGPoint(x: 70, y: -80)), (5, CGPoint(x: -30, y: 160))] {
            drag(session, from: try #require(session.transformPreview?.grid ?? (session.activeTool as? MoveTool).flatMap { $0.openBox as? FreeTransform }?.grid).handles[handle], by: travel)
            for grid in handle == 5 ? [DisplayGrid.full, DisplayGrid(factor: 4)] : [.full] {
                #expect(error(try frame(session, worker, grid), try fresh(grid)).largest == 0, "\(handle) \(grid.factor)")
            }
        }
        // Reduced, fine detail is as even as in the bent layer.
        let reduced = DisplayGrid(factor: 4), preview = try fresh(reduced)
        session.activeTool.commitPending(session)
        let committed = try fresh(reduced)
        let mean = zip(preview.data, committed.data).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(preview.data.count)
        #expect(mean < 0.005, "\(mean), \(error(preview, committed))")
    }

    // MARK: The session

    @Test func commandsToolsAndUndoInterruptIt() throws {
        let session = session([pixels(), pixels("Other", at: IntRect(x: 120, y: 110, width: 72, height: 60))])
        let before = session.document
        // Nothing bent, no step.
        session.beginLayerTransform(.warp)
        #expect(session.activeTool.keyDown(.return, modifiers: [], session))
        session.beginLayerTransform(.warp)
        try choose(.fish, session)
        try enter(0, for: .bend, session)
        #expect(session.activeTool.keyDown(.return, modifiers: [], session))
        #expect(session.history.entries.count == 1 && !session.isFreeTransforming)
        // Escape, also during a drag.
        session.beginLayerTransform(.warp)
        session.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 80, y: 70)), session)
        session.activeTool.mouseDragged(ToolEvent(location: CGPoint(x: 90, y: 50), timestamp: 1), session)
        #expect(session.transformPreview?.warp != nil)
        #expect(session.activeTool.keyDown(.escape, modifiers: [], session))
        session.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 90, y: 50), timestamp: 2), session)
        #expect(session.transformPreview == nil && session.history.entries.count == 1)
        #expect(session.document.activeLayer?.raster?.surface.storageRevision == before.activeLayer?.raster?.surface.storageRevision)
        // A number that is still in its field counts, and another tool applies the bend.
        session.beginLayerTransform(.warp)
        try choose(.arch, session)
        let box = try #require(SelectionTools.transformReadout(session)?.box)
        SelectionTools.typeTransformNumber(-60, for: .bend, box: box, in: session)
        session.selectTool(.brush)
        #expect(session.history.entries.map(\.name) == ["Open", "Warp"])
        let first = try #require(session.document.activeLayer?.raster)
        // Again bends another layer of the same size the same way.
        let other = session.document.layers[1].id
        session.selectLayer(other)
        #expect(session.transformAgainReason == nil)
        session.transformAgain()
        let second = try #require(session.document.layer(other)?.raster)
        #expect(session.history.current.name == "Transform Again")
        #expect(second.contentBounds() == first.contentBounds()?.offset(by: IntPoint(x: 78, y: 67)))
        for p in [IntPoint(x: 70, y: 70), IntPoint(x: 100, y: 95), IntPoint(x: 50, y: 60)] {
            #expect(first.pixel(atDocument: p) == second.pixel(atDocument: p + IntPoint(x: 78, y: 67)))
        }
        session.undo()
        session.undo()
        #expect(session.history.current.name == "Open")
        #expect(session.document.layers[0].raster?.surface.storageRevision == before.layers[0].raster?.surface.storageRevision)
        // A deleted layer takes its grid along.
        session.selectLayer(before.layers[0].id)
        session.beginLayerTransform(.warp)
        try choose(.rise, session)
        session.deleteLayers([before.layers[0].id])
        #expect(!session.isFreeTransforming && session.transformPreview == nil && session.document.layers.count == 1)
        #expect(!session.history.entries.contains { $0.name == "Warp" && $0.id == session.history.current.id })
    }

    /// Again makes a preset for the box it finds, so an arc on a wide layer is the arc a wide layer gets.
    @Test func againFitsThePresetToTheBox() throws {
        let wide = IntRect(x: 10, y: 120, width: 180, height: 30)
        func bent(again: Bool) throws -> RasterContent {
            let session = session([pixels(), pixels("Wide", at: wide)]), other = session.document.layers[1].id
            if !again { session.selectLayer(other) }
            session.beginLayerTransform(.warp)
            try choose(.arc, session)
            session.activeTool.commitPending(session)
            if again {
                session.selectLayer(other)
                session.transformAgain()
            }
            return try #require(session.document.layer(other)?.raster)
        }
        let first = try bent(again: false), second = try bent(again: true), bounds = try #require(first.contentBounds())
        #expect(second.contentBounds() == bounds && bounds != wide)
        #expect(first.read(documentRect: bounds).data == second.read(documentRect: bounds).data)
    }

    /// The presets and the grid hand over to each other.
    @Test func presetsAndTheGridHandOver() throws {
        let session = session([pixels()])
        session.beginLayerTransform(.warp)
        let readout = try #require(SelectionTools.transformReadout(session))
        try enter(30, for: .bend, session)
        #expect(readout.numbers.bend == 0 && session.transformPreview == nil, "nothing to bend by numbers yet")
        try choose(.arc, session)
        #expect(readout.warpStyle == .arc && readout.numbers.bend == 50)
        try enter(170, for: .bend, session)
        try enter(-20, for: .verticalDistortion, session)
        #expect(readout.numbers.bend == 100 && readout.numbers.verticalDistortion == -20)
        try choose(.wave, session)
        #expect(readout.numbers.bend == 100 && readout.numbers.verticalDistortion == -20, "another preset keeps the numbers")
        let surface = session.transformPreview?.warp
        try choose(.custom, session)
        #expect(session.transformPreview?.warp == surface && readout.numbers.bend == 0, "Custom keeps the grid")
        try choose(.flat, session)
        #expect(session.transformPreview?.warp == nil && session.transformPreview?.isIdentity == true)
        session.activeTool.commitPending(session)
        #expect(session.history.entries.count == 1)
    }

    // MARK: Reasons

    @Test func whatCannotBendSaysWhy() throws {
        let space = ColorProfile.sRGB.cgColorSpace
        let text = TextContent(string: "Type", fontSize: 24, origin: CGPoint(x: 60, y: 80))
        let type = Layer(name: "Type", content: .text(text, rendered: TextRenderer.render(text, colorSpace: space)))
        let pattern = Layer(name: "Weave", content: .patternFill(PatternFill(pattern: Pattern.builtInPresets[0])))
        var locked = pixels("Locked"), hidden = pixels("Hidden")
        locked.locks = .position
        hidden.isVisible = false
        for (layer, reason) in [(type, "Convert “Type” to a shape or rasterize it to warp it."),
                                (pattern, "Rasterize “Weave” to warp its pattern."),
                                (locked, "“Locked” is position-locked."), (hidden, "“Hidden” is hidden.")] {
            let session = session([layer])
            #expect(session.layerTransformReason(.warp) == reason && session.menuFacts.warpTransform == reason)
            session.beginLayerTransform(.warp)
            SelectionTools.beginFreeTransform(session, mode: .warp)
            #expect(!session.isFreeTransforming && session.statusMessage == reason)
        }
        // An open box keeps its mode.
        let session = session([type])
        session.beginLayerTransform(.rotate)
        session.beginLayerTransform(.warp)
        #expect(session.freeTransformMode == .rotate && session.statusMessage == "Convert “Type” to a shape or rasterize it to warp it.")
        // Plates keep the reason Free Transform gives.
        let plates = self.session([pixels()])
        let ink = EditorSession(document: ChromaCore.Document(size: Self.size, inkFormat: .cmyk8, profile: try .generic()), name: "Plates", app: plates.app)
        #expect(ink.layerTransformReason(.warp) == ink.layerTransformReason() && ink.layerTransformReason(.warp) != nil)
        ink.beginLayerTransform(.warp)
        #expect(!ink.isFreeTransforming && ink.statusMessage == "Free Transform is unavailable for native CMYK plates.")
    }

    /// What the grid doesn't cover is never cut off without a word.
    @Test func whatIsPastTheBoxIsRefused() throws {
        var hidden = pixels("Hidden", at: IntRect(x: 120, y: 120, width: 40, height: 40))
        hidden.isVisible = false
        let group = Layer.group("Group", children: [pixels(), hidden])
        var masked = pixels("Masked")
        let points = [CGPoint(x: 20, y: 50), CGPoint(x: 160, y: 56), CGPoint(x: 96, y: 98)]
        masked.vectorMask = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [
            Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)]), isLinked: true))
        var adjustment = Layer(name: "Invert", content: .adjustment(.invert))
        var wide = LayerMask(size: Self.size)
        wide.buffer[190, 170] = 0
        wide.touch()
        adjustment.mask = wide
        for (layers, reason) in [([group], "“Hidden” is hidden and goes past the box. Show it to warp it too."),
                                 ([masked], "The vector mask of “Masked” goes past the box. Unlink it or make it smaller to warp the layer."),
                                 ([Layer.group("Group", children: [pixels(), adjustment])],
                                  "The mask of “Invert” goes past the box. Unlink it or make it smaller to warp the layer.")] {
            let session = session(layers)
            session.beginLayerTransform(.warp)
            #expect(!session.isFreeTransforming && session.statusMessage == reason)
            session.beginLayerTransform(.scale)
            session.beginLayerTransform(.warp)
            #expect(session.freeTransformMode == .scale && session.statusMessage == reason)
        }
        // A mask of a layer with edges of its own hides nothing past them, so it bends as far as the grid goes.
        var large = pixels("Large mask")
        large.mask = wide
        let session = session([large])
        session.beginLayerTransform(.warp)
        try choose(.bulge, session)
        try commit(session)
    }

    @Test func pathsSayWarpIsForLayers() throws {
        let session = session([pixels()])
        let points = [CGPoint(x: 20, y: 50), CGPoint(x: 160, y: 56), CGPoint(x: 96, y: 98)]
        let path = VectorPath(name: "Path 1", subpaths: [Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)])
        session.modifyWithoutHistory { $0.editPath(path) }
        session.selectTool(.pathSelection)
        let reason = "Warp bends layers, not paths. Choose the Move tool first."
        try #require(session.pathTransform != nil)
        #expect(session.layerTransformReason(.warp) == reason && session.layerTransformReason(.perspective) == nil)
        session.beginLayerTransform(.warp)
        #expect(!session.isFreeTransforming && session.statusMessage == reason)
        session.beginLayerTransform()
        session.beginLayerTransform(.warp)
        #expect(session.freeTransformMode == .scale)
    }

    // MARK: Controls

    /// The options bar as an assistive app has it, in both appearances.
    @Test(arguments: [ColorScheme.light, .dark]) func theOptionsBarBendsTheBox(_ scheme: ColorScheme) throws {
        _ = NSApplication.shared
        let session = session([pixels()])
        session.selectTool(.move)
        let view = OptionsBar().environment(session).environment(session.app).environment(\.colorScheme, scheme)
        let bar = HostedPanel(view, size: CGSize(width: 2800, height: OptionMetrics.barHeight), hasKeyboard: true)
        bar.window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        defer { bar.close() }
        func menu(_ label: String) -> HostedPanel.Element? { bar.elements.first { $0.label == label && $0.role == .popUpButton } }
        let fields = ["Bend", "H distort", "V distort"]
        session.beginLayerTransform(.scale)
        #expect(bar.wait { menu("Mode")?.value == "Scale" } && menu("Warp") == nil && bar.field("Bend") == nil)
        session.beginLayerTransform(.warp)
        #expect(bar.wait { menu("Mode")?.value == "Warp" && menu("Warp")?.value == "None" })
        #expect(menu("Warp")?.help.isEmpty == false)
        for label in fields {
            let field = try #require(bar.field(label))
            #expect(!field.isEnabled && field.help.contains("Choose a preset to bend the box by numbers."), "\(label): \(field.help)")
        }
        try choose(.arcUpper, session)
        #expect(bar.wait { menu("Warp")?.value == "Arc Upper" && bar.field("Bend")?.value == "50%" })
        for (label, text) in zip(fields, ["-72.5", "15", "-8"]) {
            #expect(bar.field(label)?.isEnabled == true)
            #expect(bar.type(text, into: label))
            #expect(bar.wait { bar.field(label)?.value == text + "%" }, "\(label)")
        }
        let numbers = try #require(SelectionTools.transformReadout(session)?.numbers)
        #expect(numbers.bend == -72.5 && numbers.horizontalDistortion == 15 && numbers.verticalDistortion == -8)
        #expect(session.transformPreview?.warp != nil)
        // The box's own numbers still place it.
        #expect(bar.type("130", into: "W") && session.transformPreview?.quad[1].x == 124.8)
        drag(session, from: CGPoint(x: 78, y: 73), by: CGPoint(x: 5, y: 5))
        #expect(bar.wait { menu("Warp")?.value == "Custom" && bar.field("Bend")?.isEnabled == false })
        try commit(session)
        #expect(bar.wait { menu("Warp") == nil })
    }
}
