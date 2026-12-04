// CoreText line layout shared by `TextRenderer` (pixels) and the inline text editor (caret, selection, hit
// testing), so the caret always lands on the rendered glyphs.
import CoreGraphics
import CoreText
import Foundation

/// The laid-out lines of a `TextContent`.
///
/// Coordinates are *text-local*: origin at the top-left of the text frame, y down, units = document
/// pixels, before `TextContent.transform`. `localToDocument` maps them into the document.
/// String indices are UTF-16 offsets into the typed string. Core Text's count the drawn letters instead, which differ
/// where a capital is longer than the letter it stands for (`drawn(_:)`, `typed(_:)`).
public struct TextLayout {
    /// One laid-out line.
    public struct Line {
        /// UTF-16 range in the string, including a trailing line terminator if any.
        public let range: NSRange
        /// End of the line's content (before its line terminator).
        public let contentEnd: Int
        /// The CoreText line as drawn (justified when applicable); nil for an empty trailing line.
        public let ctLine: CTLine?
        /// Pen x where the line starts (alignment offset).
        public let x: CGFloat
        /// Baseline y.
        public let baseline: CGFloat
        /// Top of the line box and its height (line spacing applied).
        public let top: CGFloat
        public let height: CGFloat
        public let ascent: CGFloat
        public let descent: CGFloat
        /// Visible advance width (trailing whitespace excluded).
        public let width: CGFloat
        /// False for paragraph-text lines that overflow the box (not drawn).
        public let isVisible: Bool
        /// True when the line ends a paragraph (hard break or end of text).
        public let endsParagraph: Bool

        /// Line box in text-local coordinates.
        public var rect: CGRect { CGRect(x: 0, y: top, width: 0, height: height) }
    }

    public let text: TextContent
    public let font: CTFont
    /// The letters as drawn, with any capitals that stand for typed ones.
    public let attributedString: NSAttributedString
    public let lines: [Line]
    /// Frame size (paragraph: the box; point text: the widest line × total line height).
    public let size: CGSize
    /// UTF-16 length of the string.
    public let length: Int
    let hasRuns: Bool
    let positions: DrawnPositions?

    /// The text frame in text-local coordinates.
    public var frame: CGRect { CGRect(origin: .zero, size: size) }
    /// Text-local → document: `transform` about `origin`, then translated to `origin`.
    public var localToDocument: CGAffineTransform {
        text.transform.concatenating(CGAffineTransform(translationX: text.origin.x, y: text.origin.y))
    }

