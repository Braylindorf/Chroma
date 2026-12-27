import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// The pen, anchor and path selection tools on the outline of an active curved shape layer.
@MainActor @Suite(.serialized) struct ShapeOutlineEditingTests {
    private nonisolated static let turned = CGAffineTransform(translationX: 60, y: 10).rotated(by: .pi / 6).scaledBy(x: 1.5, y: 0.75)

    private static func curve() -> Subpath {
        Subpath(anchors: [
            PathAnchor(CGPoint(x: 3.1, y: 7.3), in: CGPoint(x: 1.7, y: 20.9), out: CGPoint(x: 12.3, y: 1.1)),
            PathAnchor(CGPoint(x: 40.7, y: 6.9)),
            PathAnchor(CGPoint(x: 41.3, y: 50.1)),
            PathAnchor(CGPoint(x: 4.9, y: 48.7))
        ], isClosed: true)
    }

    private func fixture(_ transform: CGAffineTransform = .identity, subpaths: [Subpath]? = nil, format: PixelFormat = .rgba8,
                         configure: (inout ChromaCore.Document, LayerID) -> Void = { _, _ in }) throws -> PenShapeFixture {
        var document = ChromaCore.Document(size: IntSize(width: 160, height: 140), pixelFormat: format, background: .clear)
        var shape = ShapeContent(kind: .cubicPath(try #require(CubicOutline(subpaths: subpaths ?? [Self.curve()]))), rect: .zero,
                                 fill: RGBA(r: 0, g: 0, b: 1))
        shape.transform = transform
        let layer = Layer(name: "Curve", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: document.colorSpace, format: format)))
        document.layers.append(layer)
        document.setActiveLayer(layer.id)
        configure(&document, layer.id)
        return try PenShapeFixture(document)
    }

    private func at(_ point: CGPoint, _ t: CGAffineTransform) -> CGPoint { point.applying(t) }
    private func near(_ a: CGPoint?, _ b: CGPoint) -> Bool { a.map { hypot($0.x - b.x, $0.y - b.y) < 1e-6 } ?? false }

    @Test(arguments: [CGAffineTransform.identity, turned])
    func directSelectionEditsThroughTheTransform(t: CGAffineTransform) throws {
        let f = try fixture(t), s = f.session, before = Self.curve(), drawn = f.raster
        s.setActiveTool(.directSelection)
        #expect(f.tool.overlay(s).contains { if case .pathGeometry(let path, _) = $0 { self.near(path.subpaths.first?.anchors[2].point, self.at(before.anchors[2].point, t)) } else { false } })
        let from = at(before.anchors[2].point, t), to = from + CGPoint(x: 13, y: 9)
        f.dragged(from, to)
        var after = try #require(f.outline?.first)
        #expect(near(at(after.anchors[2].point, t), to))
        #expect(after.anchors[0] == before.anchors[0] && after.anchors[1] == before.anchors[1] && after.anchors[3] == before.anchors[3],
                "anchors that stay keep their stored coordinates")
        #expect(f.step == 1 && s.history.current.name == "Direct Selection" && s.document.workPath == nil)
        #expect(f.shape?.transform == t && f.active?.name == "Curve")
        try f.checkPixels()

        // A handle of a selected anchor.
        f.click(at(before.anchors[0].point, t).x, at(before.anchors[0].point, t).y)
        let handle = at(before.anchors[0].outHandle, t)
        f.dragged(handle, handle + CGPoint(x: 5, y: -6))
        after = try #require(f.outline?.first)
        #expect(near(at(after.anchors[0].outHandle, t), handle + CGPoint(x: 5, y: -6)))
        #expect(after.anchors[0].point == before.anchors[0].point && after.anchors[0].inHandle == before.anchors[0].inHandle)

        // Arrow keys move in document pixels.
        #expect(f.key(.right) && f.key(.down, .shift))
        after = try #require(f.outline?.first)
        #expect(near(at(after.anchors[0].point, t), at(before.anchors[0].point, t) + CGPoint(x: 1, y: 10)))
        #expect(f.step == 4)
        try f.checkPixels()
        f.checkSettled()
        for _ in 0..<4 { s.undo() }
        #expect(f.outline == [before] && f.raster?.surface.tiles.keys == drawn?.surface.tiles.keys)
        try f.checkPixels("undone")
        for _ in 0..<4 { s.redo() }
        try f.checkPixels("redone")
    }

    @Test(arguments: [CGAffineTransform.identity, turned])
    func anchorToolsAddConvertAndDelete(t: CGAffineTransform) throws {
        let f = try fixture(t), s = f.session, before = Self.curve()
        let middle = at(CGPoint(x: 41, y: 28.5), t), corner = at(before.anchors[2].point, t)
        s.setActiveTool(.addAnchorPoint)
        f.click(middle.x, middle.y)
        #expect(f.outline?.first?.anchors.count == 5 && near(f.outline?.first.map { at($0.anchors[2].point, t) }, middle))
        s.setActiveTool(.convertPoint)
        f.dragged(corner, corner + CGPoint(x: 8, y: 4))
        #expect(f.outline?.first?.anchors[3].kind == .smooth)
        s.setActiveTool(.deleteAnchorPoint)
        f.click(middle.x, middle.y)
        #expect(f.outline?.first?.anchors.count == 4 && f.step == 3)
        try f.checkPixels()

        // The Pen adds, deletes, moves with Command and converts with Option, whichever of Path and Shape is chosen.
        s.setActiveTool(.pen)
        for shapes in [false, true] {
            if shapes { s.options.vector = try s.options.vector.drawingPenShapes() }
            let step = f.step, top = at(before.anchors[1].point, t)
            f.move(top.x, top.y)
            #expect(f.tool.cursor(s) == .penDelete)
            f.click(top.x, top.y)
            #expect(f.outline?.first?.anchors.count == 3)
            s.undo()
            f.dragged(top, top + CGPoint(x: 4, y: -5), .command)
            #expect(near(f.outline?.first.map { at($0.anchors[1].point, t) }, top + CGPoint(x: 4, y: -5)))
            f.dragged(top + CGPoint(x: 4, y: -5), top + CGPoint(x: 14, y: -5), .option)
            #expect(f.outline?.first?.anchors[1].kind == .smooth)
            s.undo()
            s.undo()
            #expect(f.step == step && s.document.workPath == nil && f.names.count == 2)
        }
        f.checkSettled()
    }

    @Test func pathSelectionMovesDuplicatesAndDeletesContours() throws {
        let square = Subpath(anchors: [(10, 10), (40, 10), (40, 40), (10, 40)].map { PathAnchor(CGPoint(x: $0.0, y: $0.1)) }, isClosed: true)
        var second = square
        for i in second.anchors.indices { second.anchors[i].translate(by: CGPoint(x: 50, y: 0)) }
        let f = try fixture(Self.turned, subpaths: [square, second]), s = f.session, t = Self.turned
        s.setActiveTool(.pathSelection)
        let inside = at(CGPoint(x: 25, y: 25), t)
        f.dragged(inside, inside + CGPoint(x: 3.5, y: 6))
        #expect(near(f.outline.map { at($0[0].anchors[0].point, t) }, at(square.anchors[0].point, t) + CGPoint(x: 3.5, y: 6)))
        #expect(f.outline?[1] == second)
        f.dragged(inside + CGPoint(x: 3.5, y: 6), inside + CGPoint(x: 3.5, y: 40), .option)
        #expect(f.outline?.count == 3)
        try f.checkPixels()
        #expect(f.key(.delete))
        #expect(f.outline?.count == 2 && s.history.current.name == "Delete Path Components")
        try f.checkPixels()

        // Moving every contour by whole pixels keeps the pixels that are drawn.
        f.click(at(CGPoint(x: 75, y: 25), t).x, at(CGPoint(x: 75, y: 25), t).y, .shift)
        let moved = at(CGPoint(x: 25, y: 25), t) + CGPoint(x: 3.5, y: 6)
        f.click(moved.x, moved.y, .shift)
        let tiles = f.raster?.surface.tiles.mapValues(\.version)
        #expect(f.key(.left, .shift))
        #expect(f.raster?.surface.tiles.mapValues(\.version) == tiles)
        #expect(near(f.outline.map { at($0[1].anchors[0].point, t) }, at(second.anchors[0].point, t) + CGPoint(x: -10, y: 0)))
        f.checkSettled()
    }

    @Test func deletingTheWholeOutlineDeletesItsLayer() throws {
        let f = try fixture(), s = f.session
        s.setActiveTool(.directSelection)
        f.dragged(CGPoint(x: -5, y: -5), CGPoint(x: 60, y: 60))
        #expect(f.key(.delete))
        #expect(f.names == ["Background"] || f.names.count == 1)
        #expect(f.active != nil && f.step == 1)
        f.checkSettled()
        s.undo()
        #expect(f.outline == [Self.curve()])

        let line = Subpath(anchors: [PathAnchor(CGPoint(x: 20, y: 20)), PathAnchor(CGPoint(x: 60, y: 20))])
        let only = try fixture(subpaths: [line]) { document, id in document.layers.removeAll { $0.id != id } }
        only.session.setActiveTool(.deleteAnchorPoint)
        only.click(20, 20)
        #expect(only.session.statusMessage == "A document needs at least one layer." && only.outline == [line] && only.step == 0)
        only.checkSettled()
    }

    /// In Path mode the Pen draws its Work Path as it does beside any other layer, unless it touches the outline.
    @Test func pathModeDrawsAWorkPathBesideTheShape() throws {
        let f = try fixture(), s = f.session
        s.setActiveTool(.pen)
        f.click(100, 100)
        #expect(f.outline == [Self.curve()] && s.document.activePath?.name == "Work Path")
        f.click(120, 100)
        f.click(40.7, 6.9)
        #expect(f.outline == [Self.curve()] && s.document.workPath?.subpaths.map(\.anchors.count) == [3], "a selected path is what the tools edit")
        s.setActiveTool(.directSelection)
        f.dragged(CGPoint(x: 41.3, y: 50.1), CGPoint(x: 50, y: 60))
        #expect(f.outline == [Self.curve()])
        #expect(f.key(.escape))
        f.dragged(CGPoint(x: 41.3, y: 50.1), CGPoint(x: 50, y: 60))
        #expect(near(f.outline?.first?.anchors[2].point, CGPoint(x: 50, y: 60)), "Escape hides the path and the outline takes over")
        s.setActiveTool(.freeformPen)
        s.selectPath(nil)
        f.dragged(CGPoint(x: 100, y: 20), CGPoint(x: 130, y: 20))
        #expect(s.document.activePath?.subpaths.count == 1 && f.outline?.count == 1)
    }

    // MARK: Refusals

    enum Refusal: CaseIterable {
        case pixels, position, hidden, hiddenGroup
        @MainActor var message: String {
            switch self {
            case .pixels: "“Curve” is locked."
            case .position: "“Curve” is locked. Unlock its position to move or resize it."
            case .hidden, .hiddenGroup: "The layer is hidden."
            }
        }
        func apply(_ document: inout ChromaCore.Document, _ id: LayerID) {
            switch self {
            case .pixels: document.updateLayer(id) { $0.locks = [.pixels] }
            case .position: document.updateLayer(id) { $0.locks = [.position] }
            case .hidden: document.updateLayer(id) { $0.isVisible = false }
            case .hiddenGroup:
                guard let layer = document.removeLayer(id) else { return }
                var group = Layer(name: "Group", content: .group(GroupContent(children: [layer])))
                group.isVisible = false
                document.layers.append(group)
                document.setActiveLayer(id)
            }
        }
    }

    @Test(arguments: Refusal.allCases)
    func lockedAndHiddenShapesRefuse(refusal: Refusal) throws {
        let f = try fixture(configure: refusal.apply), s = f.session, before = DocPrint(s.document)
        for tool in [ToolID.addAnchorPoint, .deleteAnchorPoint, .convertPoint, .pathSelection, .directSelection] {
            s.setActiveTool(tool)
            s.showMessage("")
            let start = tool == .addAnchorPoint ? CGPoint(x: 41, y: 28.5) : CGPoint(x: 41.3, y: 50.1)
            f.dragged(start, start + CGPoint(x: 10, y: 10))
            #expect(s.statusMessage == refusal.message, "\(tool.rawValue)")
            f.key(.delete)
            f.key(.right)
            #expect(DocPrint(s.document) == before && f.step == 0 && !f.tool.hasPendingState, "\(tool.rawValue)")
        }
        s.setActiveTool(.pen)
        if refusal == .pixels || refusal == .position {
            f.click(40.7, 6.9)
            #expect(s.statusMessage == refusal.message && DocPrint(s.document) == before)
        } else {
            #expect(f.tool.overlay(s).isEmpty)
        }
    }

    @Test func keysRefuseAShapeLockedAfterItsAnchorsWereSelected() throws {
        let f = try fixture(), s = f.session, id = try #require(f.active?.id)
        s.setActiveTool(.directSelection)
        f.click(41.3, 50.1)
        s.setLocks(id, [.pixels])
        let before = DocPrint(s.document), step = f.step
        for key in [ToolKey.right, .delete] {
            s.showMessage("")
            #expect(f.key(key))
            #expect(s.statusMessage == "“Curve” is locked." && DocPrint(s.document) == before && f.step == step)
        }
    }

    @Test func layersWithoutACurvedOutlineSaySo() throws {
        let f = try fixture { document, _ in
            document.layers.append(Layer(name: "Group", content: .group(GroupContent(children: []))))
            document.setActiveLayer(document.layers.last?.id)
        }
        for tool in [ToolID.addAnchorPoint, .deleteAnchorPoint, .convertPoint, .pathSelection, .directSelection] {
            f.session.setActiveTool(tool)
            f.session.showMessage("")
            f.click(41.3, 50.1)
            #expect(f.session.statusMessage == "Draw or select a path first." && f.step == 0)
        }
    }

    // MARK: Drags

    /// The drag shows pixels rendered off the main thread. Whatever ends it early puts the layer back as it was.
    enum Interruption: CaseIterable { case undo, escape, newLayer, hide, tool, selectLayer, save, close, filter }

    @Test(arguments: Interruption.allCases)
    func interruptedDragsRestoreTheLayer(interruption: Interruption) async throws {
        let f = try fixture(), s = f.session, id = try #require(f.active?.id), before = LayerPrint(try #require(f.active))
        s.perform("Marker") { $0.insert(Layer.pixels("Marker", format: .rgba8), below: id) }
        s.setActiveTool(.directSelection)
        let tool = f.tool
        f.down(41.3, 50.1)
        f.drag(90, 90)
        try #require(tool.hasPendingState)
        #expect(await eventually { f.alpha(70, 70) > 0 })
        #expect(s.committedDocument.layer(id).map(LayerPrint.init) == before)
        let step = f.step
        switch interruption {
        case .undo: s.undo(); #expect(f.step == step, "undo takes the drag, not the step before it")
        case .escape: #expect(f.key(.escape))
        case .newLayer: s.newLayer()
        case .hide: s.setVisibility(id, false); s.setVisibility(id, true)
        case .tool: s.setActiveTool(.brush)
        case .selectLayer: s.selectLayer(s.document.layers[0].id)
        case .save: s.endPendingToolEdits()
        case .close: s.app.present(s); s.endPendingToolEdits(); s.app.close(s)
        case .filter: s.setOpacity(id, 1, commit: true)
        }
        tool.mouseUp(ToolEvent(location: CGPoint(x: 90, y: 90)), s)
        #expect(!tool.hasPendingState)
        #expect(s.document.layer(id).map(LayerPrint.init) == before)
        f.checkSettled("\(interruption)")
        try await Task.sleep(for: .milliseconds(60))
        #expect(s.document.layer(id).map(LayerPrint.init) == before, "a late preview must not land")
    }

    /// The canvas-sized layer is never drawn by a pointer event.
    @Test func dragEventsLeaveTheRenderingToTheWorker() async throws {
        let side = 6000
        let anchors = [(40, 40), (5960, 40), (5960, 5960), (40, 5960)].map { PathAnchor(CGPoint(x: $0.0, y: $0.1)) }
        var document = ChromaCore.Document(size: IntSize(width: side, height: side), background: .clear)
        let shape = ShapeContent(kind: .cubicPath(try #require(CubicOutline(subpaths: [Subpath(anchors: anchors, isClosed: true)]))), rect: .zero)
        let drawn = ShapeRenderer.render(shape, colorSpace: document.colorSpace, format: document.pixelFormat)
        let layer = Layer(name: "Curve", content: .shape(shape, rendered: drawn))
        document.layers.append(layer)
        document.setActiveLayer(layer.id)
        let f = try PenShapeFixture(document), s = f.session
        s.viewport = Viewport(zoom: 0.1, center: CGPoint(x: 3000, y: 3000))
        s.setActiveTool(.directSelection)
        f.down(5960, 5960)
        try #require(f.tool.hasPendingState)
        let versions = drawn.surface.tiles.mapValues(\.version)
        for i in 1...20 { f.drag(5960 - CGFloat(i) * 20, 5960) }
        #expect(f.raster?.surface.tiles.mapValues(\.version) == versions, "the events themselves draw nothing")
        #expect(f.tool.overlay(s).contains { if case .pathGeometry(let path, _) = $0 { path.subpaths[0].anchors[2].point.x == 5560 } else { false } })
        #expect(await eventually { f.alpha(5900, 5900) == 0 })
        // The pixels follow a pointer that never rests, although each render takes longer than an event. In a debug build
        // on a busy machine one render can take most of a minute.
        var x = 5560.0
        #expect(await eventually(within: 300, step: { x -= 0.25; f.drag(x, 5960) }) { f.alpha(5550, 5900) < 1 })
        f.drag(5560, 5960)
        #expect(f.step == 0 && PenShapeFixture.outline(s.committedDocument.layer(layer.id))?[0].anchors == anchors)
        f.up(5560, 5960)
        s.endPendingToolEdits()
        #expect(f.step == 1 && f.outline?[0].anchors[2].point.x == 5560 && f.alpha(5900, 5900) == 0 && f.alpha(5500, 5900) == 1)
    }

    @Test func masksStayAndFormatsAreKept() throws {
        for format in [PixelFormat.rgba16f, .rgba16u, .rgba32f] {
            let f = try fixture(Self.turned, format: format) { document, id in
                var mask = LayerMask(size: document.size, fill: 200)
                mask.isLinked = true
                document.updateLayer(id) { $0.mask = mask }
            }
            let mask = f.active.map(LayerPrint.init)?.mask, start = at(CGPoint(x: 41.3, y: 50.1), Self.turned)
            f.session.setActiveTool(.directSelection)
            f.dragged(start, start + CGPoint(x: 10, y: 12))
            #expect(f.step == 1 && mask != nil && f.active.map(LayerPrint.init)?.mask == mask)
            try f.checkPixels("\(format)")
        }
    }

    @Test func outlinesThatCannotBeDrawnAreRefused() throws {
        let f = try fixture(), s = f.session, before = DocPrint(s.document)
        s.setActiveTool(.directSelection)
        f.dragged(CGPoint(x: 41.3, y: 50.1), CGPoint(x: 60_000, y: 50))
        s.endPendingToolEdits()
        #expect(s.statusMessage == "The path is too complex or contains coordinates outside the supported range.")
        #expect(DocPrint(s.document) == before && f.step == 0)
        f.checkSettled()
    }
}
