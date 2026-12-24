import CoreGraphics
import CoreText
import Foundation

extension TextLayout {
    static let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
    private static let kernKey = NSAttributedString.Key(kCTKernAttributeName as String)
    private static let baselineKey = NSAttributedString.Key(kCTBaselineOffsetAttributeName as String)
    private static let styleKey = NSAttributedString.Key("ChromaTextRun")
    /// On capitals drawn smaller than the type's size.
    private static let reducedKey = NSAttributedString.Key("ChromaReducedCapitals")

    /// Keeps the uniform attribute construction on its own path. Mixed text adds one span at a time
    /// and reuses Core Text fonts across spans that look the same.
    static func mixedString(for text: TextContent, drawn: DrawnText, font: CTFont,
                            attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        struct Face: Hashable { let name: String; let size, horizontal, vertical: Double; let isSmallCaps, isReduced: Bool }
        let result = NSMutableAttributedString(string: drawn.string, attributes: attributes)
        var fonts = [Face(name: text.fontName, size: text.fontSize, horizontal: 1, vertical: 1, isSmallCaps: false, isReduced: false): font]
        result.beginEditing()
        for piece in drawn.pieces {
            let style = text.runs[piece.run].style
            let key = Face(name: style.fontName ?? text.fontName, size: style.fontSize ?? text.fontSize,
                           horizontal: style.horizontalScale ?? 1, vertical: style.verticalScale ?? 1,
                           isSmallCaps: style.caps == .small && !piece.isReduced, isReduced: piece.isReduced)
            let face = fonts[key] ?? {
                let face = Self.font(for: style, in: text)
                return key.isReduced ? SmallCapitals.reduced(face) : key.isSmallCaps ? SmallCapitals.font(face) : face
            }()
            fonts[key] = face
            var attrs = attributes
            attrs[fontKey] = face
            attrs[styleKey] = piece.run
            attrs[reducedKey] = piece.isReduced ? true : nil
            let tracking = style.tracking ?? text.tracking
            // Font changes affect the pixel size of inherited tracking too. Reduced capitals keep the spacing of their size.
            let size = CTFontGetSize(face) / (piece.isReduced ? SmallCapitals.reduction : 1) * CTFontGetMatrix(face).a
            attrs[kernKey] = tracking == 0 ? nil : tracking / 1000 * Double(size)
            attrs[baselineKey] = style.baselineShift
            result.setAttributes(attrs, range: piece.range)
        }
        result.endEditing()
        return result
    }

    /// The font of a run's letters, stretched by its scale. The scale is the font's matrix, which its metrics,
    /// advances and the fonts that stand in for it follow.
    static func font(for style: TextRunStyle, in text: TextContent) -> CTFont {
        let font = font(named: style.fontName ?? text.fontName, size: style.fontSize ?? text.fontSize)
        func scale(_ value: Double?) -> Double {
            value.map { clamp($0, TextRunStyle.scaleRange.lowerBound, TextRunStyle.scaleRange.upperBound) } ?? 1
        }
        let x = scale(style.horizontalScale), y = scale(style.verticalScale)
        guard x != 1 || y != 1 else { return font }
        var matrix = CGAffineTransform(scaleX: x, y: y)
        return CTFontCreateCopyWithAttributes(font, 0, &matrix, nil)
    }

    /// The font size of a run's letters over the size of the type it belongs to.
    private static func reduction(of attributes: NSDictionary) -> CGFloat {
        attributes[reducedKey] == nil ? 1 : SmallCapitals.reduction
    }