    public init(_ text: TextContent) {
        self.text = text
        let font = Self.font(named: text.fontName, size: text.fontSize)
        self.font = font
        let fontSize = CTFontGetSize(font)
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        if text.tracking != 0 {
            attributes[NSAttributedString.Key(kCTKernAttributeName as String)] = text.tracking / 1000 * Double(fontSize)
        }
        let hasRuns = !text.runs.isEmpty
        self.hasRuns = hasRuns
        let drawnText = hasRuns ? DrawnText(text) : nil
        let attributed = drawnText.map { Self.mixedString(for: text, drawn: $0, font: font, attributes: attributes) }
            ?? NSAttributedString(string: text.string, attributes: attributes)
        self.attributedString = attributed
        let positions = drawnText?.positions
        self.positions = positions
        let hasReducedCapitals = drawnText?.pieces.contains(where: \.isReduced) == true
        let ns = text.string as NSString
        length = ns.length

        let isParagraph = text.boxSize != nil
        let wrapWidth = max(text.boxSize?.width ?? 1e7, 1)
        let fontAscent = CTFontGetAscent(font), fontDescent = CTFontGetDescent(font), fontLeading = CTFontGetLeading(font)
        let spacing = CGFloat(max(text.lineSpacing, 0.01))

        // 1. Break lines (hard breaks always; soft wraps only in paragraph text).
        struct Raw { var range: NSRange; var contentEnd: Int; var line: CTLine?; var ascent, descent, leading, width: CGFloat; var endsParagraph: Bool
                     /// Space between this line and the next.
                     var gap: CGFloat = 0 }
        var raws: [Raw] = []
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let paragraphGap = CGFloat(text.spaceBefore + text.spaceAfter)
        let drawnLength = attributed.length
        // In the drawn letters.
        var start = 0
        while start < drawnLength {
            var count = CTTypesetterSuggestLineBreak(typesetter, start, Double(wrapWidth))
            if count <= 0 {
                count = hasRuns ? (attributed.string as NSString).rangeOfComposedCharacterSequence(at: start).length : 1
            }
            count = min(count, drawnLength - start)
            if let positions { count = positions.wholeLetters(start, count) }
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
            var a: CGFloat = 0, d: CGFloat = 0, l: CGFloat = 0
            let advance = CGFloat(CTLineGetTypographicBounds(line, &a, &d, &l))
            let visible = max(0, advance - CGFloat(CTLineGetTrailingWhitespaceWidth(line)))
            let from = positions?.typed(start) ?? start, to = positions?.typed(start + count) ?? start + count
            let range = NSRange(location: from, length: to - from)
            var contentEnd = NSMaxRange(range)
            var hardBreak = false
            var gap: CGFloat = 0
            if contentEnd > range.location, Self.isLineTerminator(ns.character(at: contentEnd - 1)) {
                hardBreak = true
                if Self.isParagraphTerminator(ns.character(at: contentEnd - 1)) { gap = paragraphGap }
                contentEnd -= 1
                // "\r\n" counts as one terminator.
                if contentEnd > range.location, ns.character(at: contentEnd) == 0x0A, ns.character(at: contentEnd - 1) == 0x0D { contentEnd -= 1 }
            }
            if hasReducedCapitals {
                let bounds = Self.reducedCapitalBounds(in: line)
                a = max(a, bounds.ascent)
                d = max(d, bounds.descent)
                l = max(l, bounds.leading)
            }
            raws.append(Raw(range: range, contentEnd: contentEnd, line: line,
                            ascent: hasRuns && a + d > 0 ? max(a, 0) : max(a, fontAscent),
                            descent: hasRuns && a + d > 0 ? max(d, 0) : max(d, fontDescent),
                            leading: hasRuns && a + d > 0 ? max(l, 0) : max(l, fontLeading),
                            width: visible, endsParagraph: hardBreak, gap: gap))
            start += count
        }
        if length == 0 || Self.isLineTerminator(ns.character(at: length - 1)) {
            let style = hasRuns ? text.typingStyle(at: length) : TextRunStyle()
            let face = hasRuns ? Self.font(for: style, in: text) : font
            let shift = style.baselineShift ?? 0
            raws.append(Raw(range: NSRange(location: length, length: 0), contentEnd: length, line: nil,
                            ascent: max(0, CTFontGetAscent(face) + shift), descent: max(0, CTFontGetDescent(face) - shift),
                            leading: CTFontGetLeading(face), width: 0, endsParagraph: true))
        }
        if !raws.isEmpty {
            raws[raws.count - 1].endsParagraph = true
            raws[raws.count - 1].gap = 0
        }

        // 2. Frame size.
        let frameWidth = text.boxSize?.width ?? (raws.map(\.width).max() ?? 0)
        var totalHeight: CGFloat = 0
        for r in raws { totalHeight += (r.ascent + r.descent + r.leading) * spacing + r.gap }
        size = CGSize(width: max(frameWidth, 0), height: text.boxSize?.height ?? totalHeight)

        // 3. Position lines.
        let flush: CGFloat = switch text.alignment {
        case .left, .justified: 0
        case .center: 0.5
        case .right: 1
        }
        var out: [Line] = []
        var top: CGFloat = 0
        for (i, r) in raws.enumerated() {
            let natural = r.ascent + r.descent + r.leading
            let height = natural * spacing
            let baseline = top + height - r.descent - r.leading
            var ctLine = r.line
            var x = (frameWidth - r.width) * flush
            var width = r.width
            if isParagraph, text.alignment == .justified, !r.endsParagraph, let line = r.line,
               let justified = CTLineCreateJustifiedLine(line, 1.0, Double(frameWidth)) {
                ctLine = justified
                x = 0
                width = max(0, CGFloat(CTLineGetTypographicBounds(justified, nil, nil, nil)) - CGFloat(CTLineGetTrailingWhitespaceWidth(justified)))
            }
            let visible = !isParagraph || i == 0 || baseline + r.descent <= size.height + 0.5
            out.append(Line(range: r.range, contentEnd: r.contentEnd, ctLine: ctLine, x: x, baseline: baseline,
                            top: top, height: height, ascent: r.ascent, descent: r.descent, width: width,
                            isVisible: visible, endsParagraph: r.endsParagraph))
            top += height + r.gap
        }
        lines = out
    }

