import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Foundation
import Testing

private func paragraph(_ s: String, width: CGFloat = 200, height: CGFloat = 300, alignment: TextAlignment = .left) -> TextContent {
    var t = TextContent(string: s, fontName: "HelveticaNeue", fontSize: 24, color: .black, alignment: alignment,
                        origin: CGPoint(x: 30, y: 40))
    t.boxSize = CGSize(width: width, height: height)
    return t
}

private let sentence = "The quick brown fox jumps over the lazy dog and keeps on running"

/// Ink bounds of a rendering, for "nothing moved" checks.
private func ink(_ t: TextContent) -> IntRect? { TextRenderer.render(t, colorSpace: testColorSpace).opaqueBounds(threshold: 0.5) }

@Suite struct VectorTextBoxGeometryTests {
    @Test func rightHandleWidensBoxAndReflows() {
        let t = paragraph(sentence)
        let before = TextLayout(t).lines.count
        // Handle 3 is the right edge's midpoint.
        let wider = TextBoxGeometry.resize(t, handle: 3, to: CGPoint(x: 30 + 420, y: 100))
        #expect(wider.boxSize == CGSize(width: 420, height: 300))
        #expect(wider.origin == t.origin, "the left edge stays put")
        #expect(TextLayout(wider).lines.count < before, "wider box, fewer lines")
    }

    @Test func leftAndTopHandlesMoveOriginAndKeepOppositeEdges() {
        let t = paragraph(sentence)
        let r = TextBoxGeometry.resize(t, handle: 0, to: CGPoint(x: 10, y: 25))
        #expect(r.origin == CGPoint(x: 10, y: 25))
        #expect(r.boxSize == CGSize(width: 220, height: 315))
        // Edges never cross; the box keeps a minimum size.
        let squashed = TextBoxGeometry.resize(t, handle: 7, to: CGPoint(x: 900, y: 0))
        #expect(squashed.boxSize?.width == 1 && squashed.origin.x == 30 + 199)
    }

    @Test func resizeFollowsTheLayerTransform() {
        var t = paragraph(sentence)
        t.transform = CGAffineTransform(scaleX: 2, y: 2)
        // In document space the right edge is at 30 + 2 × 200; drag it 100 px right → 50 local px wider.
        let r = TextBoxGeometry.resize(t, handle: 3, to: CGPoint(x: 30 + 400 + 100, y: 40))
        #expect(r.boxSize?.width == 250)
        let corners = TextBoxGeometry.corners(of: r)
        #expect(abs(corners[1].x - 530) < 0.001)
    }

    @Test func handleHitTestingUsesScreenDistance() {
        let t = paragraph(sentence)
        #expect(TextBoxGeometry.handle(at: CGPoint(x: 233, y: 43), of: t, zoom: 1) == 2, "top-right corner")
        #expect(TextBoxGeometry.handle(at: CGPoint(x: 242, y: 43), of: t, zoom: 1) == nil)
        #expect(TextBoxGeometry.handle(at: CGPoint(x: 242, y: 43), of: t, zoom: 0.5) == 2, "7 pt reaches 14 px at 50%")
    }

    @Test func pointToParagraphKeepsLinesInPlace() throws {
        for alignment in [TextAlignment.left, .center, .right] {
            var t = paragraph("Line one\nA longer second line", alignment: alignment)
            t.boxSize = nil
            let p = TextBoxGeometry.toParagraph(t)
            #expect(p.boxSize != nil)
            #expect(TextLayout(p).lines.count == TextLayout(t).lines.count, "no new wraps (\(alignment))")
            let a = try #require(ink(t)), b = try #require(ink(p))
            #expect(abs(a.x - b.x) <= 1 && abs(a.maxX - b.maxX) <= 1 && a.y == b.y, "\(alignment): \(a) vs \(b)")
        }
    }

