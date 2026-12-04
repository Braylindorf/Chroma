import CoreGraphics
import CoreText
import Foundation

/// The outlines of everything `TextRenderer` draws for a text: its letters, underlines and strikethrough bars, as
/// closed contours in document pixels.
///
/// The letters come from the runs, positions and baselines of `TextLayout`, so they sit where the drawn ones do.
/// What isn't drawn has no contour here: lines below a paragraph's box, spaces and fully transparent letters.
///
/// All contours wind the same way around what they fill. Fonts differ in this, and a letter crossing another one or
/// a bar that winds the opposite way would punch a hole in a nonzero winding fill.
package struct TextOutline: Equatable, Sendable {
    package let outline: CubicOutline
    /// The colors of the contours, each once, in drawing order.
    package let colors: [RGBA]

    package enum Failure: Error, Equatable {
        /// No visible letters.
        case empty
        /// The drawn letters aren't the font's own.
        case missingFont(String)
        /// A character drawn from a picture, such as an emoji or a bitmap font's letter.
        case noOutline(String)
        /// More anchors than a `CubicOutline` holds.
        case tooManyAnchors
        case outOfRange
    }

    package init(_ text: TextContent) throws(Failure) {
        let t = text.transform
        guard text.hasVisibleCharacterColor, abs(t.a * t.d - t.b * t.c) > 1e-12 else { throw .empty }
        if let name = text.missingFontName { throw .missingFont(name) }
        let layout = TextLayout(text)
        var builder = Builder(layout)
        for line in layout.lines where line.isVisible {
            try builder.addLetters(of: line)
            try builder.addBars(of: line)
        }
        guard !builder.contours.isEmpty else { throw .empty }
        guard let outline = CubicOutline(subpaths: builder.contours) else { throw .outOfRange }
        self.outline = outline
        colors = builder.colors
    }

    private struct Builder {
        let layout: TextLayout
        /// The layer's color, then each style run's.
        let paints: [RGBA]
        var contours: [Subpath] = []
        var colors: [RGBA] = []
        private var anchorCount = 0
        private var faces: [ObjectIdentifier: GlyphOutlines] = [:]

        init(_ layout: TextLayout) {
            self.layout = layout
            paints = [layout.text.color] + layout.text.runs.map { $0.style.color ?? layout.text.color }
        }

        mutating func addLetters(of line: TextLayout.Line) throws(Failure) {
            guard let ct = line.ctLine else { return }
            for run in CTLineGetGlyphRuns(ct) as! [CTRun] {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                let color = paints[layout.paintIndex(of: attributes)]
                let count = CTRunGetGlyphCount(run)
                guard color.a > 0, count > 0 else { continue }
                var glyphs = [CGGlyph](repeating: 0, count: count)
                var positions = [CGPoint](repeating: .zero, count: count)
                CTRunGetGlyphs(run, CFRange(), &glyphs)
                CTRunGetPositions(run, CFRange(), &positions)
                let font = attributes[kCTFontAttributeName] as! CTFont
                let face = faces[ObjectIdentifier(font)] ?? GlyphOutlines(font)
                faces[ObjectIdentifier(font)] = face
                for i in 0..<count {
                    guard let glyph = face.contours(of: glyphs[i]) else {
                        let character = character(of: run, at: i)
                        // Some fonts report a full box for a blank.
                        if character.allSatisfy(\.isWhitespace) { continue }
                        throw .noOutline(character)
                    }
                    guard !glyph.isEmpty else { continue }
                    // Glyphs are y-up from their position on the baseline.
                    let place = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: line.x + positions[i].x,
                                                  ty: line.baseline - positions[i].y)
                    try add(glyph, through: place, color)
                }
            }
        }

        mutating func addBars(of line: TextLayout.Line) throws(Failure) {
            let bars = layout.hasRuns ? layout.mixedDecorations(line) : layout.decorationRects(line).map { ($0, 0) }
            for (rect, paint) in bars where paints[paint].a > 0 && !rect.isEmpty {
                let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.minX, y: rect.maxY),
                               CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.minY)]
                try add([Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)], through: .identity, paints[paint])
            }
        }

        private mutating func add(_ new: [Subpath], through place: CGAffineTransform, _ color: RGBA) throws(Failure) {
            anchorCount += new.reduce(0) { $0 + $1.anchors.count }
            guard anchorCount <= CubicOutline.elementLimit else { throw .tooManyAnchors }
            contours += VectorPath(name: "", subpaths: new).applying(place.concatenating(layout.localToDocument)).subpaths
            if !colors.contains(color) { colors.append(color) }
        }

        private func character(of run: CTRun, at glyph: Int) -> String {
            var index = 0
            CTRunGetStringIndices(run, CFRange(location: glyph, length: 1), &index)
            let string = layout.text.string as NSString
            guard (0..<string.length).contains(index) else { return "A character" }
            return string.substring(with: string.rangeOfComposedCharacterSequence(at: index))
        }
    }
}

/// The contours of a font's glyphs at its size, y-up around each glyph's origin. Built once per glyph.
private final class GlyphOutlines {
    private let font: CTFont
    private let drawsPictures: Bool
    private var known: [CGGlyph: [Subpath]?] = [:]

    init(_ font: CTFont) {
        self.font = font
        func has(_ tables: String...) -> Bool {
            tables.contains { CTFontHasTable(font, $0.utf8.reduce(0) { $0 << 8 | CTFontTableTag($1) }) }
        }
        // Core Text traces outlines for a font of bitmaps alone, but draws the bitmaps.
        drawsPictures = CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
            || has("bdat", "EBDT", "CBDT", "sbix") && !has("glyf", "CFF ", "CFF2", "hvgl")
    }