    // MARK: Fonts

    /// The font for a PostScript name, falling back to the system font when it isn't installed.
    public static func font(named name: String, size: Double) -> CTFont {
        let s = CGFloat(max(size, 0.5))
        let font = CTFontCreateWithName(name as CFString, s, nil)
        if matches(font, named: name) { return font }
        return CTFontCreateUIFontForLanguage(.system, s, nil) ?? font
    }

    package static func isFontInstalled(_ name: String) -> Bool {
        matches(CTFontCreateWithName(name as CFString, 12, nil), named: name)
    }

    private static func matches(_ font: CTFont, named name: String) -> Bool {
        let postScript = CTFontCopyPostScriptName(font) as String
        if postScript.caseInsensitiveCompare(name) == .orderedSame { return true }
        // Accept a family name too ("Helvetica Neue").
        let family = CTFontCopyFamilyName(font) as String
        return family.caseInsensitiveCompare(name) == .orderedSame
    }

    /// Distance from the frame top to the first baseline (the Type tool clicks on a baseline).
    public static func firstBaselineOffset(for text: TextContent) -> CGFloat {
        var t = text
        t.string = ""
        t.boxSize = nil
        return TextLayout(t).lines.first?.baseline ?? 0
    }

    static func isLineTerminator(_ c: unichar) -> Bool {
        c == 0x0A || c == 0x0D || c == 0x2028 || c == 0x2029 || c == 0x0B || c == 0x0C || c == 0x85
    }

    /// The others start a line of the same paragraph.
    private static func isParagraphTerminator(_ c: unichar) -> Bool { c != 0x2028 && c != 0x0B }

    // MARK: Queries

    /// Index of the line that shows a caret at `index`. At a soft wrap the caret goes to the next line.
    public func lineIndex(forCaret index: Int) -> Int {
        let i = clamp(index, 0, length)
        for (n, line) in lines.enumerated() {
            let start = line.range.location, end = start + line.range.length
            guard i >= start else { continue }
            if line.contentEnd < end {
                if i <= line.contentEnd { return n }      // hard break: caret may sit before the terminator
            } else if i < end || n == lines.count - 1 {
                return n
            }
        }
        return max(0, lines.count - 1)
    }

    /// Caret x offset of `index` within line `lineIndex` (text-local).
    public func caretX(_ index: Int, inLine lineIndex: Int) -> CGFloat {
        guard lines.indices.contains(lineIndex) else { return 0 }
        let line = lines[lineIndex]
        guard let ct = line.ctLine else { return line.x }
        let i = clamp(index, line.range.location, line.contentEnd)
        return line.x + CGFloat(CTLineGetOffsetForStringIndex(ct, drawn(i), nil))
    }

