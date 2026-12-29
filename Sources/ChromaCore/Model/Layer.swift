import CoreGraphics
import Foundation

public struct LayerID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let raw: UUID
    /// The first 32 bits also place the layer's Dissolve speckles and gradient dither. The top bit stays clear, so
    /// they fit the positive layer number of a PSD.
    public init() { self.init(patternSeed: UInt32.random(in: 1..<1 << 31)) }
    package init(patternSeed: UInt32) {
        var bytes = UUID().uuid
        (bytes.0, bytes.1, bytes.2, bytes.3) = withUnsafeBytes(of: patternSeed.bigEndian) { ($0[0], $0[1], $0[2], $0[3]) }
        raw = UUID(uuid: bytes)
    }
    package var patternSeed: UInt32 {
        let bytes = raw.uuid
        return UInt32(bytes.0) << 24 | UInt32(bytes.1) << 16 | UInt32(bytes.2) << 8 | UInt32(bytes.3)
    }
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

    package var preventsCoverageChange: Bool { contains(.pixels) || contains(.transparency) }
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
    private var bytes: GrayBuffer
    private var words: GrayMask16?
    private var planeRevision = Revision.next()
    private var placement: IntPoint
    // A live adjusted stroke forks only the tiles its dabs write. The committed
    // mask is dense, and a storage reader can materialize a live plane on demand.
    private var paintTiles: [TileCoord: [UInt16]] = [:]
    private var paintExtent: PaintExtent?

    private struct PaintExtent: Sendable {
        let stored: IntRect
        let expanded: IntRect
    }

    private var storedRect: IntRect {
        paintExtent?.stored ?? IntRect(origin: origin, size: words?.size ?? bytes.size)
    }

    /// The legacy byte plane. Word masks keep their samples in `wordBuffer`.
    public var buffer: GrayBuffer {
        get {
            guard words == nil, paintExtent != nil || !paintTiles.isEmpty else { return bytes }
            var result = bytes
            if let paintExtent {
                result = GrayBuffer(size: paintExtent.expanded.size, value: defaultValue)
                result.paste(bytes, at: paintExtent.stored.origin - origin)
            }
            forEachPaintSample(in: bounds.offset(by: origin), tiles: paintTiles.keys) {
                result.data[$0] = Self.byteCoverage($1)
            }
            return result
        }
        set {
            bytes = newValue
            paintTiles.removeAll()
            paintExtent = nil
            planeRevision = Revision.next()
        }
        _modify {
            if words == nil { settlePaintTiles() }
            defer { planeRevision = Revision.next() }
            yield &bytes
        }
    }

    package var wordBuffer: GrayMask16? {
        get {
            guard let words, paintExtent != nil || !paintTiles.isEmpty else { return words }
            var result = words
            if let paintExtent {
                result = GrayMask16(size: paintExtent.expanded.size, value: UInt16(defaultValue) * 257)
                result.paste(words, at: paintExtent.stored.origin - origin)
            }
            forEachPaintSample(in: bounds.offset(by: origin), tiles: paintTiles.keys) { result.data[$0] = $1 }
            return result
        }
        set {
            words = newValue
            paintTiles.removeAll()
            paintExtent = nil
            planeRevision = Revision.next()
        }
        _modify {
            if words != nil { settlePaintTiles() }
            defer { planeRevision = Revision.next() }
            yield &words
        }
    }
    public var origin: IntPoint {
        get { placement }
        set {
            guard newValue != placement else { return }
            settlePaintTiles()
            placement = newValue
            paintChanges.removeAll()
        }
    }
    public var defaultValue: UInt8
    public var isEnabled: Bool
    /// Moves with the layer when true.
    public var isLinked: Bool
    /// The PSD this mask came from stores the complement of its effective coverage. Export writes it back that way.
    package var psdInverted = false
    /// A PSD user mask repeats its boundary samples where it meets the canvas. This affects only the feather input.
    package var featherCanvas: IntSize? {
        didSet { if oldValue != featherCanvas { touch() } }
    }
    /// Controls effective coverage without changing the stored samples.
    public var adjustments = MaskAdjustments() {
        didSet {
            if oldValue != adjustments {
                revision = Revision.next()
                paintChanges.removeAll()
            }
        }
    }
    package var effectiveBounds: IntRect { adjustments.expanded(bounds.offset(by: origin)) }
    package var effectiveOutside: Double { adjustments.coverage(Double(defaultValue) / 255) }

    private var paintChanges: [PaintChange] = []
    private struct PaintChange: Sendable {
        let previous: UInt64
        let rect: IntRect
    }
    public var revision: UInt64

    public init(size: IntSize, fill: UInt8 = 255, origin: IntPoint = .zero) {
        bytes = GrayBuffer(size: size, value: fill)
        placement = origin
        defaultValue = fill
        isEnabled = true
        isLinked = true
        revision = Revision.next()
    }
    /// Dimensions of the stored coverage plane.
    public var size: IntSize { paintExtent?.expanded.size ?? words?.size ?? bytes.size }
    package var bounds: IntRect { IntRect(size: size) }
    package var is16Bit: Bool { words != nil }

    /// Eight-bit coverage of stored samples.
    public func value(atDocument p: IntPoint) -> UInt8 {
        if words == nil, paintTiles.isEmpty, paintExtent == nil {
            let local = p - origin
            return bytes.bounds.contains(local) ? bytes[local.x, local.y] : defaultValue
        }
        return UInt8((UInt32(code(atDocument: p)) + 128) / 257)
    }

    /// Full-range stored coverage. Byte samples expand by 257.
    public func code(atDocument p: IntPoint) -> UInt16 {
        let local = p - origin
        guard bounds.contains(local) else { return UInt16(defaultValue) * 257 }
        if !paintTiles.isEmpty {
            let coord = Self.paintCoord(at: p)
            if let tile = paintTiles[coord] {
                let start = TiledSurface.tileRect(coord).origin
                return tile[(p.y - start.y) * Tile.size + p.x - start.x]
            }
        }
        let stored = storedRect
        guard stored.contains(p) else { return UInt16(defaultValue) * 257 }
        let index = (p.y - stored.y) * stored.width + p.x - stored.x
        return words?.data[index] ?? UInt16(bytes.data[index]) * 257
    }

    /// Normalized coverage of the stored samples.
    public func coverage(atDocument p: IntPoint) -> Float {
        if words != nil { return Float(code(atDocument: p)) / 65535 }
        return Float(value(atDocument: p)) / 255
    }

    /// Reads a feather input crop, filling outside the placed storage with its default.
    func normalizedSamples(in input: IntRect) -> [Double] {
        let stored = storedRect
        let hit = input.intersection(stored)
        var values = [Double](repeating: Double(defaultValue) / 255, count: input.area)
        func copy<T: BinaryInteger>(_ source: [T], maximum: Double) {
            source.withUnsafeBufferPointer { src in
                values.withUnsafeMutableBufferPointer { dst in
                    for row in hit.minY..<hit.maxY {
                        let from = (row - stored.y) * stored.width + hit.x - stored.x
                        let to = (row - input.y) * input.width + hit.x - input.x
                        for x in 0..<hit.width { dst[to + x] = Double(src[from + x]) / maximum }
                    }
                }
            }
        }
        if let words { copy(words.data, maximum: 65535) }
        else { copy(bytes.data, maximum: 255) }
        if !paintTiles.isEmpty {
            let painted = input.intersection(bounds.offset(by: origin))
            for coord in TiledSurface.tileCoords(covering: painted) {
                guard let samples = paintTiles[coord] else { continue }
                let tile = TiledSurface.tileRect(coord)
                let rect = tile.intersection(painted)
                for row in rect.minY..<rect.maxY {
                    for column in rect.minX..<rect.maxX {
                        let code = samples[(row - tile.y) * Tile.size + column - tile.x]
                        values[(row - input.y) * input.width + column - input.x] = Double(code) / 65535
                    }
                }
            }
        }
        if let featherCanvas { extendEdges(of: featherCanvas, in: input, step: 1, values: &values) }
        return values
    }

    /// Box-average raw samples on the document-aligned feather grid. The dense plane's
    /// cells survive slider changes and live paint snapshots; only live tiles override them.
    func featherCells(in rect: IntRect, step: Int) -> [Double] {
        let outside = Double(defaultValue) / 255
        let stored = storedRect
        let footprint = IntRect(x: rect.x * step, y: rect.y * step, width: rect.width * step, height: rect.height * step)
        var values = [Double](repeating: outside, count: rect.area)
        func copy(_ block: IntRect, _ entry: FeatherCellBlock) {
            let hit = block.intersection(rect)
            for row in hit.minY..<hit.maxY {
                let from = (row - block.y) * block.width + hit.x - block.x
                let to = (row - rect.y) * rect.width + hit.x - rect.x
                for column in 0..<hit.width { values[to + column] = entry.samples[from + column] }
            }
        }
        if footprint.intersects(stored) {
            let side = 32
            let x0 = floorDiv(rect.minX, side), x1 = floorDiv(rect.maxX - 1, side)
            let y0 = floorDiv(rect.minY, side), y1 = floorDiv(rect.maxY - 1, side)
            for y in y0...y1 { for x in x0...x1 {
                let block = IntRect(x: x * side, y: y * side, width: side, height: side)
                let key = FeatherCellKey(revision: planeRevision, stored: stored.origin, outside: defaultValue,
                                         block: block.origin, step: step)
                let entry: FeatherCellBlock
                if let cached = Self.featherCellCache.object(forKey: key) {
                    entry = cached
                } else {
                    var cells = [Double](repeating: outside, count: block.area)
                    if let words { Self.reduce(words.data, maxCode: 65535, stored: stored, cells: block, step: step, outside: outside, into: &cells) }
                    else { Self.reduce(bytes.data, maxCode: 255, stored: stored, cells: block, step: step, outside: outside, into: &cells) }
                    entry = FeatherCellBlock(cells)
                    Self.featherCellCache.setObject(entry, forKey: key, cost: block.area * MemoryLayout<Double>.stride)
                }
                copy(block, entry)
            } }
        }
        if !paintTiles.isEmpty {
            let logical = bounds.offset(by: origin)
            let painted = footprint.intersection(logical)
            for coord in TiledSurface.tileCoords(covering: painted) {
                guard let tile = paintTiles[coord] else { continue }
                let storage = TiledSurface.tileRect(coord)
                let side = Tile.size / step
                let block = IntRect(x: storage.x / step, y: storage.y / step, width: side, height: side)
                let key = FeatherCellKey(revision: revision, stored: origin, outside: defaultValue,
                                         block: block.origin, step: step)
                let entry: FeatherCellBlock
                if let cached = Self.featherCellCache.object(forKey: key) {
                    entry = cached
                } else {
                    var cells = [Double](repeating: outside, count: block.area)
                    Self.reduce(tile, maxCode: 65535, stored: storage, cells: block, step: step,
                                outside: outside, overriding: storage.intersection(logical), into: &cells)
                    entry = FeatherCellBlock(cells)
                    Self.featherCellCache.setObject(entry, forKey: key, cost: block.area * MemoryLayout<Double>.stride)
                }
                copy(block, entry)
            }
        }
        if let featherCanvas { extendEdges(of: featherCanvas, in: rect, step: step, values: &values) }
        return values
    }

    private static func reduce<T: FixedWidthInteger & UnsignedInteger>(
        _ samples: [T], maxCode: Double, stored: IntRect, cells: IntRect, step: Int,
        outside: Double, overriding limit: IntRect? = nil, into values: inout [Double]
    ) {
        let footprint = IntRect(x: cells.x * step, y: cells.y * step, width: cells.width * step, height: cells.height * step)
        let hit = footprint.intersection(limit ?? stored)
        guard !hit.isEmpty else { return }
        let scale = 1 / (maxCode * Double(step * step))
        samples.withUnsafeBufferPointer { source in
            for y in floorDiv(hit.minY, step)...floorDiv(hit.maxY - 1, step) {
                let top = max(y * step, hit.minY), bottom = min((y + 1) * step, hit.maxY)
                for x in floorDiv(hit.minX, step)...floorDiv(hit.maxX - 1, step) {
                    let left = max(x * step, hit.minX), right = min((x + 1) * step, hit.maxX)
                    var sum: UInt32 = 0
                    for row in top..<bottom {
                        let start = (row - stored.y) * stored.width + left - stored.x
                        for column in 0..<(right - left) { sum += UInt32(source[start + column]) }
                    }
                    let count = (bottom - top) * (right - left)
                    values[(y - cells.y) * cells.width + x - cells.x] =
                        Double(sum) * scale + Double(step * step - count) * outside / Double(step * step)
                }
            }
        }
    }

    nonisolated(unsafe) private static let featherCellCache: NSCache<FeatherCellKey, FeatherCellBlock> = {
        let cache = NSCache<FeatherCellKey, FeatherCellBlock>()
        cache.totalCostLimit = 16 << 20
        return cache
    }()

    private static func paintCoord(at p: IntPoint) -> TileCoord {
        TileCoord(x: floorDiv(p.x, Tile.size), y: floorDiv(p.y, Tile.size))
    }

    mutating func expandPaintTiles(to rect: IntRect) {
        paintExtent = PaintExtent(stored: storedRect, expanded: rect)
        placement = rect.origin
    }

    package mutating func editPaintTile(_ coord: TileCoord, _ paint: (inout [UInt16]) -> Bool) -> Bool {
        let rect = TiledSurface.tileRect(coord)
        var samples = paintTiles.removeValue(forKey: coord)
        if samples == nil {
            var initial = [UInt16](repeating: UInt16(defaultValue) * 257, count: Tile.size * Tile.size)
            let stored = storedRect
            let hit = rect.intersection(stored)
            for y in hit.minY..<hit.maxY {
                for x in hit.minX..<hit.maxX {
                    let index = (y - stored.y) * stored.width + x - stored.x
                    initial[(y - rect.y) * Tile.size + x - rect.x] = words?.data[index] ?? UInt16(bytes.data[index]) * 257
                }
            }
            let changed = paint(&initial)
            if changed { paintTiles[coord] = initial }
            return changed
        }
        guard var tile = samples else { return false }
        samples = nil
        let changed = paint(&tile)
        paintTiles[coord] = tile
        return changed
    }

    package mutating func settlePaintTiles() {
        guard paintExtent != nil || !paintTiles.isEmpty else { return }
        if is16Bit { words = wordBuffer }
        else { bytes = buffer }
        paintTiles.removeAll()
        paintExtent = nil
        planeRevision = Revision.next()
    }

    /// A dense plane can upload from its original stride. A live paint snapshot only
    /// materializes the requested crop and the intersecting paint tiles.
    package func bytePlane(for crop: IntRect) -> (buffer: GrayBuffer, rect: IntRect) {
        guard paintExtent != nil || !paintTiles.isEmpty else { return (bytes, crop) }
        let output = crop.offset(by: origin)
        var result = bytes.cropped(to: output.offset(by: .zero - storedRect.origin), outside: defaultValue)
        forEachPaintSample(in: output, tiles: TiledSurface.tileCoords(covering: output)) {
            result.data[$0] = Self.byteCoverage($1)
        }
        return (result, IntRect(size: crop.size))
    }

    package func wordPlane(for crop: IntRect) -> (buffer: GrayMask16, rect: IntRect)? {
        guard let words else { return nil }
        guard paintExtent != nil || !paintTiles.isEmpty else { return (words, crop) }
        let output = crop.offset(by: origin)
        var result = words.cropped(to: output.offset(by: .zero - storedRect.origin), outside: UInt16(defaultValue) * 257)
        forEachPaintSample(in: output, tiles: TiledSurface.tileCoords(covering: output)) { result.data[$0] = $1 }
        return (result, IntRect(size: crop.size))
    }

    private static func byteCoverage(_ code: UInt16) -> UInt8 { UInt8((UInt32(code) + 128) / 257) }

    private func forEachPaintSample(in output: IntRect, tiles: some Sequence<TileCoord>, _ apply: (Int, UInt16) -> Void) {
        let covered = bounds.offset(by: origin).intersection(output)
        for coord in tiles {
            guard let samples = paintTiles[coord] else { continue }
            let tile = TiledSurface.tileRect(coord)
            let rect = tile.intersection(covered)
            for y in rect.minY..<rect.maxY {
                for x in rect.minX..<rect.maxX {
                    apply((y - output.y) * output.width + x - output.x, samples[(y - tile.y) * Tile.size + x - tile.x])
                }
            }
        }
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

    /// Publish the worker's coverage snapshot and its damage history. The live layer owns
    /// the mask's identity, outside value, and settings.
    package mutating func replacePaintCoverage(with edited: LayerMask) {
        guard identity == edited.identity, defaultValue == edited.defaultValue, adjustments == edited.adjustments else {
            buffer = edited.buffer
            wordBuffer = edited.wordBuffer
            origin = edited.origin
            revision = edited.revision
            paintChanges.removeAll()
            return
        }
        bytes = edited.bytes
        words = edited.words
        planeRevision = edited.planeRevision
        placement = edited.placement
        paintTiles = edited.paintTiles
        paintExtent = edited.paintExtent
        revision = edited.revision
        paintChanges = edited.paintChanges
    }

    /// Call after editing coverage so GPU caches refresh.
    public mutating func touch() {
        revision = Revision.next()
        paintChanges.removeAll()
    }

    /// Record bounded damage in document space for compositors following a live stroke.
    package mutating func touch(paintRect: IntRect) {
        if paintChanges.count == 32 { paintChanges.removeFirst() }
        paintChanges.append(PaintChange(previous: revision, rect: paintRect))
        revision = Revision.next()
    }

    package var hasPaintDamage: Bool { !paintChanges.isEmpty }

    /// A dab changes only the samples within its effective reach, even though it revises the mask.
    package func coverageRevision(in rect: IntRect) -> UInt64 {
        var result = revision
        for change in paintChanges.reversed() {
            if adjustments.expanded(change.rect).intersects(rect) { break }
            result = change.previous
        }
        return result
    }

    package func paintDamage(since previous: UInt64) -> IntRect? {
        guard let first = paintChanges.firstIndex(where: { $0.previous == previous }) else { return nil }
        let dirty = paintChanges[first...].reduce(IntRect.zero) { $0.union($1.rect) }
        return adjustments.expanded(dirty)
    }
}

