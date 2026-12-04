import CoreGraphics
import Foundation

public struct LayerID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let raw: UUID
    public init() { raw = UUID() }
    public init(raw: UUID) { self.raw = raw }
    public var description: String { String(raw.uuidString.prefix(8)) }
}

public struct LayerLocks: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    /// Painting can't change alpha (only existing pixels are recolored).
    public static let transparency = LayerLocks(rawValue: 1 << 0)
    /// No pixel edits at all.
    public static let pixels = LayerLocks(rawValue: 1 << 1)
    /// Can't be moved or transformed.
    public static let position = LayerLocks(rawValue: 1 << 2)
    public static let all: LayerLocks = [.transparency, .pixels, .position]
}

/// Raster pixels placed in the document. Document pixel (x, y) = surface pixel (x − offset.x, y − offset.y).
public struct RasterContent: Sendable {
    public var surface: TiledSurface
    public var offset: IntPoint
    /// Imported plane rectangle in surface coordinates, including any all-zero border.
    /// A layer translation changes only `offset`.
    public var declaredExtent: IntRect?

    public init(surface: TiledSurface = TiledSurface(), offset: IntPoint = .zero, declaredExtent: IntRect? = nil) {
        self.surface = surface; self.offset = offset; self.declaredExtent = declaredExtent
    }
    public init(buffer: PixelBuffer, at origin: IntPoint = .zero, format: PixelFormat = .rgba16f) {
        self.surface = TiledSurface(buffer: buffer, format: format)
        self.offset = origin
    }
    /// Empty raster in `format`.
    public init(format: PixelFormat) {
        self.surface = TiledSurface(format: format)
        self.offset = .zero
    }

    /// Empty raster positioned in document coordinates.
    public init(format: PixelFormat, at origin: IntPoint) {
        self.surface = TiledSurface(format: format)
        self.offset = origin
    }

    /// Reads a rectangle given in document coordinates.
    public func read(documentRect r: IntRect) -> PixelBuffer { surface.read(r.offsetBy(dx: -offset.x, dy: -offset.y)) }
    /// Writes a buffer whose top-left is at a document coordinate.
    public mutating func write(_ b: PixelBuffer, atDocument p: IntPoint) { surface.write(b, at: p - offset) }
    /// Read-modify-write in document coordinates.
    public mutating func modify(documentRect r: IntRect, _ body: (inout PixelBuffer) throws -> Void) rethrows {
        try surface.modify(r.offsetBy(dx: -offset.x, dy: -offset.y), body)
    }
    public func pixel(atDocument p: IntPoint) -> SIMD4<Float> { surface.pixel(at: p - offset) }
    /// Tight content bounds in document coordinates.
    public func contentBounds() -> IntRect? { surface.contentBounds()?.offset(by: offset) }
    /// Tight bounds of retained samples, including exact color under zero alpha.
    public func losslessBounds() -> IntRect? { surface.losslessBounds()?.offset(by: offset) }

    /// Declared rectangle expanded to contain any retained samples outside it.
    public func planeBounds() -> IntRect? {
        let content = losslessBounds()
        guard let declared = declaredExtent?.offset(by: offset) else { return content }
        return content.map { declared.union($0) } ?? declared
    }
}

/// A layer mask with byte or full-range word coverage and a document-space origin.
/// Pixels outside its rectangle take the byte-valued default.
public struct LayerMask: Sendable {
    /// Stable through painting and COW; a replacement mask has its own identity.
    public let identity = Revision.next()
    /// The legacy byte plane. Word masks keep their samples in `wordBuffer`.
    public var buffer: GrayBuffer
    package var wordBuffer: GrayMask16?
    public var origin: IntPoint
    public var defaultValue: UInt8
    public var isEnabled: Bool
    /// Moves with the layer when true.
    public var isLinked: Bool
    /// The PSD this mask came from stores the complement of its effective coverage. Export writes it back that way.
    package var psdInverted = false
    public var revision: UInt64

    public init(size: IntSize, fill: UInt8 = 255, origin: IntPoint = .zero) {
        buffer = GrayBuffer(size: size, value: fill)
        self.origin = origin
        defaultValue = fill
        isEnabled = true
        isLinked = true
        revision = Revision.next()
    }
    /// Dimensions of the stored coverage plane.
    public var size: IntSize { wordBuffer?.size ?? buffer.size }
    package var bounds: IntRect { IntRect(size: size) }
    package var is16Bit: Bool { wordBuffer != nil }