    /// Caret segment (top → bottom) for `index`, in text-local coordinates.
    public func caret(at index: Int) -> (top: CGPoint, bottom: CGPoint) {
        let n = lineIndex(forCaret: index)
        guard lines.indices.contains(n) else { return (.zero, CGPoint(x: 0, y: CGFloat(text.fontSize))) }
        let line = lines[n]
        let x = caretX(index, inLine: n)
        return (CGPoint(x: x, y: line.baseline - line.ascent), CGPoint(x: x, y: line.baseline + line.descent))
    }

    /// Nearest caret index to a text-local point.
    public func index(atLocal p: CGPoint) -> Int {
        guard let first = lines.first else { return 0 }
        var n = lines.count - 1
        if p.y < first.top { n = 0 } else {
            // The space between two paragraphs belongs to the nearer line.
            for (i, l) in lines.dropLast().enumerated() where p.y < (l.top + l.height + lines[i + 1].top) / 2 { n = i; break }
        }
        return index(inLine: n, atX: p.x)
    }

    /// Nearest caret index on line `n` to a text-local x.
    public func index(inLine n: Int, atX x: CGFloat) -> Int {
        guard lines.indices.contains(n) else { return 0 }
        let line = lines[n]
        guard let ct = line.ctLine else { return line.range.location }
        let i = CTLineGetStringIndexForPosition(ct, CGPoint(x: x - line.x, y: 0))
        if i == kCFNotFound { return line.range.location }
        let index = clamp(typed(i), line.range.location, line.contentEnd)
        // Between the capitals of one typed letter.
        let isInside = index < line.contentEnd && drawn(index) < i
        guard hasRuns, index > line.range.location || isInside, index < line.contentEnd else { return index }
        let cluster = (text.string as NSString).rangeOfComposedCharacterSequence(at: index)
        guard cluster.location < index || isInside else { return index }
        let start = max(cluster.location, line.range.location), end = min(NSMaxRange(cluster), line.contentEnd)
        let startDistance = abs(x - caretX(start, inLine: n)), endDistance = abs(x - caretX(end, inLine: n))
        return startDistance <= endDistance ? start : end
    }