private final class FeatherCellBlock: NSObject {
    let samples: [Double]
    init(_ samples: [Double]) { self.samples = samples }
}

private final class FeatherCellKey: NSObject {
    private struct Fields: Hashable {
        let revision: UInt64
        let stored: IntPoint
        let outside: UInt8
        let block: IntPoint
        let step: Int
    }

    private let fields: Fields
    init(revision: UInt64, stored: IntPoint, outside: UInt8, block: IntPoint, step: Int) {
        fields = Fields(revision: revision, stored: stored, outside: outside, block: block, step: step)
    }
    override var hash: Int { fields.hashValue }
    override func isEqual(_ object: Any?) -> Bool { (object as? Self)?.fields == fields }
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

/// How a clipping stack shows its colors to an adjustment that is measured.
package enum MeasuredStack: Sendable {
    /// Opaque, faded only by the coverage of the base's content.
    case withCoverage
    /// As the next clipped layer finds them, with the opacity they have where the backdrop lets something through.
    case atFullCoverage
}

public struct GroupContent: Sendable {
    /// Bottom-to-top, like `Document.layers`.
    public var children: [Layer]
    public var isExpanded: Bool
    public var artboard: Artboard?
    /// Composites to the pixels of the group alone, which still blend with what is below. Only a document made to be
    /// measured has it (`Document.inputOfAdjustment`); files don't store it.
    package var showsOnlyItself = false
    /// Composites over the stack below, `MeasuredStack.atFullCoverage`, where knockouts do nothing, as a clipped layer does. It
    /// stays out of the stack itself, which would give it the coverage of its base. Set for measuring only, like `showsOnlyItself`.
    package var isMeasuredClipped = false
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

/// How far a layer cuts through what lies below it, before it is drawn with its Fill.
public enum LayerKnockout: String, Codable, Sendable {
    case none
    /// To whatever is below the group that holds the layer. Outside a group it reaches as far as `deep`.
    case shallow
    /// To the Background layer, or to transparency without one. A group that isn't Pass Through stops it at the group's bottom.
    case deep
}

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
    /// Has no effect on clipped layers, adjustments, artboards and layers with visible effects.
    public var knockout = LayerKnockout.none
    /// When off, masks alone shape effects and independently blended clips. Content still keeps its own alpha.
    public var transparencyShapesLayer = true
    /// Applies the blend mode and Fill to the layers clipped to this one as well, as part of its content. Otherwise they blend
    /// with this layer as it looks on its backdrop.
    public var blendsClippedLayersAsGroup = true
    /// Applies the blend mode and Fill to the overlays, Satin and Inner Glow as well, as part of the content.
    public var blendsInteriorEffectsAsGroup = false
    /// Replaces the composite with the colors that this base and the layers clipped to it have on the backdrop, where the base has
    /// content. Only a document made to be measured has it (`Document.inputOfAdjustment`). It takes effect without clipped layers
    /// too. Files don't store it.
    package var measuredStack: MeasuredStack?
    public var locks: LayerLocks {
        didSet { if locks != .all { psdLockAll = nil } }
    }
    /// A PSD Lock All record can include individual protections in addition to its high bit.
    package var psdLockAll: UInt32?
    /// Imported transform pivot in document pixels, also the origin of linked PSD pattern phases.
    package var psdReferencePoint: SIMD2<Double>?
    public var mask: LayerMask?
    /// A document-space path that clips this layer independently of its pixel mask.
    public var vectorMask: VectorMask?
    /// Shape coverage kept for layer effects on a cached PSD shape whose pixels already carry this outline
    /// multiplied by fill transparency. Never applied to unstyled pixels so antialiased edges aren't clipped twice.
    package var effectShapeMask: VectorMask?
    /// Applies the pixel mask to the finished appearance instead of shaping the effects with it.
    public var layerMaskHidesEffects = false
    /// Applies the vector mask to the finished appearance instead of shaping the effects with it.
    public var vectorMaskHidesEffects = false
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

