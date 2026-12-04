// Paragraph text boxes: resizing by handle and point ↔ paragraph conversion.
import ChromaCore
import CoreGraphics
import Foundation

/// Geometry of a text layer's frame, shared by the inline editor's box handles and the Move tool.
public enum TextBoxGeometry {
    /// The text frame's corners in document space, clockwise from the top-left, with `transform` applied.
    public static func corners(of text: TextContent) -> [CGPoint] {
        let layout = TextLayout(text)
        let t = layout.localToDocument
        return layout.frame.corners.map { $0.applying(t) }
    }

    /// Handle positions (BoxHandles order: corners and edge midpoints, clockwise from the top-left).
    public static func handles(of text: TextContent) -> [CGPoint] {
        let c = corners(of: text)
        return c.indices.flatMap { i in [c[i], (c[i] + c[(i + 1) % 4]) * 0.5] }
    }

    /// Index of the handle within `slop` view points of `point` (document space), or nil.
    public static func handle(at point: CGPoint, of text: TextContent, zoom: Double, slop: Double = 7) -> Int? {
        let hs = handles(of: text)
        guard let i = hs.indices.min(by: { hs[$0].distance(to: point) < hs[$1].distance(to: point) }),
              hs[i].distance(to: point) * zoom <= slop else { return nil }
        return i
    }

    /// Paragraph text with handle `index` dragged to `point` (document space). The opposite edges stay put,
    /// the box keeps at least `minimum` px each way, and edges never cross. Point text is returned unchanged.
    public static func resize(_ text: TextContent, handle index: Int, to point: CGPoint, minimum: CGFloat = 1) -> TextContent {
        guard let box = text.boxSize else { return text }
        let toDoc = TextLayout.localToDocument(text)
        let local = point.applying(toDoc.inverted())
        let lx = local.x.rounded(), ly = local.y.rounded()
        var minX: CGFloat = 0, minY: CGFloat = 0, maxX = box.width, maxY = box.height
        let movesLeft = [0, 6, 7].contains(index), movesRight = [2, 3, 4].contains(index)
        let movesTop = [0, 1, 2].contains(index), movesBottom = [4, 5, 6].contains(index)
        if movesLeft { minX = min(lx, maxX - minimum) }
        if movesRight { maxX = max(lx, minX + minimum) }
        if movesTop { minY = min(ly, maxY - minimum) }
        if movesBottom { maxY = max(ly, minY + minimum) }
        var out = text
        out.boxSize = CGSize(width: maxX - minX, height: maxY - minY)
        out.origin = text.origin + CGPoint(x: minX, y: minY).applying(linear(text.transform))
        return out
    }

    /// Point text → paragraph text with a box that fits the current lines, so nothing rewraps or moves.
    public static func toParagraph(_ text: TextContent) -> TextContent {
        guard text.boxSize == nil else { return text }
        let layout = TextLayout(text)
        let lineHeight = layout.lines.first?.height ?? CGFloat(text.fontSize)
        // One extra pixel so the widest line still fits after rounding.
        let width = max(layout.size.width.rounded(.up) + 1, CGFloat(text.fontSize).rounded(.up))
        let height = max(layout.size.height.rounded(.up), lineHeight.rounded(.up))
        var out = text
        out.boxSize = CGSize(width: width, height: height)
        // Center/right lines are placed against the frame width; keep them where they were.
        let shift = (layout.size.width - width) * flush(text.alignment)
        out.origin = text.origin + CGPoint(x: shift, y: 0).applying(linear(text.transform))
        return out
    }

    /// Paragraph text → point text. Each soft wrap becomes a line break so the lines read as they did.
    /// Text that overflowed the box is kept and shows below it. With paragraph spacing the breaks are line separators,
    /// which start no paragraph.
    public static func toPoint(_ text: TextContent) -> TextContent {
        guard let box = text.boxSize else { return text }
        let layout = TextLayout(text)
        let ns = text.string as NSString
        var out = text
        let lineBreak = text.spaceBefore + text.spaceAfter > 0 ? "\u{2028}" : "\n"
        if text.runs.isEmpty {
            var string = ""
            for line in layout.lines where line.range.length > 0 {
                var piece = ns.substring(with: line.range)
                if !line.endsParagraph {
                    while let last = piece.unicodeScalars.last, last == " " || last == "\t" {
                        piece.unicodeScalars.removeLast()
                    }
                    piece += lineBreak
                }
                string += piece
            }
            out.string = string
        } else {
            // Work backward so preceding line ranges still refer to their original offsets.
            for line in layout.lines.reversed() where !line.endsParagraph {
                let end = NSMaxRange(line.range)
                let trimmed = trailingSpaces(in: line.range, string: ns)
                out = out.replacingCharacters(in: NSRange(location: end - trimmed, length: trimmed), with: lineBreak)
            }
        }
        out.boxSize = nil
        let pointWidth = TextLayout(out).size.width
        let shift = (box.width - pointWidth) * flush(text.alignment)
        out.origin = text.origin + CGPoint(x: shift, y: 0).applying(linear(text.transform))
        return out
    }

    /// UTF-16 caret index in `toPoint(text)` matching `index` in `text` (line breaks inserted before it shift it).
    public static func pointCaretIndex(_ index: Int, in text: TextContent) -> Int {
        guard text.boxSize != nil else { return index }
        let layout = TextLayout(text)
        let ns = text.string as NSString
        var shift = 0
        for line in layout.lines where !line.endsParagraph && line.range.length > 0 {
            let end = line.range.location + line.range.length
            guard end <= index else { break }
            // Trailing spaces removed, one newline added.
            shift += 1 - trailingSpaces(in: line.range, string: ns)
        }
        return max(0, index + shift)
    }

    private static func trailingSpaces(in range: NSRange, string: NSString) -> Int {
        let end = NSMaxRange(range)
        var i = end
        while i > range.location, string.character(at: i - 1) == 0x20 || string.character(at: i - 1) == 0x09 {
            i -= 1
        }
        return end - i
    }

    static func flush(_ a: TextAlignment) -> CGFloat {
        switch a {
        case .left, .justified: 0
        case .center: 0.5
        case .right: 1
        }
    }

    static func linear(_ t: CGAffineTransform) -> CGAffineTransform {
        CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: 0, ty: 0)
    }
}

extension TextLayout {
    /// Text-local → document for `text` without laying it out.
    static func localToDocument(_ text: TextContent) -> CGAffineTransform {
        text.transform.concatenating(CGAffineTransform(translationX: text.origin.x, y: text.origin.y))
    }
}