    @Test func paragraphToPointTurnsWrapsIntoBreaks() throws {
        for alignment in [TextAlignment.left, .center, .right] {
            let t = paragraph(sentence, alignment: alignment)
            let lines = TextLayout(t).lines.filter { $0.range.length > 0 }.count
            let p = TextBoxGeometry.toPoint(t)
            #expect(p.boxSize == nil)
            #expect(p.string.split(separator: "\n").count == lines, "one line per wrapped line (\(alignment))")
            #expect(!p.string.contains(" \n"), "trailing spaces at wraps are dropped")
            let a = try #require(ink(t)), b = try #require(ink(p))
            #expect(abs(a.x - b.x) <= 1 && abs(a.maxX - b.maxX) <= 1 && abs(a.y - b.y) <= 1, "\(alignment): \(a) vs \(b)")
        }
    }

    /// A wrap isn't a new paragraph, so the line it becomes gets no paragraph space.
    @Test func paragraphToPointKeepsTheSpacingWhereItWas() throws {
        for styled in [false, true] {
            var t = paragraph(sentence + "\nAnd a second paragraph that wraps", height: 600)
            t.spaceBefore = 9
            t.spaceAfter = 14
            if styled { t = t.applyingCharacterStyle(.init(caps: .all, horizontalScale: 0.8), to: NSRange(location: 4, length: 11)) }
            let point = TextBoxGeometry.toPoint(t)
            let a = TextLayout(t), b = TextLayout(point)
            #expect(a.lines.count == b.lines.count && a.lines.count > 3)
            let same = zip(a.lines, b.lines).allSatisfy { abs($0.baseline - $1.baseline) < 0.01 }
            #expect(same)
            let x = try #require(ink(t)), y = try #require(ink(point))
            #expect(abs(x.y - y.y) <= 1 && abs(x.maxY - y.maxY) <= 1)
            let second = a.lines[1].range.location
            let caret = TextBoxGeometry.pointCaretIndex(second, in: t)
            #expect((point.string as NSString).substring(from: caret).hasPrefix((t.string as NSString).substring(with: NSRange(location: second, length: 3))))
        }
    }

    @Test func roundTripKeepsTheText() {
        let t = paragraph("Short")
        let point = TextBoxGeometry.toPoint(t)
        #expect(point.string == "Short")
        let back = TextBoxGeometry.toParagraph(point)
        #expect(back.string == "Short" && back.boxSize != nil)
    }

    @Test func caretIndexFollowsInsertedBreaks() {
        let t = paragraph(sentence)
        let layout = TextLayout(t)
        let second = layout.lines[1].range.location
        let p = TextBoxGeometry.toPoint(t)
        let mapped = TextBoxGeometry.pointCaretIndex(second, in: t)
        let ns = p.string as NSString
        // The caret before the second line's first character stays before that character.
        #expect(ns.substring(with: NSRange(location: mapped, length: 1)) == (t.string as NSString).substring(with: NSRange(location: second, length: 1)))
        #expect(ns.character(at: mapped - 1) == 0x0A)
    }
}

@Suite struct TypeSizingTests {
    @Test func automaticSizeScalesWithTheCanvas() {
        #expect(TypeSizing.automaticSize(for: IntSize(width: 1920, height: 1080)) == 48)
        #expect(TypeSizing.automaticSize(for: IntSize(width: 6016, height: 4016)) == 180)
        #expect(TypeSizing.automaticSize(for: IntSize(width: 4016, height: 6016)) == 180, "portrait matches landscape")
        #expect(TypeSizing.automaticSize(for: IntSize(width: 200, height: 200)) == 8)
        #expect(TypeSizing.automaticSize(for: IntSize(width: 1, height: 1)) == 6)
        #expect(TypeSizing.automaticSize(for: IntSize(width: 100_000, height: 100_000)) == 1200)
    }

    @Test func choosingASizeTurnsAutoOff() {
        var o = VectorOptions()
        #expect(o.autoFontSize)
        #expect(TypeSizing.newTextSize(o, canvas: IntSize(width: 6016, height: 4016)) == 180)
        o.fontSize = 72
        #expect(!o.autoFontSize)
        #expect(TypeSizing.newTextSize(o, canvas: IntSize(width: 6016, height: 4016)) == 72)
    }