    /// Whether Fill changes how the content meets the backdrop, so that the same amount of Opacity looks different.
    package var fillIsNotOpacity: Bool {
        fillOpacity < 1 && (kind == .adjustment || style?.drawsEffects != true)
            && (blendMode.fillNeutral != nil || (blendMode == .passThrough && isGroup && artboard == nil))
    }

    /// The active cached-shape outline that shapes effects, only when no real vector mask exists
    /// and vector masks are allowed to shape effects.
    package var activeEffectShapeMask: VectorMask? {
        guard vectorMask == nil, !vectorMaskHidesEffects, let mask = effectShapeMask, mask.affectsCoverage else { return nil }
        return mask
    }

    /// Whether masks (and the canvas) alone define the shape for layer effects, leaving the layer's own
    /// transparency on the paint only. True when Transparency Shapes Layer is off, on a cached PSD shape
    /// carrying `effectShapeMask`, or on a current-drawing Gradient Fill with transparent stops.
    package var masksShapeEffects: Bool {
        if !transparencyShapesLayer || activeEffectShapeMask != nil { return true }
        if style?.usesCoverageDrawing == true, case .gradientFill(let fill) = content,
           fill.gradient.stops.contains(where: { $0.color.a < 1 }) { return true }
        return false
    }

    /// Whether the effects blend with the layer as it looks on its backdrop. The renderers otherwise put them on the content alone
    /// and blend the whole appearance with the layer's mode. That gives the same picture in Normal, unless reduced Fill lets
    /// the backdrop into what an effect blends with. Dissolve and documents with earlier drawing do it that way too, except
    /// where one of the two group settings matters. `hasClips` says that a layer clipped to this one is drawn.
    package func drawsEffectsOnComposite(hasClips: Bool = false) -> Bool {
        guard kind != .adjustment, let style, style.drawsEffects else { return false }
        if masksShapeEffects || (hasClips && separatesClippedLayers) { return true }
        if groupsInteriorEffects && (changesWithBackdrop || fillOpacity < 1) { return true }
        return style.usesCoverageDrawing == true && (changesWithBackdrop
            || (blendMode != .dissolve && (style.scalesEffectOpacity || (fillOpacity < 1 && style.blendsInside))))
    }