    /// Selection highlight rectangles (text-local) for a UTF-16 range.
    public func selectionRects(for range: NSRange) -> [CGRect] {
        guard range.length > 0 else { return [] }
        let lo = range.location, hi = range.location + range.length
        var rects: [CGRect] = []
        for (n, line) in lines.enumerated() {
            let ls = line.range.location, le = ls + line.range.length
            guard lo < le, hi > ls else { continue }
            let a = max(lo, ls), b = min(hi, line.contentEnd)
            if !hasRuns {
                let x0 = caretX(a, inLine: n)
                var x1 = caretX(max(a, b), inLine: n)
                if hi > line.contentEnd, line.contentEnd < le { x1 += CGFloat(text.fontSize) * 0.25 }
                if x1 > x0 { rects.append(CGRect(x: x0, y: line.top, width: x1 - x0, height: line.height)) }
                continue
            }
            let drawnEnd = drawn(line.contentEnd), from = drawn(a), to = drawn(b)
            var intervals: [ClosedRange<CGFloat>] = []
            var endIsRTL = false
            var trailingX = caretX(line.contentEnd, inLine: n)
            if let ct = line.ctLine {
                for run in CTLineGetGlyphRuns(ct) as! [CTRun] {
                    guard let span = GlyphSpan(run) else { continue }
                    if line.contentEnd > ls, span.range.contains(drawnEnd - 1) {
                        endIsRTL = span.rightToLeft
                        trailingX = line.x + span.x(at: drawnEnd, in: ct)
                    }
                    let start = max(span.range.lowerBound, from), end = min(span.range.upperBound, to)
                    guard start < end else { continue }
                    let x0 = line.x + span.x(at: start, in: ct)
                    let x1 = line.x + span.x(at: end, in: ct)
                    if x0 != x1 { intervals.append(min(x0, x1)...max(x0, x1)) }
                }
            }
            if hi > line.contentEnd, line.contentEnd < le {
                let width = CGFloat(text.typingStyle(at: line.contentEnd).fontSize ?? text.fontSize) * 0.25
                intervals.append(endIsRTL ? (trailingX - width)...trailingX : trailingX...(trailingX + width))
            }
            var merged: [ClosedRange<CGFloat>] = []
            for interval in intervals.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if let last = merged.last, last.upperBound >= interval.lowerBound {
                    merged[merged.count - 1] = last.lowerBound...max(last.upperBound, interval.upperBound)
                } else {
                    merged.append(interval)
                }
            }
            rects.append(contentsOf: merged.map {
                CGRect(x: $0.lowerBound, y: line.top, width: $0.upperBound - $0.lowerBound, height: line.height)
            })
        }
        return rects
    }

    /// Union of glyph ink and decorations of visible lines (text-local), or nil when nothing draws.
    public var inkBounds: CGRect? {
        var r = CGRect.null
        for line in lines where line.isVisible {
            guard let ct = line.ctLine else { continue }
            let b = CTLineGetBoundsWithOptions(ct, .useGlyphPathBounds)
            if !b.isEmpty {
                r = r.union(CGRect(x: line.x + b.minX, y: line.baseline - b.maxY, width: b.width, height: b.height))
            }
            if hasRuns {
                let pictures = scaledPictureBounds(in: ct)
                if !pictures.isNull { r = r.union(pictures.offsetBy(dx: line.x, dy: 0).applying(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: line.baseline))) }
                for decoration in mixedDecorations(line) { r = r.union(decoration.rect) }
            } else {
                for d in decorationRects(line) { r = r.union(d) }
            }
        }
        return r.isNull || r.isEmpty ? nil : r
    }

    /// Underline / strikethrough bars of a line (text-local).
    func decorationRects(_ line: Line) -> [CGRect] {
        guard line.width > 0, text.isUnderlined || text.isStrikethrough else { return [] }
        let thickness = max(CTFontGetUnderlineThickness(font), CTFontGetSize(font) / 24)
        var out: [CGRect] = []
        if text.isUnderlined {
            let y = line.baseline - CTFontGetUnderlinePosition(font)
            out.append(CGRect(x: line.x, y: y - thickness / 2, width: line.width, height: thickness))
        }
        if text.isStrikethrough {
            let y = line.baseline - CTFontGetXHeight(font) / 2
            out.append(CGRect(x: line.x, y: y - thickness / 2, width: line.width, height: thickness))
        }
        return out
    }

    // MARK: Drawing

    /// Draws visible lines into a y-down context whose CTM maps text-local coordinates, using the
    /// context's current fill color.
    public func draw(in ctx: CGContext) {
        draw(in: ctx, runColors: nil)
    }

    func draw(in ctx: CGContext, runColors: [CGColor]?) {
        ctx.textMatrix = .identity
        for line in lines where line.isVisible {
            if hasRuns {
                drawMixed(line, in: ctx, colors: runColors)
                continue
            }
            if let ct = line.ctLine {
                ctx.saveGState()
                ctx.translateBy(x: line.x, y: line.baseline)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                if let opacity = runColors?.first?.alpha, opacity < 1 { draw(ct, opacity: opacity, in: ctx) } else { CTLineDraw(ct, ctx) }
                ctx.restoreGState()
            }
            for d in decorationRects(line) { ctx.fill(d) }
        }
    }

    /// Color glyphs, such as emoji, bring their own paint, which the fill color's opacity doesn't reach.
    private func draw(_ line: CTLine, opacity: CGFloat, in ctx: CGContext) {
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let face = (CTRunGetAttributes(run) as NSDictionary)[Self.fontKey] as! CTFont
            ctx.saveGState()
            if CTFontGetSymbolicTraits(face).contains(.traitColorGlyphs) { ctx.setAlpha(opacity) }
            CTRunDraw(run, ctx, CFRange(location: 0, length: 0))
            ctx.restoreGState()
        }
    }
}