    @Test func optionsDecodeWithoutTheAutoKey() throws {
        // Options saved before Auto existed keep their size and get Auto's default.
        let json = #"{"fontName":"Avenir","fontSize":30}"#.data(using: .utf8)!
        let o = try JSONDecoder().decode(VectorOptions.self, from: json)
        #expect(o.fontSize == 30 && o.fontName == "Avenir" && o.autoFontSize)
    }

    @Test func pointsFollowResolution() {
        #expect(TypeSizing.points(fromPixels: 300, resolution: 300) == 72)
        #expect(TypeSizing.points(fromPixels: 48, resolution: 72) == 48)
    }

    @Test @MainActor func newTextUsesTheAutomaticSize() throws {
        let ctx = VectorMockContext(size: IntSize(width: 6016, height: 4016))
        let tool = try #require(VectorTools.make(.text))
        tool.mouseDown(ToolEvent(location: CGPoint(x: 500, y: 800)), ctx)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 500, y: 800)), ctx)
        let id = try #require(ctx.textEditingLayerID)
        guard case .text(let t, _)? = ctx.document.layer(id)?.content else { Issue.record("not text"); return }
        #expect(t.fontSize == 180)
    }
}

@Suite @MainActor struct VectorTextBoxMoveToolTests {
    @Test func moveToolHandlesResizeParagraphBoxAndReflow() throws {
        let ctx = VectorMockContext(size: IntSize(width: 600, height: 400))
        let t = paragraph(sentence)
        let layer = Layer(name: "Text", content: .text(t, rendered: TextRenderer.render(t, colorSpace: ctx.document.colorSpace)))
        ctx.document.insert(layer, above: ctx.document.activeLayerID)
        ctx.document.setActiveLayer(layer.id)
        ctx.options.selection.showTransformControls = true
        let move = ctx.tool(for: .move)
        let overlay = move.overlay(ctx)
        #expect(overlay.contains { if case .handles(let h) = $0 { h.count == 8 } else { false } })
        // Bottom-right corner (230, 340) dragged to (530, 200).
        move.mouseDown(ToolEvent(location: CGPoint(x: 230, y: 340)), ctx)
        move.mouseDragged(ToolEvent(location: CGPoint(x: 400, y: 260)), ctx)
        move.mouseDragged(ToolEvent(location: CGPoint(x: 530, y: 200)), ctx)
        move.mouseUp(ToolEvent(location: CGPoint(x: 530, y: 200)), ctx)
        guard case .text(let r, let raster)? = ctx.document.layer(layer.id)?.content else { Issue.record("not text"); return }
        #expect(r.boxSize == CGSize(width: 500, height: 160))
        #expect(r.origin == t.origin)
        #expect(ctx.commits == ["Resize Text Box"])
        #expect(TextLayout(r).lines.count < TextLayout(t).lines.count)
        #expect(raster.contentBounds() != nil, "the layer re-rendered")
    }

    @Test func pointTextKeepsFreeTransformHandles() {
        let ctx = VectorMockContext(size: IntSize(width: 600, height: 400))
        var t = paragraph("Hi")
        t.boxSize = nil
        let layer = Layer(name: "Text", content: .text(t, rendered: TextRenderer.render(t, colorSpace: ctx.document.colorSpace)))
        ctx.document.insert(layer, above: ctx.document.activeLayerID)
        ctx.document.setActiveLayer(layer.id)
        ctx.options.selection.showTransformControls = true
        let move = ctx.tool(for: .move)
        let frame = TextRenderer.bounds(of: t)
        move.mouseDown(ToolEvent(location: CGPoint(x: frame.maxX, y: frame.maxY)), ctx)
        #expect((move as? any SnapFeedbackProviding) != nil)
        #expect(move.hasPendingState)
        move.cancelPending(ctx)
        #expect(ctx.commits.isEmpty)
    }
}