    /// Whether clipped layers look different for blending with this layer on its backdrop, instead of being part of its content.
    package var separatesClippedLayers: Bool {
        !blendsClippedLayersAsGroup && kind != .adjustment
            && (!transparencyShapesLayer || changesWithBackdrop || fillOpacity < 1 || groupsInteriorEffects)
    }

    /// Whether the blend mode and Fill apply to an effect together with the content.
    package var groupsInteriorEffects: Bool { blendsInteriorEffectsAsGroup && style?.drawsInteriorEffects == true }

    /// Whether the content's color depends on the backdrop at full opacity and Fill.
    private var changesWithBackdrop: Bool { blendMode != .normal && blendMode != .passThrough && blendMode != .dissolve }

    /// Moves Fill into Opacity where it isn't opacity, for a file that was drawn as if it were.
    package mutating func moveFillIntoOpacity() {
        guard fillIsNotOpacity else { return }
        opacity *= fillOpacity
        fillOpacity = 1
    }

    /// Keeps the earlier formula where the look of an adjustment depends on it.
    package mutating func keepEarlierFormula() {
        guard case .adjustment(var adjustment) = content, adjustment.dependsOnFormula else { return }
        adjustment.usesEarlierFormula = true
        content = .adjustment(adjustment)
    }

    /// Keeps the look of a file that was drawn with Fill as opacity and the earlier formulas.
    package mutating func keepEarlierLook() {
        keepEarlierFormula()
        moveFillIntoOpacity()
    }