    /// Eight-bit coverage for selections and panel thumbnails.
    public func value(atDocument p: IntPoint) -> UInt8 {
        if wordBuffer != nil { return UInt8((UInt32(code(atDocument: p)) + 128) / 257) }
        let lp = p - origin
        return buffer.bounds.contains(lp) ? buffer[lp.x, lp.y] : defaultValue
    }

    /// Full-range coverage. Byte samples expand by 257.
    public func code(atDocument p: IntPoint) -> UInt16 {
        guard let wordBuffer else { return UInt16(value(atDocument: p)) * 257 }
        let lp = p - origin
        return bounds.contains(lp) ? wordBuffer.data[lp.y * wordBuffer.size.width + lp.x] : UInt16(defaultValue) * 257
    }

    /// Normalized coverage used by compositors and painting.
    public func coverage(atDocument p: IntPoint) -> Float {
        if wordBuffer != nil { return Float(code(atDocument: p)) / 65535 }
        return Float(value(atDocument: p)) / 255
    }

    /// Replace the byte plane with immutable full-range storage.
    package mutating func setWordBuffer(_ words: GrayMask16) {
        buffer = GrayBuffer(size: .zero)
        wordBuffer = words
    }

    package mutating func promoteTo16Bit() {
        guard wordBuffer == nil else { return }
        setWordBuffer(GrayMask16(size: buffer.size, data: buffer.data.map { UInt16($0) * 257 }))
        touch()
    }

    package mutating func narrowTo8Bit() {
        guard let wordBuffer else { return }
        buffer = GrayBuffer(width: wordBuffer.size.width, height: wordBuffer.size.height,
                            data: wordBuffer.data.map { UInt8((UInt32($0) + 128) / 257) })
        self.wordBuffer = nil
        touch()
    }

    package mutating func invertCoverage() {
        if wordBuffer != nil { wordBuffer?.invert() }
        else { buffer = buffer.inverted() }
        defaultValue = 255 - defaultValue
        touch()
    }

    /// Call after editing coverage so GPU caches refresh.
    public mutating func touch() { revision = Revision.next() }
}

public enum TextAlignment: String, Codable, Sendable, CaseIterable { case left, center, right, justified }

/// Editable text. The layer also keeps a rendered raster (see `LayerContent.text`).
public struct TextContent: Codable, Sendable, Equatable {
    public var string: String { didSet { refreshRuns() } }
    /// PostScript font name, e.g. "HelveticaNeue-Bold".
    public var fontName: String { didSet { refreshRuns() } }
    /// Point size in document pixels.
    public var fontSize: Double { didSet { refreshRuns() } }
    public var color: RGBA { didSet { refreshRuns() } }
    public var alignment: TextAlignment
    /// Line height multiplier (1 = font default).
    public var lineSpacing: Double
    /// Extra spacing in 1/1000 em (tracking units).
    public var tracking: Double { didSet { refreshRuns() } }
    public var isUnderlined: Bool { didSet { refreshRuns() } }
    public var isStrikethrough: Bool { didSet { refreshRuns() } }
    public var antialiased: Bool
    /// Top-left of the text frame in document coordinates.
    public var origin: CGPoint
    /// Paragraph text box size; nil = point text (no wrapping).
    public var boxSize: CGSize?
    /// Extra transform applied about `origin` (from Free Transform).
    public var transform: CGAffineTransform

    /// Space above each paragraph but the first and below each but the last, in document pixels, from 0 to `maxSpace`.
    /// The optional storage omits the keys for text without any.
    public var spaceBefore: Double {
        get { storedSpaceBefore ?? 0 }
        set { storedSpaceBefore = newValue > 0 ? min(newValue, Self.maxSpace) : nil }
    }
    public var spaceAfter: Double {
        get { storedSpaceAfter ?? 0 }
        set { storedSpaceAfter = newValue > 0 ? min(newValue, Self.maxSpace) : nil }
    }
    static let maxSpace = 1e6
    private(set) var storedSpaceBefore: Double?
    private(set) var storedSpaceAfter: Double?

    /// Sorted, nonoverlapping UTF-16 overrides. The optional storage omits the key for uniform text.
    public var runs: [TextRun] { storedRuns ?? [] }
    var storedRuns: [TextRun]?

