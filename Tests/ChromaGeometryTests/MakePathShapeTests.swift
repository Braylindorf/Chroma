import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

@MainActor @Suite(.serialized) struct MakePathShapeTests {
    private let size = IntSize(width: 80, height: 72)

    private func ring() -> VectorPath {
        let outside = [
            PathAnchor(CGPoint(x: 10, y: 12), out: CGPoint(x: 20, y: 2)),
            PathAnchor(CGPoint(x: 56, y: 12), in: CGPoint(x: 39, y: 4)),
            PathAnchor(CGPoint(x: 56, y: 50)), PathAnchor(CGPoint(x: 10, y: 50))
        ]
        let hole = [
            CGPoint(x: 21, y: 22), CGPoint(x: 21, y: 38),
            CGPoint(x: 41, y: 38), CGPoint(x: 41, y: 22)
        ].map { PathAnchor($0) }
        return VectorPath(name: "Ring", subpaths: [Subpath(anchors: outside, isClosed: true), Subpath(anchors: hole, isClosed: true)])
    }

    private func session(_ document: ChromaCore.Document) -> EditorSession {
        let defaults = TestDefaults.make("make-path-shape")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        return EditorSession(document: document, name: "Make Path Shape", app: app)
    }

    @Test(arguments: [false, true])
    func createsOneSelectedSiblingAndKeepsThePath(saved: Bool) throws {
        var doc = ChromaCore.Document(size: size, background: .clear)
        let path = ring()
        if saved { doc.paths = [path]; doc.activePathID = path.id }
        else { doc.editPath(path) }
        var target = Layer.pixels("Target")
        target.locks = .all
        target.isVisible = false
        target.mask = LayerMask(size: size, fill: 0)
        let group = Layer(name: "Group", content: .group(GroupContent(children: [target])))
        var board = Layer(name: "Board", content: .group(GroupContent(children: [group])))
        board.artboard = Artboard(rect: doc.bounds, background: .transparent)
        doc.layers = [board]
        doc.setActiveLayer(target.id)
        let s = session(doc)
        s.options.vector.fillColor = .white
        s.options.vector.strokeEnabled = true
        s.options.vector.strokeWidth = 3
        s.options.vector.strokeAlignment = .inside
        s.options.vector.shapeAntialiased = false

        s.makeShapeFromActivePath()
        let added = try #require(s.document.activeLayer)
        #expect(added.name == "Shape 1")
        #expect(s.document.layer(group.id)?.children?.map(\.id) == [target.id, added.id])
        #expect(s.document.selectedLayerIDs == [added.id])
        #expect(s.document.activePath == path)
        #expect(s.document.layer(target.id)?.isVisible == false)
        #expect(s.document.layer(target.id)?.locks == .all)
        #expect(s.document.layer(target.id)?.mask?.code(atDocument: .zero) == 0)
        guard case .shape(let shape, let pixels) = added.content, case .cubicPath(let outline) = shape.kind else {
            Issue.record("Expected editable cubic shape"); return
        }
        #expect(outline.subpaths == path.subpaths)
        #expect(shape.fill == .white && shape.stroke == .black && shape.strokeWidth == 3)
        #expect(shape.strokeAlignment == .inside && !shape.antialiased)
        #expect(pixels.pixel(atDocument: IntPoint(x: 15, y: 18)).w == 1)
        #expect(pixels.pixel(atDocument: IntPoint(x: 30, y: 28)).w == 0)
        #expect(MoveTargeting.target(in: s.document.layers, at: IntPoint(x: 15, y: 18), mode: .layer)?.id == added.id)
        #expect(MoveTargeting.target(in: s.document.layers, at: IntPoint(x: 30, y: 28), mode: .layer) == nil)
        #expect(s.history.currentIndex == 1)

        s.undo()
        #expect(s.document.layer(added.id) == nil && s.document.activeLayerID == target.id)
        #expect(s.document.activePath == path)
        s.redo()
        #expect(s.document.activeLayerID == added.id && s.document.activePath == path)
        s.duplicateActiveLayer()
        #expect(s.document.layer(group.id)?.children?.count == 3)
        let duplicate = try #require(s.document.activeLayer)
        #expect(duplicate.id != added.id)
        if case .shape(let copied, _) = duplicate.content { #expect(copied == shape) }
        else { Issue.record("Expected an editable duplicate") }
    }

    @Test(arguments: [BitDepth.eight, .sixteen, .thirtyTwo])
    func imageSizeRedrawsTheShape(depth: BitDepth) throws {
        let format: PixelFormat = depth == .eight ? .rgba8 : depth == .sixteen ? .rgba16u : .rgba32f
        var doc = ChromaCore.Document(size: size, pixelFormat: format, background: .clear)
        doc.editPath(ring())
        let s = session(doc)
        s.options.vector.fillColor = .white
        s.options.vector.shapeAntialiased = false
        s.makeShapeFromActivePath()
        let id = try #require(s.document.activeLayerID)
        s.resizeImage(to: IntSize(width: size.width * 4, height: size.height * 4), interpolation: .bicubic, resolution: 72)
        guard case .shape(let shape, let pixels) = s.document.layer(id)?.content else { Issue.record("The shape stays editable"); return }
        #expect(shape.kind.isCubicPath)
        // The right edge was at 56, and the hole from 21 to 41.
        for (x, covered) in [(39, false), (40, true), (83, true), (84, false), (163, false), (164, true), (223, true), (224, false)] {
            #expect((pixels.pixel(atDocument: IntPoint(x: x, y: 120)).w == 1) == covered, "\(x)")
        }
        s.undo()
        #expect(s.document.size == size && s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 55, y: 30)).w == 1)
    }

    @Test func activeArtboardReceivesTopChild() throws {
        var doc = ChromaCore.Document(size: size, background: .clear)
        doc.editPath(ring())
        ArtboardTools.add(in: &doc, size: size, background: .transparent)
        let board = try #require(doc.activeLayer)
        let s = session(doc)
        s.makeShapeFromActivePath()
        #expect(s.document.layer(board.id)?.children?.last?.id == s.document.activeLayerID)
    }

    @Test func unavailableCommandsDoNotCreateHistory() throws {
        let plain = ChromaCore.Document(size: size)
        let s = session(plain)
        s.makeShapeFromActivePath()
        #expect(s.statusMessage == "Draw or select a path first.")
        #expect(s.history.currentIndex == 0)
        var doc = plain
        let collinear = Subpath(anchors: [PathAnchor(CGPoint(x: 3, y: 4)), PathAnchor(CGPoint(x: 50, y: 4))])
        doc.editPath(VectorPath(name: "Open line", subpaths: [collinear]))
        let strokeOnly = session(doc)
        #expect(strokeOnly.makePathShapeReason != nil)
        PathOps.makeShape(in: strokeOnly)
        #expect(strokeOnly.history.currentIndex == 0)
        strokeOnly.options.vector.strokeEnabled = true
        strokeOnly.options.vector.strokeColor = .clear
        strokeOnly.makeShapeFromActivePath()
        #expect(strokeOnly.history.currentIndex == 0)
        strokeOnly.options.vector.strokeColor = .black
        strokeOnly.options.vector.strokeAlignment = .outside
        strokeOnly.makeShapeFromActivePath()
        #expect(strokeOnly.history.currentIndex == 1)

        for format in [CMYKFormat.cmyk8, .cmyk16] {
            var ink = ChromaCore.Document(size: size, inkFormat: format, profile: try .generic(), background: .paper(format))
            ink.editPath(ring())
            let c = session(ink)
            #expect(c.makePathShapeReason?.contains("native CMYK") == true)
            c.makeShapeFromActivePath()
            #expect(c.history.currentIndex == 0)
            PathOps.makeShape(in: c)
            #expect(c.statusMessage?.contains("native CMYK") == true)
            #expect(c.history.currentIndex == 0)
        }
    }

    /// The control reads this after every path edit, so it costs a pass over the points however the path crosses itself.
    @Test func availabilityReadsALargeTangledPathQuickly() {
        func path(_ points: [(Double, Double)], closed: Bool) -> VectorPath {
            VectorPath(name: "Path", subpaths: [Subpath(anchors: points.map { PathAnchor(CGPoint(x: $0.0, y: $0.1)) }, isClosed: closed)])
        }
        func fills(_ path: VectorPath) -> Bool {
            PathOps.ShapeAvailability(path: path).reason(mode: .rgb, depth: .eight, options: VectorOptions(), foreground: .black) == nil
        }
        #expect(!fills(path([(3, 4), (33, 34), (13, 14)], closed: true)), "every point is on one slanted line")
        #expect(fills(path([(3, 4), (33, 34), (13, 15)], closed: false)))
        var curved = path([(3, 4), (33, 34)], closed: false)
        curved.subpaths[0].anchors[0].inHandle = CGPoint(x: 0, y: 90)
        #expect(!fills(curved), "the handle before an open path's start draws nothing")
        curved.subpaths[0].anchors[0].outHandle = CGPoint(x: 0, y: 90)
        #expect(fills(curved))

        let tangled = path((0..<3000).map { i in
            let angle = Double(i) * 0.7, radius = 100 + 300 * abs(sin(Double(i) * 0.37))
            return (500 + cos(angle) * radius, 500 + sin(angle) * radius)
        }, closed: true)
        let times = (0..<5).map { _ in ContinuousClock().measure { #expect(fills(tangled)) } }
        #expect(times.min()! < .milliseconds(60), "\(times)")
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func controlExposesAvailability(scheme: ColorScheme) async throws {
        _ = NSApplication.shared
        let doc = ChromaCore.Document(size: size)
        let s = session(doc)
        let panel = HostedPanel(PathFamilyControls(tool: .pen).environment(s).environment(\.colorScheme, scheme),
                                size: CGSize(width: 650, height: 55))
        defer { panel.close() }
        func button() -> HostedPanel.Element? { panel.elements.first { $0.label == "Make shape" } }
        #expect(await eventually(step: { panel.settle() }) { button()?.help.contains("Draw or select") == true })
        #expect(button()?.isEnabled == false)
        let path = ring()
        s.perform("Draw path") { $0.editPath(path) }
        #expect(await eventually(step: { panel.settle() }) { button()?.isEnabled == true })
        #expect(button()?.help.contains("Create a shape layer") == true)
        s.options.vector.fillEnabled = false
        #expect(await eventually(step: { panel.settle() }) { button()?.isEnabled == false })
        #expect(button()?.help.contains("visible fill or stroke") == true)
    }

    @Test func exactShapeRerendersFromGeometryAfterTransforms() throws {
        var doc = ChromaCore.Document(size: size, pixelFormat: .rgba16u, background: .clear)
        doc.editPath(ring())
        let s = session(doc)
        s.makeShapeFromActivePath()
        let id = try #require(s.document.activeLayerID)
        func check(_ result: ChromaCore.Document) throws {
            guard case .shape(let shape, let raster)? = result.layer(id)?.content else {
                Issue.record("Expected transformed cubic shape"); return
            }
            let fresh = ShapeRenderer.render(shape, colorSpace: result.colorSpace, format: result.pixelFormat)
            let bounds = try #require(raster.contentBounds())
            #expect(bounds == fresh.contentBounds())
            #expect(raster.surface.format == .rgba16u)
            let matches = (bounds.minY..<bounds.maxY).allSatisfy { y in
                (bounds.minX..<bounds.maxX).allSatisfy { x in
                    let p = IntPoint(x: x, y: y)
                    return raster.pixel(atDocument: p) == fresh.pixel(atDocument: p)
                }
            }
            #expect(matches)
        }

        let scale = CGAffineTransform(scaleX: 1.4, y: 1.2)
        SelectionTools.applyLayerTransform(TransformRepeat(geometry: .affine(scale), interpolation: .bicubic),
                                           named: "Free Transform", in: s)
        #expect(s.history.currentIndex == 2)
        try check(s.document)
        let resized = ImageOps.resizeImage(s.document, to: IntSize(width: 128, height: 144), interpolation: .nearestNeighbor)
        try check(resized)
        #expect(resized.size == IntSize(width: 128, height: 144))
        let cropped = ImageOps.crop(resized, to: IntRect(x: 2, y: 2, width: 126, height: 140), deletePixels: false)
        let turned = ImageOps.rotateCanvas(cropped, .clockwise90)
        let flipped = ImageOps.flipCanvas(turned, horizontal: true)
        // Integer transforms move exact samples. Check shape geometry and pixels stay registered.
        let box = try #require(flipped.layer(id)?.raster?.contentBounds())
        guard case .shape(let shape, _)? = flipped.layer(id)?.content else { Issue.record("Expected a shape"); return }
        let expected = try #require(ShapeRenderer.inkBounds(of: shape))
        #expect(abs(Double(box.minX) - expected.minX) < 2)
        #expect(abs(Double(box.minY) - expected.minY) < 2)
    }

    @Test func copyAndPasteCarryTheRenderedHole() async throws {
        _ = NSApplication.shared
        var doc = ChromaCore.Document(size: size, pixelFormat: .rgba8, background: .clear)
        doc.editPath(ring())
        let source = session(doc)
        source.makeShapeFromActivePath()
        let original = try #require(source.document.activeLayer?.raster?.contentBounds())
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        source.copy(to: board)
        let target = session(ChromaCore.Document(size: size, pixelFormat: .rgba8, background: .clear))
        target.viewport.center = CGPoint(x: 40, y: 36)
        let paste = try #require(target.paste(from: board))
        await paste.value
        let layer = try #require(target.document.activeLayer)
        #expect(layer.kind == .pixels)
        let pixels = try #require(layer.raster)
        let placed = try #require(pixels.contentBounds())
        #expect(placed.size == original.size)
        let shift = placed.origin - original.origin
        #expect(pixels.pixel(atDocument: IntPoint(x: 15, y: 18) + shift).w == 1)
        #expect(pixels.pixel(atDocument: IntPoint(x: 30, y: 28) + shift).w == 0)
    }

    @Test func alignAndArtboardMovementKeepPixelsAndVectorsRegistered() throws {
        var doc = ChromaCore.Document(size: size, background: .clear)
        doc.editPath(ring())
        ArtboardTools.add(in: &doc, size: IntSize(width: 62, height: 62), background: .transparent)
        let board = try #require(doc.activeLayerID)
        let s = session(doc)
        s.makeShapeFromActivePath()
        let id = try #require(s.document.activeLayerID)
        let before = try #require(s.document.activeLayer?.raster?.contentBounds())
        var aligned = s.document
        try LayerAlignment.apply(.align(.left), reference: .canvas, to: &aligned)
        let alignedPixels = try #require(aligned.layer(id)?.raster?.contentBounds())
        #expect(alignedPixels.minX == 0)
        #expect(alignedPixels.size == before.size)
        #expect(aligned.layer(id).flatMap { MoveTargeting.contentBounds(of: $0, documentBounds: aligned.bounds) } == alignedPixels.cgRect)

        let delta = IntPoint(x: 4, y: 3)
        aligned.updateLayer(board) { ArtboardTools.translate(&$0, by: delta) }
        let moved = try #require(aligned.layer(id))
        #expect(moved.raster?.contentBounds() == alignedPixels.offset(by: delta))
        guard case .shape(let shape, _) = moved.content else { Issue.record("Expected a shape"); return }
        #expect(ShapeRenderer.path(of: shape).boundingBoxOfPath.minX == CGFloat(delta.x))
    }
}
