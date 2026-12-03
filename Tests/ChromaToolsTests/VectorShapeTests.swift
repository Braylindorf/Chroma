import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Foundation
import Testing

@Suite struct VectorShapeRendererTests {
    @Test func rectangleFillsExactArea() throws {
        let s = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 10, y: 12, width: 40, height: 30))
        let r = ShapeRenderer.render(s, colorSpace: testColorSpace)
        #expect(abs(r.alphaSum() - 1200) < 0.5)
        #expect(r.opaqueBounds() == IntRect(x: 10, y: 12, width: 40, height: 30))
        #expect(r.pixel(atDocument: IntPoint(x: 10, y: 12)).w == 1)
        #expect(r.pixel(atDocument: IntPoint(x: 9, y: 12)).w == 0)
    }

    @Test func cornerRadiusRemovesCorners() {
        let sharp = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 0, y: 0, width: 40, height: 40))
        var round = sharp; round.kind = .rectangle(cornerRadius: 10)
        let a = ShapeRenderer.render(round, colorSpace: testColorSpace).alphaSum()
        let expected = 1600 - (4 - Double.pi) * 100   // four quarter circles cut away
        #expect(abs(a - expected) < 3)
    }

    @Test func ellipseAreaMatchesPiAB() {
        let s = ShapeContent(kind: .ellipse, rect: CGRect(x: 5, y: 5, width: 80, height: 50))
        let a = ShapeRenderer.render(s, colorSpace: testColorSpace).alphaSum()
        #expect(abs(a - Double.pi * 40 * 25) / (Double.pi * 40 * 25) < 0.01)
    }

    @Test func polygonAndStar() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let square = ShapeContent(kind: .polygon(sides: 4, starInset: 0), rect: rect)
        // A diamond inscribed in the 100×100 box has half its area.
        #expect(abs(ShapeRenderer.render(square, colorSpace: testColorSpace).alphaSum() - 5000) < 5)
        let poly = ShapeContent(kind: .polygon(sides: 5, starInset: 0), rect: rect)
        let star = ShapeContent(kind: .polygon(sides: 5, starInset: 0.5), rect: rect)
        let pa = ShapeRenderer.render(poly, colorSpace: testColorSpace).alphaSum()
        let sa = ShapeRenderer.render(star, colorSpace: testColorSpace).alphaSum()
        #expect(sa < pa * 0.8 && sa > 0)
        // First vertex at top center.
        #expect(ShapeRenderer.render(poly, colorSpace: testColorSpace).opaqueBounds()?.y == 0)
    }

    @Test func strokeAlignmentChangesBounds() throws {
        var s = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 20, y: 20, width: 40, height: 40), fill: nil, stroke: .black, strokeWidth: 6)
        s.strokeAlignment = .inside
        let inside = try #require(ShapeRenderer.render(s, colorSpace: testColorSpace).opaqueBounds(threshold: 0.01))
        s.strokeAlignment = .center
        let center = try #require(ShapeRenderer.render(s, colorSpace: testColorSpace).opaqueBounds(threshold: 0.01))
        s.strokeAlignment = .outside
        let outsideRaster = ShapeRenderer.render(s, colorSpace: testColorSpace)
        let outside = try #require(outsideRaster.opaqueBounds(threshold: 0.01))
        #expect(inside == IntRect(x: 20, y: 20, width: 40, height: 40))
        #expect(center == IntRect(x: 17, y: 17, width: 46, height: 46))
        #expect(outside == IntRect(x: 14, y: 14, width: 52, height: 52))
        // Outside stroke without fill leaves the interior empty; area = 52² − 40².
        #expect(abs(outsideRaster.alphaSum() - Double(52 * 52 - 40 * 40)) < 2)
        #expect(outsideRaster.pixel(atDocument: IntPoint(x: 40, y: 40)).w == 0)
    }

    @Test func fillAndStrokeColors() {
        var s = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 0, y: 0, width: 30, height: 30),
                             fill: RGBA(r: 1, g: 0, b: 0), stroke: RGBA(r: 0, g: 0, b: 1), strokeWidth: 4)
        s.strokeAlignment = .inside
        let r = ShapeRenderer.render(s, colorSpace: testColorSpace)
        let edge = RGBA(premultiplied: r.pixel(atDocument: IntPoint(x: 1, y: 15)))
        let mid = RGBA(premultiplied: r.pixel(atDocument: IntPoint(x: 15, y: 15)))
        #expect(edge.b > 0.99 && edge.r < 0.01)
        #expect(mid.r > 0.99 && mid.b < 0.01)
    }

    @Test func arrowheadsExtendLineBounds() throws {
        let plain = ShapeContent(kind: .line(arrowStart: false, arrowEnd: false), rect: CGRect(x: 10, y: 50, width: 100, height: 0),
                                 fill: nil, stroke: .black, strokeWidth: 4)
        var arrows = plain; arrows.kind = .line(arrowStart: true, arrowEnd: true)
        let a = try #require(ShapeRenderer.render(plain, colorSpace: testColorSpace).opaqueBounds(threshold: 0.01))
        let b = try #require(ShapeRenderer.render(arrows, colorSpace: testColorSpace).opaqueBounds(threshold: 0.01))
        #expect(a == IntRect(x: 10, y: 48, width: 100, height: 4))
        #expect(b.height >= 12 && b.width == 100)
        // Bar + arrowheads fill without holes where they overlap.
        let r = ShapeRenderer.render(arrows, colorSpace: testColorSpace)
        // (The pointed tips only partly cover their end pixels.)
        for x in 13..<107 { #expect(r.pixel(atDocument: IntPoint(x: x, y: 50)).w > 0.99, "gap at x=\(x)") }
        #expect(ShapeRenderer.path(of: arrows).boundingBoxOfPath.height >= 12)
    }

    @Test func negativeLineDirection() throws {
        let s = ShapeContent(kind: .line(arrowStart: false, arrowEnd: true), rect: CGRect(x: 100, y: 100, width: -50, height: -50),
                             fill: nil, stroke: .black, strokeWidth: 2)
        let b = try #require(ShapeRenderer.render(s, colorSpace: testColorSpace).opaqueBounds())
        #expect(b.x >= 47 && b.maxX <= 102 && b.y >= 47)
    }

    @Test func transformAppliesToPathAndRaster() throws {
        var s = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 0, y: 0, width: 20, height: 10))
        s.transform = CGAffineTransform(translationX: 30, y: 40)
        #expect(ShapeRenderer.path(of: s).boundingBoxOfPath == CGRect(x: 30, y: 40, width: 20, height: 10))
        #expect(ShapeRenderer.render(s, colorSpace: testColorSpace).opaqueBounds() == IntRect(x: 30, y: 40, width: 20, height: 10))
    }

    @Test func pathShapes() {
        let pts = [CGPoint(x: 0, y: 0), CGPoint(x: 40, y: 0), CGPoint(x: 40, y: 40)]
        let closed = ShapeContent(kind: .path(pts, closed: true), rect: .zero)
        #expect(abs(ShapeRenderer.render(closed, colorSpace: testColorSpace).alphaSum() - 800) < 2)
        let open = ShapeContent(kind: .path(pts, closed: false), rect: .zero, fill: nil, stroke: .black, strokeWidth: 2)
        #expect(ShapeRenderer.render(open, colorSpace: testColorSpace).alphaSum() > 100)
    }

    @Test func antialiasOffGivesHardEdges() throws {
        var s = ShapeContent(kind: .ellipse, rect: CGRect(x: 0, y: 0, width: 33, height: 21))
        s.antialiased = false
        let r = ShapeRenderer.render(s, colorSpace: testColorSpace)
        let b = try #require(r.contentBounds())
        let buf = r.read(documentRect: b)
        for i in stride(from: 3, to: buf.data.count, by: 4) { let a = Float(buf.data[i]); #expect(a == 0 || a == 1) }
    }
}

