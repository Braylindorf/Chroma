import CoreGraphics
import CoreText
import Foundation

extension TextLayout {
    private static let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
    private static let kernKey = NSAttributedString.Key(kCTKernAttributeName as String)
    private static let baselineKey = NSAttributedString.Key(kCTBaselineOffsetAttributeName as String)
    private static let styleKey = NSAttributedString.Key("ChromaTextRun")

    /// Keeps the uniform attribute construction on its own path. Mixed text adds one span at a time
    /// and reuses Core Text fonts across spans with the same name and size.
    static func mixedString(for text: TextContent, font: CTFont,
                            attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        struct FontKey: Hashable { let name: String; let size: Double }
        let result = NSMutableAttributedString(string: text.string, attributes: attributes)
        var fonts = [FontKey(name: text.fontName, size: text.fontSize): font]
        result.beginEditing()
        for (index, run) in text.runs.enumerated() {
            let key = FontKey(name: run.style.fontName ?? text.fontName, size: run.style.fontSize ?? text.fontSize)
            let face = fonts[key] ?? Self.font(named: key.name, size: key.size)
            fonts[key] = face
            var attrs = attributes
            attrs[fontKey] = face
            attrs[styleKey] = index
            let tracking = run.style.tracking ?? text.tracking
            // Font changes affect the pixel size of inherited tracking too.
            attrs[kernKey] = tracking == 0 ? nil : tracking / 1000 * Double(CTFontGetSize(face))
            attrs[baselineKey] = run.style.baselineShift
            result.setAttributes(attrs, range: run.range)
        }
        result.endEditing()
        return result
    }

    struct GlyphSpan {
        let range: Range<Int>
        let left: CGFloat
        let right: CGFloat
        let rightToLeft: Bool

        init?(_ run: CTRun) {
            guard CTRunGetGlyphCount(run) > 0 else { return nil }
            let sr = CTRunGetStringRange(run)
            guard sr.location >= 0, sr.length > 0 else { return nil }
            range = sr.location..<(sr.location + sr.length)
            var start = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &start)
            let end = start.x + CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil))
            left = min(start.x, end)
            right = max(start.x, end)
            rightToLeft = CTRunGetStatus(run).contains(.rightToLeft)
        }

        func x(at index: Int, in line: CTLine) -> CGFloat {
            if index <= range.lowerBound { return rightToLeft ? right : left }
            if index >= range.upperBound { return rightToLeft ? left : right }
            var secondary: CGFloat = 0
            let primary = CTLineGetOffsetForStringIndex(line, index, &secondary)
            if (left...right).contains(secondary), !(left...right).contains(primary) { return secondary }
            return clamp(primary, left, right)
        }
    }

    func mixedColors(in space: CGColorSpace) -> [CGColor] {
        [text.color.cgColor(in: space)] + text.runs.map { ($0.style.color ?? text.color).cgColor(in: space) }
    }

    func drawMixed(_ line: Line, in context: CGContext, colors: [CGColor]?) {
        guard let ct = line.ctLine else { return }
        let glyphs = CTLineGetGlyphRuns(ct) as! [CTRun]
        context.saveGState()
        context.translateBy(x: line.x, y: line.baseline)
        context.scaleBy(x: 1, y: -1)
        for run in glyphs {
            context.textPosition = .zero
            if let colors {
                let attrs = CTRunGetAttributes(run) as NSDictionary
                let color = colors[paintIndex(of: attrs)]
                guard color.alpha > 0 else { continue }
                let face = attrs[Self.fontKey] as! CTFont
                if color.alpha < 1, CTFontGetSymbolicTraits(face).contains(.traitColorGlyphs) {
                    // Bitmap glyphs use their own paint, so apply run opacity to the context.
                    context.saveGState()
                    context.setAlpha(color.alpha)
                    CTRunDraw(run, context, CFRange(location: 0, length: 0))
                    context.restoreGState()
                    continue
                }
                context.setFillColor(color)
            }
            CTRunDraw(run, context, CFRange(location: 0, length: 0))
        }
        context.restoreGState()
        context.saveGState()
        for decoration in mixedDecorations(line) {
            if let colors { context.setFillColor(colors[decoration.paint]) }
            context.fill(decoration.rect)
        }
        context.restoreGState()
    }

    /// Where the run's color is in `mixedColors`: 0 for the layer's, else one past its style run.
    func paintIndex(of attributes: NSDictionary) -> Int {
        if let index = attributes[Self.styleKey] as? Int { return index + 1 }
        return 0
    }

    func mixedDecorations(_ line: Line) -> [(rect: CGRect, paint: Int)] {
        guard let ct = line.ctLine, line.width > 0 else { return [] }
        let ns = text.string as NSString
        var end = line.contentEnd
        if CTLineGetTrailingWhitespaceWidth(ct) > 0 {
            while end > line.range.location,
                  let scalar = UnicodeScalar(ns.character(at: end - 1)),
                  CharacterSet.whitespaces.contains(scalar) { end -= 1 }
        }
        var result: [(CGRect, Int)] = []
        let glyphs = CTLineGetGlyphRuns(ct) as! [CTRun]
        for run in glyphs {
            let attrs = CTRunGetAttributes(run) as NSDictionary
            let index = paintIndex(of: attrs)
            let style = index == 0 ? TextRunStyle() : text.runs[index - 1].style
            let underline = style.isUnderlined ?? text.isUnderlined
            let strike = style.isStrikethrough ?? text.isStrikethrough
            guard underline || strike, let span = GlyphSpan(run), span.range.lowerBound < end else { continue }
            let face = attrs[Self.fontKey] as! CTFont
            let x0 = span.x(at: span.range.lowerBound, in: ct)
            let x1 = span.x(at: min(end, span.range.upperBound), in: ct)
            let x = line.x + min(x0, x1), width = abs(x1 - x0)
            guard width > 0 else { continue }
            let thickness = max(CTFontGetUnderlineThickness(face), CTFontGetSize(face) / 24)
            let baseline = line.baseline - (style.baselineShift ?? 0)
            if underline {
                let y = baseline - CTFontGetUnderlinePosition(face) - thickness / 2
                result.append((CGRect(x: x, y: y, width: width, height: thickness), index))
            }
            if strike {
                let y = baseline - CTFontGetXHeight(face) / 2 - thickness / 2
                result.append((CGRect(x: x, y: y, width: width, height: thickness), index))
            }
        }
        return result
    }
}