    /// What reduced capitals take up in their line: as much as letters of the type's size.
    static func reducedCapitalBounds(in line: CTLine) -> (ascent: CGFloat, descent: CGFloat, leading: CGFloat) {
        var result: (ascent: CGFloat, descent: CGFloat, leading: CGFloat) = (0, 0, 0)
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let attributes = CTRunGetAttributes(run) as NSDictionary, reduction = reduction(of: attributes)
            guard reduction != 1 else { continue }
            let face = attributes[fontKey] as! CTFont
            let shift = attributes[baselineKey] as? CGFloat ?? 0
            result.ascent = max(result.ascent, CTFontGetAscent(face) / reduction + shift)
            result.descent = max(result.descent, CTFontGetDescent(face) / reduction - shift)
            result.leading = max(result.leading, CTFontGetLeading(face) / reduction)
        }
        return result
    }

    /// The area of a line's stretched pictures, such as emoji. Core Text leaves the scale out of part of theirs.
    func scaledPictureBounds(in line: CTLine) -> CGRect {
        var result = CGRect.null
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let face = attributes[Self.fontKey] as! CTFont
            guard !CTFontGetMatrix(face).isIdentity, CTFontGetSymbolicTraits(face).contains(.traitColorGlyphs), let span = GlyphSpan(run) else { continue }
            let shift = attributes[Self.baselineKey] as? CGFloat ?? 0
            result = result.union(CGRect(x: span.left, y: shift - CTFontGetDescent(face), width: span.right - span.left,
                                         height: CTFontGetAscent(face) + CTFontGetDescent(face)))
        }
        return result
    }

    // MARK: Typed and drawn positions

    func drawn(_ index: Int) -> Int { positions?.drawn(index) ?? index }
    func typed(_ index: Int) -> Int { positions?.typed(index) ?? index }

    /// Its range and positions are those of the drawn letters.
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
            start.x *= CTRunGetTextMatrix(run).a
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
                    Self.draw(run, in: context)
                    context.restoreGState()
                    continue
                }
                context.setFillColor(color)
            }
            Self.draw(run, in: context)
        }
        context.restoreGState()
        context.saveGState()
        for decoration in mixedDecorations(line) {
            if let colors { context.setFillColor(colors[decoration.paint]) }
            context.fill(decoration.rect)
        }
        context.restoreGState()
    }

    private static func draw(_ run: CTRun, in context: CGContext) {
        let face = (CTRunGetAttributes(run) as NSDictionary)[fontKey] as! CTFont
        let scale = CTFontGetMatrix(face)
        guard !scale.isIdentity else { CTRunDraw(run, context, CFRange(location: 0, length: 0)); return }
        // Core Text draws a run without its font's matrix, and emoji at the wrong size with it, so the context stretches.
        // The positions are those before the matrix.
        let count = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRange(), &glyphs)
        CTRunGetPositions(run, CFRange(), &positions)
        context.saveGState()
        context.concatenate(scale)
        CTFontDrawGlyphs(unscaled(face), glyphs, positions, count, context)
        context.restoreGState()
    }

    /// The font without the scale of its letters.
    private static func unscaled(_ font: CTFont) -> CTFont {
        guard !CTFontGetMatrix(font).isIdentity else { return font }
        var identity = CGAffineTransform.identity
        return CTFontCreateCopyWithAttributes(font, 0, &identity, nil)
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
        end = drawn(end)
        var result: [(rect: CGRect, paint: Int)] = []
        /// Bars that continue each other are one, so no edge shows between them.
        func add(_ rect: CGRect, _ paint: Int) {
            if let i = result.lastIndex(where: { $0.paint == paint && abs($0.rect.minY - rect.minY) < 0.001 && abs($0.rect.height - rect.height) < 0.001 }),
               abs(result[i].rect.maxX - rect.minX) < 0.001 || abs(rect.maxX - result[i].rect.minX) < 0.001 {
                result[i].rect = result[i].rect.union(rect)
            } else {
                result.append((rect, paint))
            }
        }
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
            // The lines stretch with the letters. Some fonts, such as PingFang on macOS 27.0, give a stretched font other proportions.
            let plain = Self.unscaled(face), scale = CTFontGetMatrix(face).d / Self.reduction(of: attrs)
            let thickness = max(CTFontGetUnderlineThickness(plain), CTFontGetSize(plain) / 24) * scale
            let baseline = line.baseline - (style.baselineShift ?? 0)
            if underline {
                let y = baseline - CTFontGetUnderlinePosition(plain) * scale - thickness / 2
                add(CGRect(x: x, y: y, width: width, height: thickness), index)
            }
            if strike {
                let y = baseline - CTFontGetXHeight(plain) * scale / 2 - thickness / 2
                add(CGRect(x: x, y: y, width: width, height: thickness), index)
            }
        }
        return result
    }
}