@Suite @MainActor struct VectorShapeToolTests {
    func drag(_ tool: any Tool, _ ctx: VectorMockContext, from a: CGPoint, to b: CGPoint, mods: ToolModifiers = []) {
        tool.mouseDown(ToolEvent(location: a, viewLocation: a, modifiers: mods), ctx)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), viewLocation: b, modifiers: mods), ctx)
        tool.mouseDragged(ToolEvent(location: b, viewLocation: b, modifiers: mods), ctx)
        tool.mouseUp(ToolEvent(location: b, viewLocation: b, modifiers: mods), ctx)
    }

    @Test func rectangleToolCreatesLayer() throws {
        let ctx = VectorMockContext()
        let tool = try #require(VectorTools.make(.rectangle))
        #expect(tool.cursor(ctx) == .crosshair)
        drag(tool, ctx, from: CGPoint(x: 10.2, y: 20.4), to: CGPoint(x: 70.6, y: 50.1))
        #expect(ctx.commits == ["Rectangle Tool"])
        let layer = try #require(ctx.document.activeLayer)
        #expect(layer.name == "Rectangle 1")
        guard case .shape(let s, let r) = layer.content else { Issue.record("not shape"); return }
        #expect(s.rect == CGRect(x: 10, y: 20, width: 61, height: 30))
        #expect(s.fill == ctx.foregroundColor && s.stroke == nil)
        #expect(r.opaqueBounds() == IntRect(x: 10, y: 20, width: 61, height: 30))
    }

    @Test func shiftConstrainsToSquareAndOptionDrawsFromCenter() throws {
        let ctx = VectorMockContext()
        let tool = try #require(VectorTools.make(.ellipse))
        drag(tool, ctx, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 130, y: 110), mods: [.shift])
        guard case .shape(let s, _)? = ctx.document.activeLayer?.content else { Issue.record("not shape"); return }
        #expect(s.rect == CGRect(x: 100, y: 100, width: 30, height: 30))
        #expect(ctx.document.activeLayer?.name == "Ellipse 1")
        drag(tool, ctx, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 90, y: 130), mods: [.shift, .option])
        guard case .shape(let c, _)? = ctx.document.activeLayer?.content else { Issue.record("not shape"); return }
        #expect(c.rect == CGRect(x: 70, y: 70, width: 60, height: 60))
        #expect(ctx.document.activeLayer?.name == "Ellipse 2")
    }

    @Test func fillAndStrokeOptions() throws {
        let ctx = VectorMockContext()
        ctx.options.vector.fillColor = RGBA(r: 0, g: 1, b: 0)
        ctx.options.vector.strokeEnabled = true
        ctx.options.vector.strokeWidth = 5
        ctx.options.vector.strokeAlignment = .outside
        ctx.options.vector.polygonSides = 6
        let tool = try #require(VectorTools.make(.polygon))
        drag(tool, ctx, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 60, y: 60))
        guard case .shape(let s, _)? = ctx.document.activeLayer?.content else { Issue.record("not shape"); return }
        #expect(s.fill == RGBA(r: 0, g: 1, b: 0) && s.stroke == .black && s.strokeWidth == 5 && s.strokeAlignment == .outside)
        #expect(s.kind == .polygon(sides: 6, starInset: 0))
    }

    @Test func lineToolSnapsTo45Degrees() throws {
        let ctx = VectorMockContext()
        ctx.options.vector.lineWeight = 3
        ctx.options.vector.arrowEnd = true
        let tool = try #require(VectorTools.make(.line))
        drag(tool, ctx, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 80, y: 27), mods: [.shift])
        guard case .shape(let s, _)? = ctx.document.activeLayer?.content else { Issue.record("not shape"); return }
        #expect(s.kind == .line(arrowStart: false, arrowEnd: true))
        #expect(s.rect.height == 0 && s.rect.width == 60, "\(s.rect)")
        #expect(s.strokeWidth == 3 && s.stroke == ctx.foregroundColor)
        let seg = ShapeTool.lineSegment(from: .zero, to: CGPoint(x: 50, y: 40), constrain: true, fromCenter: false)
        #expect(seg.1 == CGPoint(x: 50, y: 50))
    }

    @Test func escapeCancelsAndClickCreatesNothing() throws {
        let ctx = VectorMockContext()
        let count = ctx.document.layers.count
        let tool = try #require(VectorTools.make(.rectangle))
        tool.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), ctx)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 50, y: 50)), ctx)
        #expect(ctx.document.layers.count == count + 1)   // live preview layer
        #expect(tool.hasPendingState)
        #expect(tool.keyDown(.escape, modifiers: [], ctx))
        #expect(ctx.document.layers.count == count)
        #expect(!tool.hasPendingState)
        tool.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), ctx)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 10, y: 10)), ctx)
        #expect(ctx.document.layers.count == count && ctx.commits.isEmpty)
    }

    @Test func dragRectGeometry() {
        #expect(ShapeTool.dragRect(from: CGPoint(x: 50, y: 50), to: CGPoint(x: 20, y: 40), constrain: false, fromCenter: false)
                == CGRect(x: 20, y: 40, width: 30, height: 10))
        #expect(ShapeTool.dragRect(from: CGPoint(x: 50, y: 50), to: CGPoint(x: 20, y: 40), constrain: true, fromCenter: false)
                == CGRect(x: 20, y: 20, width: 30, height: 30))
    }
}