    private enum CodingKeys: String, CodingKey {
        case string, fontName, fontSize, color, alignment, lineSpacing, tracking, isUnderlined, isStrikethrough
        case antialiased, origin, boxSize, transform
        case storedSpaceBefore = "spaceBefore", storedSpaceAfter = "spaceAfter"
        case storedRuns = "runs"
    }

    private mutating func refreshRuns() {
        if let storedRuns { storeNormalizedRuns(storedRuns) }
    }

    public init(string: String = "", fontName: String = "HelveticaNeue", fontSize: Double = 48,
                color: RGBA = .black, alignment: TextAlignment = .left, origin: CGPoint = .zero) {
        self.string = string; self.fontName = fontName; self.fontSize = fontSize; self.color = color
        self.alignment = alignment; self.lineSpacing = 1; self.tracking = 0
        self.isUnderlined = false; self.isStrikethrough = false; self.antialiased = true
        self.origin = origin; self.boxSize = nil; self.transform = .identity
    }
}

public enum ShapeKind: Codable, Sendable, Equatable {
    case rectangle(cornerRadius: Double)
    case ellipse
    case polygon(sides: Int, starInset: Double)   // starInset 0 = regular polygon
    case line(arrowStart: Bool, arrowEnd: Bool)   // drawn from rect.min to rect.max
    case path([CGPoint], closed: Bool)            // document-space polyline
    case cubicPath(CubicOutline)

    package var isCubicPath: Bool { if case .cubicPath = self { true } else { false } }
}

public enum StrokeAlignment: String, Codable, Sendable, CaseIterable { case inside, center, outside }

/// Editable vector shape. The layer also keeps a rendered raster.
public struct ShapeContent: Codable, Sendable, Equatable {
    public var kind: ShapeKind
    /// Bounding rect in document coordinates (for `.line`, minX/minY → maxX/maxY is the segment;
    /// width/height may be negative to encode direction). Cubic outlines derive their bounds from their anchors.
    public var rect: CGRect
    /// Local canvas boundary carried by a cubic shape made from a path that starts filled.
    public var initialPathFillBounds: CGRect?
    public var fill: RGBA?
    public var stroke: RGBA?
    public var strokeWidth: Double
    public var strokeAlignment: StrokeAlignment
    public var transform: CGAffineTransform
    public var antialiased: Bool

    public init(kind: ShapeKind, rect: CGRect, fill: RGBA? = .black, stroke: RGBA? = nil, strokeWidth: Double = 0) {
        self.kind = kind; self.rect = rect; self.fill = fill; self.stroke = stroke; self.strokeWidth = strokeWidth
        self.strokeAlignment = .center; self.transform = .identity; self.antialiased = true
    }
}

public struct GroupContent: Sendable {
    /// Bottom-to-top, like `Document.layers`.
    public var children: [Layer]
    public var isExpanded: Bool
    public var artboard: Artboard?
    public init(children: [Layer] = [], isExpanded: Bool = true) { self.children = children; self.isExpanded = isExpanded }
}

public enum LayerContent: Sendable {
    case pixels(RasterContent)
    case inks(CMYKRaster)
    case text(TextContent, rendered: RasterContent)
    case shape(ShapeContent, rendered: RasterContent)
    case group(GroupContent)
    case adjustment(Adjustment)
    /// Solid color fill layer covering the whole canvas.
    case solidColor(RGBA)
    case gradientFill(GradientFill)
    case patternFill(PatternFill)
}

public enum LayerKind: String, Sendable, Codable { case pixels, text, shape, group, adjustment, solidColor, gradientFill, patternFill }

public struct Layer: Identifiable, Sendable {
    public var id: LayerID
    public var name: String
    public var content: LayerContent
    public var isVisible: Bool
    /// Layer opacity 0…1 (affects everything, including future layer effects).
    public var opacity: Float
    /// Fill opacity 0…1 (content only).
    public var fillOpacity: Float
    public var blendMode: BlendMode
    public var locks: LayerLocks
    public var mask: LayerMask?
    /// A document-space path that clips this layer independently of its pixel mask.
    public var vectorMask: VectorMask?
    /// Joins the clipping chain of the sibling below. The bottom sibling renders as a base.
    public var isClippingMask: Bool
    /// Layer effects (drop shadow, stroke, …). nil = none. Not applied to adjustment layers.
    public var style: LayerStyle?

    public init(id: LayerID = LayerID(), name: String, content: LayerContent) {
        self.id = id; self.name = name; self.content = content
        isVisible = true; opacity = 1; fillOpacity = 1
        if case .group = content { blendMode = .passThrough } else { blendMode = .normal }
        locks = []; mask = nil; isClippingMask = false; style = nil
    }