    /// The knockout the renderers apply. A clipped layer keeps it for when it is released.
    package var activeKnockout: LayerKnockout {
        knockout == .none || kind == .adjustment || artboard != nil || style?.drawsEffects == true ? .none : knockout
    }

    /// Whether the bottom layer of a document is its Background: pixels locked in position, as File ▸ New and imports make it.
    package var isBackgroundLayer: Bool { kind == .pixels && locks.contains(.position) }

    /// Whether a visible knockout reaches the Background below `layers`, a document's own layers.
    package static func revealsBackground(_ layers: [Layer], nested: Bool = false) -> Bool {
        layers.contains { layer in
            guard layer.isVisible else { return false }
            let knockout = layer.activeKnockout
            if knockout == .deep || (knockout == .shallow && !nested) { return true }
            guard layer.passesThrough(), layer.fillOpacity >= 1, let children = layer.children else { return false }
            return revealsBackground(children, nested: true)
        }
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
    package var showsOnlyItself: Bool { if case .group(let group) = content { group.showsOnlyItself } else { false } }
    package var isMeasuredClipped: Bool { if case .group(let group) = content { group.isMeasuredClipped } else { false } }
    /// Whether the content of a group is composited with what is below the group, and not apart from it. Both renderers and
    /// `Document.inputOfAdjustment` decide by this. Fill below 100% lets only part of what is below in, but isolates nothing.
    /// - Parameters:
    ///   - hasClips: A visible layer is clipped to the group, however little of it shows.
    ///   - ignoringKnockout: The group is in a clipping stack, where a knockout does nothing.
    package func passesThrough(hasClips: Bool = false, ignoringKnockout: Bool = false) -> Bool {
        blendMode == .passThrough && isGroup && artboard == nil && style?.drawsEffects != true && !hasClips
            && (ignoringKnockout || activeKnockout == .none)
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

    /// Visit a subtree in place without keeping a Layer on the worker stack per group.
    /// A throwing conversion still restores the children to their parents.
    package mutating func editTree(_ edit: (inout Layer) throws -> Void) rethrows {
        try edit(&self)
        try withChildren { roots in
            var parents: [(siblings: [Layer], index: Int)] = []
            var index = 0
            func ascend(_ siblings: inout [Layer]) {
                var parent = parents.removeLast()
                parent.siblings[parent.index].withChildren { swap(&$0, &siblings) }
                siblings = parent.siblings
                index = parent.index + 1
            }
            defer { while !parents.isEmpty { ascend(&roots) } }
            while true {
                if index == roots.count {
                    guard !parents.isEmpty else { break }
                    ascend(&roots)
                    continue
                }
                try edit(&roots[index])
                var children: [Layer] = []
                roots[index].withChildren { swap(&$0, &children) }
                if children.isEmpty { index += 1; continue }
                parents.append((roots, index))
                roots = children
                index = 0
            }
        }
    }

    package mutating func narrowLayerMasks() {
        editTree { $0.mask?.narrowTo8Bit() }
    }

    package mutating func convertRasters(to format: PixelFormat) {
        editTree { $0.convertRaster(to: format) }
    }

    private mutating func convertRaster(to format: PixelFormat) {
        if format == .rgba16u { mask?.promoteTo16Bit() }
        else if format == .rgba8 { mask?.narrowTo8Bit() }
        if case .patternFill(let fill) = content { content = .patternFill(fill.converted(to: format)) }
        if let overlay = style?.patternOverlay { style?.patternOverlay?.fill = overlay.fill.converted(to: format) }
        withRaster { raster in
            if format != .rgba16u { raster.declaredExtent = nil }
            raster.surface = raster.surface.converted(to: format)
        }
    }
}
