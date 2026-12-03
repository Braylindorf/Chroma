import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Foundation
import Testing

@Suite struct VectorTextRendererTests {
    func text(_ s: String, origin: CGPoint = CGPoint(x: 20, y: 30)) -> TextContent {
        TextContent(string: s, fontName: "HelveticaNeue", fontSize: 40, color: .black, alignment: .left, origin: origin)
    }

    @Test func renderProducesPixelsWithinBounds() throws {
        let t = text("Hello")
        let r = TextRenderer.render(t, colorSpace: testColorSpace)
        let ink = try #require(r.opaqueBounds(threshold: 0.5))
        let frame = TextRenderer.bounds(of: t)
        #expect(frame.origin == t.origin)
        #expect(frame.width > 60 && frame.height > 30)
        // Ink sits inside the layout frame (1 px of antialiasing slack).
        #expect(CGRect(x: ink.x, y: ink.y, width: ink.width, height: ink.height).insetBy(dx: 1, dy: 1)
            .intersection(frame.insetBy(dx: -1, dy: -1)).width > 0)
        #expect(Double(ink.x) >= frame.minX - 1 && Double(ink.maxX) <= frame.maxX + 1)
        #expect(Double(ink.y) >= frame.minY - 1 && Double(ink.maxY) <= frame.maxY + 1)
        #expect(r.alphaSum() > 200)
    }

    @Test func emptyTextRendersNothingButHasCaretHeight() {
        let t = text("")
        #expect(TextRenderer.render(t, colorSpace: testColorSpace).contentBounds() == nil)
        let layout = TextLayout(t)
        #expect(layout.lines.count == 1)
        let caret = layout.caret(at: 0)
        #expect(caret.bottom.y - caret.top.y > 30)
    }

    @Test func colorIsApplied() throws {
        var t = text("H")
        t.color = RGBA(r: 0, g: 0, b: 1)
        let r = TextRenderer.render(t, colorSpace: testColorSpace)
        let b = try #require(r.contentBounds())
        let buf = r.read(documentRect: b)
        var found = false
        for y in 0..<buf.height { for x in 0..<buf.width where buf.pixel(x, y).w > 0.99 {
            let c = buf.color(x, y); if c.b > 0.95 && c.r < 0.05 && c.g < 0.05 { found = true }
        } }
        #expect(found)
    }

    @Test func alignmentShiftsGlyphs() {
        var left = text("Wide line here\nhi")
        left.boxSize = CGSize(width: 400, height: 200)
        var right = left; right.alignment = .right
        var center = left; center.alignment = .center
        let xl = TextRenderer.render(left, colorSpace: testColorSpace).inkCentroidX()
        let xc = TextRenderer.render(center, colorSpace: testColorSpace).inkCentroidX()
        let xr = TextRenderer.render(right, colorSpace: testColorSpace).inkCentroidX()
        #expect(xl < xc && xc < xr)
        // Right-aligned lines end at the box's right edge.
        let lr = TextLayout(right)
        for line in lr.lines { #expect(abs(line.x + line.width - 400) < 0.5) }
    }

    @Test func justifiedFillsBoxWidth() {
        var t = text("one two three four five six seven eight nine ten eleven twelve")
        t.boxSize = CGSize(width: 300, height: 400)
        t.alignment = .justified
        let layout = TextLayout(t)
        #expect(layout.lines.count > 1)
        let first = layout.lines[0]
        #expect(abs(first.x + first.width - 300) < 2)
    }

    @Test func trackingWidensBounds() {
        let plain = text("Tracking")
        var tracked = plain; tracked.tracking = 200
        #expect(TextRenderer.bounds(of: tracked).width > TextRenderer.bounds(of: plain).width + 40)
        let a = TextRenderer.render(plain, colorSpace: testColorSpace).opaqueBounds()!
        let b = TextRenderer.render(tracked, colorSpace: testColorSpace).opaqueBounds()!
        #expect(b.width > a.width + 40)
    }

    @Test func paragraphWrapsWithinBox() throws {
        var t = text("The quick brown fox jumps over the lazy dog again and again")
        t.boxSize = CGSize(width: 180, height: 400)
        let layout = TextLayout(t)
        #expect(layout.lines.count >= 3)
        for line in layout.lines { #expect(line.width <= 180.5) }
        let ink = try #require(TextRenderer.render(t, colorSpace: testColorSpace).opaqueBounds(threshold: 0.5))
        #expect(ink.x >= 19 && ink.maxX <= 20 + 180 + 2)
        // Point text with the same string stays on one line.
        var point = t; point.boxSize = nil
        #expect(TextLayout(point).lines.count == 1)
    }

    @Test func newlinesBreakPointText() {
        let t = text("a\nb\n")
        let layout = TextLayout(t)
        #expect(layout.lines.count == 3)  // trailing empty line holds the caret
        #expect(layout.lineIndex(forCaret: 1) == 0)
        #expect(layout.lineIndex(forCaret: 2) == 1)
        #expect(layout.lineIndex(forCaret: 4) == 2)
        #expect(layout.lines[1].top > layout.lines[0].top)
    }

    @Test func lineSpacingScalesHeight() {
        let single = text("a\nb")
        var double = single; double.lineSpacing = 2
        let h1 = TextRenderer.bounds(of: single).height, h2 = TextRenderer.bounds(of: double).height
        #expect(abs(h2 - 2 * h1) < 0.5)
    }

    @Test func underlineAddsInkBelowBaseline() throws {
        let t = text("ace")   // no descenders
        var u = t; u.isUnderlined = true
        let a = try #require(TextRenderer.render(t, colorSpace: testColorSpace).opaqueBounds(threshold: 0.5))
        let b = try #require(TextRenderer.render(u, colorSpace: testColorSpace).opaqueBounds(threshold: 0.5))
        #expect(b.maxY > a.maxY)
        var s = t; s.isStrikethrough = true
        #expect(TextRenderer.render(s, colorSpace: testColorSpace).alphaSum() > TextRenderer.render(t, colorSpace: testColorSpace).alphaSum())
    }

    @Test func antialiasToggle() throws {
        var t = text("O")
        t.antialiased = false
        let r = TextRenderer.render(t, colorSpace: testColorSpace)
        let b = try #require(r.contentBounds())
        let buf = r.read(documentRect: b)
        for i in stride(from: 3, to: buf.data.count, by: 4) {
            let a = Float(buf.data[i]); #expect(a == 0 || a == 1)
        }
    }

    @Test func transformRotatesAboutOrigin() throws {
        var t = text("Rotate")
        t.transform = CGAffineTransform(rotationAngle: .pi / 2)
        let ink = try #require(TextRenderer.render(t, colorSpace: testColorSpace).opaqueBounds(threshold: 0.5))
        // 90° clockwise (y-down) about the origin: the text runs downward, to the left of origin.x.
        #expect(ink.height > ink.width)
        #expect(Double(ink.maxX) <= t.origin.x + 2)
        #expect(Double(ink.y) >= t.origin.y - 2)
    }

    @Test func missingFontFallsBack() {
        var t = text("Fallback")
        t.fontName = "NoSuchFont-Regular"
        #expect(TextRenderer.render(t, colorSpace: testColorSpace).alphaSum() > 100)
    }

    @Test func hitTestingMatchesCaret() throws {
        let t = text("Hello")
        let layout = TextLayout(t)
        #expect(TextRenderer.characterIndex(in: t, at: CGPoint(x: 0, y: 0)) == nil)
        // A point just right of each caret position maps back to that index.
        for i in 0...5 {
            let c = layout.caret(at: i)
            let doc = CGPoint(x: c.top.x + (i == 5 ? -1 : 1), y: (c.top.y + c.bottom.y) / 2).applying(layout.localToDocument)
            #expect(TextRenderer.characterIndex(in: t, at: doc) == i, "i=\(i) doc=\(doc) frame=\(TextRenderer.bounds(of: t))")
        }
        // Carets increase left to right.
        let xs = (0...5).map { layout.caret(at: $0).top.x }
        #expect(xs == xs.sorted() && xs.first! < xs.last!)
    }

    @Test func caretAlignsWithRenderedGlyphEdge() throws {
        // The caret after "I" should sit at the right edge of the rendered I (plus side bearing).
        let t = text("II")
        let layout = TextLayout(t)
        let r = TextRenderer.render(t, colorSpace: testColorSpace)
        let ink = try #require(r.opaqueBounds(threshold: 0.5))
        let caret0 = layout.caret(at: 0).top.applying(layout.localToDocument).x
        let caret2 = layout.caret(at: 2).top.applying(layout.localToDocument).x
        #expect(Double(ink.x) >= caret0 - 0.5 && Double(ink.x) - caret0 < 8)
        #expect(Double(ink.maxX) <= caret2 + 0.5 && caret2 - Double(ink.maxX) < 8)
    }

    @Test func selectionRectsCoverRange() {
        let t = text("ab\ncd")
        let layout = TextLayout(t)
        #expect(layout.selectionRects(for: NSRange(location: 0, length: 5)).count == 2)
        #expect(layout.selectionRects(for: NSRange(location: 1, length: 1)).count == 1)
        #expect(layout.selectionRects(for: NSRange(location: 1, length: 0)).isEmpty)
    }
}

@Suite @MainActor struct VectorTypeToolTests {
    @Test func clickCreatesTextLayerAndRequestsEditing() throws {
        let ctx = VectorMockContext()
        ctx.options.vector.fontSize = 30
        ctx.options.vector.textAlignment = .center
        let below = try #require(ctx.document.activeLayerID)
        let tool = try #require(VectorTools.make(.text))
        #expect(tool.cursor(ctx) == .text)
        tool.mouseDown(ToolEvent(location: CGPoint(x: 50, y: 80), viewLocation: CGPoint(x: 50, y: 80)), ctx)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 50, y: 80), viewLocation: CGPoint(x: 50, y: 80)), ctx)
        let id = try #require(ctx.textEditingLayerID)
        let layer = try #require(ctx.document.layer(id))
        #expect(layer.name == "Text")
        #expect(ctx.document.activeLayerID == id)
        #expect(ctx.document.layers.last?.id == id)
        #expect(ctx.document.layers.firstIndex { $0.id == id }! > ctx.document.layers.firstIndex { $0.id == below }!)
        guard case .text(let t, _) = layer.content else { Issue.record("not text"); return }
        #expect(t.fontSize == 30 && t.alignment == .center && t.color == ctx.foregroundColor && t.boxSize == nil)
        // The click marks the first baseline.
        let baseline = TextLayout(t).lines[0].baseline + t.origin.y
        #expect(abs(baseline - 80) < 0.01 && t.origin.x == 50)
        #expect(ctx.commits.isEmpty)   // the inline editor commits
        #expect(TextEditingHints.takeCaretIndex(for: id) == 0)
        // Point text uses the insertion caret without a box around the glyphs.
        #expect(tool.overlay(ctx).isEmpty)
    }

    @Test func dragCreatesParagraphText() throws {
        let ctx = VectorMockContext()
        let tool = TypeTool()
        tool.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10), viewLocation: CGPoint(x: 10, y: 10)), ctx)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 60, y: 40), viewLocation: CGPoint(x: 60, y: 40)), ctx)
        #expect(!tool.overlay(ctx).isEmpty)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 110, y: 90), viewLocation: CGPoint(x: 110, y: 90)), ctx)
        let id = try #require(ctx.textEditingLayerID)
        guard case .text(let t, _)? = ctx.document.layer(id)?.content else { Issue.record("not text"); return }
        #expect(t.origin == CGPoint(x: 10, y: 10))
        #expect(t.boxSize == CGSize(width: 100, height: 80))
        let overlay = tool.overlay(ctx)
        #expect(overlay.contains { if case .path(_, .dashed) = $0 { true } else { false } })
        #expect(overlay.contains { if case .handles(let points) = $0 { points.count == 8 } else { false } })
    }

    @Test func clickOnExistingTextEditsIt() throws {
        let ctx = VectorMockContext()
        var t = TextContent(string: "Hello", fontSize: 40, origin: CGPoint(x: 20, y: 20))
        t.color = .black
        let layer = Layer(name: "Hello", content: .text(t, rendered: TextRenderer.render(t, colorSpace: testColorSpace)))
        ctx.document.insert(layer, above: nil)
        ctx.commit("setup")
        let count = ctx.document.allLayers.count
        let tool = TypeTool()
        let p = CGPoint(x: 21, y: 40)
        tool.mouseDown(ToolEvent(location: p, viewLocation: p), ctx)
        tool.mouseUp(ToolEvent(location: p, viewLocation: p), ctx)
        #expect(ctx.textEditingLayerID == layer.id)
        #expect(ctx.document.allLayers.count == count)
        #expect(TextEditingHints.takeCaretIndex(for: layer.id) == 0)
    }
}