    public static func pixels(_ name: String, buffer: PixelBuffer? = nil, at origin: IntPoint = .zero,
                              format: PixelFormat = .rgba16f) -> Layer {
        Layer(name: name, content: .pixels(buffer.map { RasterContent(buffer: $0, at: origin, format: format) }
                                           ?? RasterContent(format: format, at: origin)))
    }
    public static func group(_ name: String, children: [Layer] = []) -> Layer {
        Layer(name: name, content: .group(GroupContent(children: children)))
    }

    public var kind: LayerKind {
        switch content {
        case .pixels, .inks: .pixels
        case .text: .text
        case .shape: .shape
        case .group: .group
        case .adjustment: .adjustment
        case .solidColor: .solidColor
        case .gradientFill: .gradientFill
        case .patternFill: .patternFill
        }
    }
    public var isGroup: Bool { if case .group = content { true } else { false } }

    /// The pixels the compositor draws for this layer: the raster of pixel layers, or the rendered
    /// cache of text/shape layers. nil for groups, adjustments and fills.
    public var raster: RasterContent? {
        switch content {
        case .pixels(let r): r
        case .text(_, let r): r
        case .shape(_, let r): r
        default: nil
        }
    }

    public var children: [Layer]? { if case .group(let g) = content { g.children } else { nil } }

    /// Includes rendered caches and nested layers.
    package var containsExact16BitRaster: Bool {
        raster?.surface.format == .rgba16u || children?.contains { $0.containsExact16BitRaster } == true
    }

    /// In-place mutation of a *pixel* layer's raster without triggering a copy of all its tiles.
    /// Returns nil (and doesn't call `body`) for non-pixel layers.
    @discardableResult
    public mutating func withPixels<T>(_ body: (inout RasterContent) throws -> T) rethrows -> T? {
        guard case .pixels(var r) = content else { return nil }
        content = .solidColor(.clear) // drop the enum's reference so `r` is uniquely owned
        defer { content = .pixels(r) }
        return try body(&r)
    }

    /// In-place mutation of the raster of a pixel, text or shape layer (text/shape: the rendered cache).
    @discardableResult
    public mutating func withRaster<T>(_ body: (inout RasterContent) throws -> T) rethrows -> T? {
        switch content {
        case .pixels(var r):
            content = .solidColor(.clear); defer { content = .pixels(r) }; return try body(&r)
        case .text(let t, var r):
            content = .solidColor(.clear); defer { content = .text(t, rendered: r) }; return try body(&r)
        case .shape(let s, var r):
            content = .solidColor(.clear); defer { content = .shape(s, rendered: r) }; return try body(&r)
        default:
            return nil
        }
    }

    /// In-place mutation of a group's children. Returns nil for non-groups.
    @discardableResult
    public mutating func withChildren<T>(_ body: (inout [Layer]) throws -> T) rethrows -> T? {
        guard case .group(var g) = content else { return nil }
        content = .solidColor(.clear); defer { content = .group(g) }
        return try body(&g.children)
    }

    /// Whether pixel tools may edit this layer right now.
    public var canPaint: Bool { isVisible && !locks.contains(.pixels) && kind == .pixels }
}

extension Layer {
    /// Converts this layer's raster, including vector caches and nested group children.
    package var contains16BitLayerMask: Bool {
        mask?.is16Bit == true || (children?.contains { $0.contains16BitLayerMask } ?? false)
    }

    package mutating func narrowLayerMasks() {
        mask?.narrowTo8Bit()
        withChildren { children in
            for i in children.indices { children[i].narrowLayerMasks() }
        }
    }

    package mutating func convertRasters(to format: PixelFormat) {
        if format == .rgba16u { mask?.promoteTo16Bit() }
        else if format.bitDepth != .sixteen { mask?.narrowTo8Bit() }
        if case .patternFill(let fill) = content { content = .patternFill(fill.converted(to: format)) }
        if let overlay = style?.patternOverlay { style?.patternOverlay?.fill = overlay.fill.converted(to: format) }
        withRaster { raster in
            if format != .rgba16u { raster.declaredExtent = nil }
            raster.surface = raster.surface.converted(to: format)
        }
        withChildren { children in
            for i in children.indices { children[i].convertRasters(to: format) }
        }
    }
}