    /// Empty for a glyph that draws nothing, nil for one drawn without an outline.
    func contours(of glyph: CGGlyph) -> [Subpath]? {
        if let result = known[glyph] { return result }
        let result = make(glyph)
        known[glyph] = .some(result)
        return result
    }

    private func make(_ glyph: CGGlyph) -> [Subpath]? {
        if !drawsPictures, let path = CTFontCreatePathForGlyph(font, glyph, nil), !path.isEmpty {
            return Self.wound(Self.contours(of: path))
        }
        var glyph = glyph
        let ink = CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, nil, 1)
        return ink.width > 0 && ink.height > 0 ? nil : []
    }

    /// Quadratic curves become the cubics that trace the same points.
    private static func contours(of path: CGPath) -> [Subpath] {
        var result: [Subpath] = []
        var anchors: [PathAnchor] = []
        func curve(_ control1: CGPoint, _ control2: CGPoint, to point: CGPoint) {
            guard !anchors.isEmpty else { return }
            anchors[anchors.count - 1].outHandle = control1
            anchors.append(PathAnchor(point, in: control2))
        }
        func finish() {
            defer { anchors.removeAll(keepingCapacity: true) }
            // A curve back to the start arrives at the first anchor.
            if anchors.count > 1, let last = anchors.last, last.point == anchors[0].point {
                anchors.removeLast()
                anchors[0].inHandle = last.inHandle
            }
            guard anchors.count > 1 else { return }
            for i in anchors.indices where isSmooth(anchors[i]) { anchors[i].kind = .smooth }
            result.append(Subpath(anchors: anchors, isClosed: true))
        }
        path.applyWithBlock { element in
            let p = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint:
                finish()
                anchors.append(PathAnchor(p[0]))
            case .addLineToPoint:
                // Ending where the contour began, it is the closing segment.
                anchors.append(PathAnchor(p[0]))
            case .addQuadCurveToPoint:
                guard let start = anchors.last?.point else { return }
                func toward(_ end: CGPoint) -> CGPoint {
                    CGPoint(x: end.x + (p[0].x - end.x) * 2 / 3, y: end.y + (p[0].y - end.y) * 2 / 3)
                }
                curve(toward(start), toward(p[1]), to: p[1])
            case .addCurveToPoint:
                curve(p[0], p[1], to: p[2])
            case .closeSubpath:
                finish()
            @unknown default: break
            }
        }
        finish()
        return result
    }

    private static func isSmooth(_ anchor: PathAnchor) -> Bool {
        guard anchor.hasInHandle, anchor.hasOutHandle else { return false }
        let a = anchor.inHandle - anchor.point, b = anchor.outHandle - anchor.point
        let lengths = hypot(a.x, a.y) * hypot(b.x, b.y)
        return a.x * b.x + a.y * b.y < 0 && abs(a.x * b.y - a.y * b.x) <= lengths * 0.01
    }

    /// Reverses the parts of a glyph that wind clockwise around what they fill. Parts whose bounds are apart don't
    /// affect each other, so each part fills the same area either way around.
    private static func wound(_ contours: [Subpath]) -> [Subpath] {
        let areas = contours.map(signedArea)
        guard areas.contains(where: { $0 < 0 }) else { return contours }
        var parts: [(bounds: CGRect, members: [Int])] = []
        for (i, contour) in contours.enumerated() {
            var part = (bounds: CubicOutline.cgPath(for: [contour]).boundingBoxOfPath, members: [i])
            // Merging grows the bounds, which can then reach a part it missed.
            while let hit = parts.firstIndex(where: { $0.bounds.intersects(part.bounds) }) {
                let other = parts.remove(at: hit)
                part = (part.bounds.union(other.bounds), other.members + part.members)
            }
            parts.append(part)
        }
        var result = contours
        for part in parts where part.members.reduce(0, { $0 + areas[$1] }) < 0 {
            for i in part.members {
                result[i].anchors = contours[i].anchors.reversed().map {
                    PathAnchor($0.point, in: $0.outHandle, out: $0.inHandle, kind: $0.kind)
                }
            }
        }
        return result
    }

    /// The area a contour encloses, positive when it runs counterclockwise with y up.
    private static func signedArea(_ contour: Subpath) -> Double {
        var sum = 0.0
        for (i, a) in contour.anchors.enumerated() {
            let b = contour.anchors[(i + 1) % contour.anchors.count]
            let p0 = a.point, p1 = a.outHandle, p2 = b.inHandle, p3 = b.point
            sum += p0.x * (6 * p1.y + 3 * p2.y + p3.y) + 3 * p1.x * (p2.y + p3.y - 2 * p0.y)
                + 3 * p2.x * (2 * p3.y - p0.y - p1.y) - p3.x * (p0.y + 3 * p1.y + 6 * p2.y)
        }
        return sum / 20
    }
}

extension TextContent {
    /// A font the text asks for that isn't installed. Its letters then keep the pixels they were drawn with.
    package var missingFontName: String? {
        let overrides = runs.compactMap { run in run.style.fontName.map { (name: $0, length: run.range.length) } }
        var names = Set(overrides.map(\.name))
        if overrides.reduce(0, { $0 + $1.length }) < string.utf16.count { names.insert(fontName) }
        return names.sorted().first { !TextLayout.isFontInstalled($0) }
    }
}
