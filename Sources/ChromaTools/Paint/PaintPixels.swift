import ChromaCore
import CoreGraphics
import simd

/// The destination and selection are captured once, before any live edits.
struct PaintDestination: Sendable {
    let id: LayerID
    let bounds: IntRect
    let selection: GrayBuffer?
    let selectionBounds: IntRect
    let original: PaintImage
    let exact16Gray: GrayWorkingSpace?
    let preserveTransparency: Bool
    let isMask: Bool
    let boundMask: UInt64?
    private let selectionRevision: UInt64?
    private let format: PixelFormat
    let initialRevision: Revision

    enum Revision: Equatable {
        case pixels(UInt64, IntPoint, PixelFormat)
        case mask(UInt64, IntPoint, UInt8)

        init?(_ layer: Layer?, isMask: Bool) {
            if isMask {
                guard let mask = layer?.mask else { return nil }
                self = .mask(mask.revision, mask.origin, mask.defaultValue)
            } else {
                guard layer?.kind == .pixels, let raster = layer?.raster else { return nil }
                self = .pixels(raster.surface.storageRevision, raster.offset, raster.surface.format)
            }
        }
    }

    static func paintBounds(in document: Document) -> IntRect {
        document.selection.map { ($0.bounds ?? .zero).intersection(document.bounds) } ?? document.bounds
    }

    static func unavailableReason(in document: Document, layer: Layer?, isMask: Bool, paintBounds: IntRect, allowsExact16: Bool = false) -> String? {
        if !allowsExact16, document.exact16BitEditingUnavailableReason != nil || (isMask && layer?.mask?.is16Bit == true) {
            return PixelFormat.exact16BitEditingUnavailableReason
        }
        guard let layer else { return "Select a layer first." }
        if !document.isEffectivelyVisible(layer.id) { return "The layer is hidden." }
        if layer.locks.contains(.pixels) { return "“\(layer.name)” is locked." }
        if isMask, let mask = layer.mask {
            return mask.canContainPaintArea(paintBounds) ? nil : "Move the layer mask closer to the canvas before painting."
        }
        return layer.kind == .pixels && layer.raster != nil
            ? nil : "“\(layer.name)” isn't a pixel layer. Select a pixel layer or a layer mask."
    }

    @MainActor
    init?(_ ctx: any ToolContext, input: CanvasGestureInput? = nil, selection overrideSelection: Selection? = nil,
          allowsExact16: Bool = false) {
        var document = ctx.document
        if let input { document.activeLayerID = input.layer; document.selection = input.selection }
        if let overrideSelection { document.selection = overrideSelection }
        let layer = document.activeLayer
        let paintBounds = Self.paintBounds(in: document)
        let isMask = (input?.target ?? ctx.paintTarget) == .mask && layer?.mask != nil
        if let reason = Self.unavailableReason(in: document, layer: layer, isMask: isMask, paintBounds: paintBounds,
                                             allowsExact16: allowsExact16) {
            ctx.showMessage(reason)
            return nil
        }
        guard let layer else { return nil }
        if isMask, let mask = layer.mask {
            original = .mask(mask)
        } else if let raster = layer.raster {
            original = .raster(raster)
        } else {
            return nil
        }
        guard let revision = Revision(layer, isMask: isMask) else { return nil }
        exact16Gray = !isMask && layer.raster?.surface.format == .rgba16u ? document.colorProfile.graySpace : nil
        initialRevision = revision
        id = layer.id
        bounds = document.bounds
        format = document.pixelFormat
        selection = document.selection?.mask
        selectionRevision = document.selection?.revision
        selectionBounds = paintBounds
        preserveTransparency = !isMask && layer.locks.contains(.transparency)
        boundMask = isMask && document.colorMode == .cmyk ? layer.mask?.identity : nil
        self.isMask = isMask
    }

    func revision(of layer: Layer?) -> Revision? { Revision(layer, isMask: isMask) }

    @MainActor
    func isCurrent(_ ctx: any ToolContext, revision: Revision) -> Bool {
        let document = ctx.document
        if let boundMask {
            guard let layer = document.layer(id), layer.mask?.identity == boundMask else { return false }
            return document.bounds == bounds && document.pixelFormat == format && !layer.locks.contains(.pixels)
                && self.revision(of: layer) == revision && document.isEffectivelyVisible(id)
        }
        guard document.activeLayerID == id,
              document.bounds == bounds, document.pixelFormat == format,
              document.selection?.revision == selectionRevision,
              let layer = document.activeLayer, !layer.locks.contains(.pixels),
              (ctx.paintTarget == .mask && layer.mask != nil) == isMask,
              (isMask || layer.locks.contains(.transparency) == preserveTransparency),
              self.revision(of: layer) == revision else { return false }
        return document.isEffectivelyVisible(id)
    }

    /// Discard only our uncommitted preview. Other edits can have changed the live
    /// document or recorded these pixels already.
    @MainActor
    func restorePreview(_ ctx: any ToolContext, revision: Revision, dirty: IntRect) {
        guard ctx.document.bounds == bounds, ctx.document.pixelFormat == format,
              self.revision(of: ctx.committedDocument.layer(id)) == initialRevision else { return }
        var restored = false
        ctx.document.updateLayer(id) { layer in
            guard self.revision(of: layer) == revision else { return }
            original.apply(to: &layer)
            restored = true
        }
        if restored { ctx.invalidate(dirty) }
    }
}

enum PaintImage: Sendable {
    case raster(RasterContent)
    case buffer(PixelBuffer)
    case mask(LayerMask)
    case working(RasterContent, original: RasterContent)
    case empty

    var usesExact16Storage: Bool {
        switch self {
        case .raster(let raster): raster.surface.format == .rgba16u
        case .mask(let mask): mask.is16Bit
        default: false
        }
    }

    var hasByteChannels: Bool {
        switch self {
        case .raster(let raster): raster.surface.format == .rgba8
        case .mask(let mask): !mask.is16Bit
        default: false
        }
    }

    /// Replace only the paint data. Mask flags belong to the live layer.
    func apply(to layer: inout Layer) {
        switch self {
        case .raster(let edited):
            layer.withPixels { $0 = edited }
        case .mask(let edited):
            guard var mask = layer.mask else { return }
            mask.buffer = edited.buffer
            mask.wordBuffer = edited.wordBuffer
            mask.origin = edited.origin
            mask.revision = edited.revision
            layer.mask = mask
        default:
            break
        }
    }

    @inline(__always)
    func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        switch self {
        case .raster(let raster):
            return raster.pixel(atDocument: IntPoint(x: x, y: y))
        case .working(let raster, let original):
            let p = IntPoint(x: x, y: y)
            let q = p - raster.offset
            let coord = TileCoord(x: floorDiv(q.x, Tile.size), y: floorDiv(q.y, Tile.size))
            return (raster.surface.tiles[coord] == nil ? original : raster).pixel(atDocument: p)
        case .buffer(let buffer):
            return buffer.pixel(x, y)
        case .mask(let mask):
            let gray = mask.coverage(atDocument: IntPoint(x: x, y: y))
            return SIMD4(gray, gray, gray, 1)
        case .empty:
            return .zero
        }
    }

    func read(_ rect: IntRect) -> PixelBuffer {
        switch self {
        case .raster(let raster):
            return raster.read(documentRect: rect)
        case .working(let raster, let original):
            var result = PixelBuffer(size: rect.size)
            let offset = raster.offset
            for coord in TiledSurface.tileCoords(covering: rect.offset(by: .zero - offset)) {
                let hit = TiledSurface.tileRect(coord).offset(by: offset).intersection(rect)
                let source = raster.surface.tiles[coord] == nil ? original : raster
                result.paste(source.read(documentRect: hit), at: hit.origin - rect.origin)
            }
            return result
        case .buffer(let buffer):
            return buffer.cropped(to: rect)
        case .mask:
            var result = PixelBuffer(size: rect.size)
            result.data.withUnsafeMutableBufferPointer { pixels in
                for y in rect.minY..<rect.maxY {
                    var index = (y - rect.y) * rect.width * 4
                    for x in rect.minX..<rect.maxX {
                        let sample = self.pixel(x, y)
                        writePaintPixel(sample, pixels, index)
                        index += 4
                    }
                }
            }
            return result
        case .empty:
            return PixelBuffer(size: rect.size)
        }
    }

    var offset: IntPoint {
        if case .raster(let raster) = self { return raster.offset }
        return .zero
    }
}

@inline(__always)
func readPaintPixel(_ pixels: UnsafeBufferPointer<Float16>, _ index: Int) -> SIMD4<Float> {
    SIMD4(Float(pixels[index]), Float(pixels[index + 1]), Float(pixels[index + 2]), Float(pixels[index + 3]))
}

@inline(__always)
func writePaintPixel(_ pixel: SIMD4<Float>, _ pixels: UnsafeMutableBufferPointer<Float16>, _ index: Int) {
    pixels[index] = Float16(pixel.x)
    pixels[index + 1] = Float16(pixel.y)
    pixels[index + 2] = Float16(pixel.z)
    pixels[index + 3] = Float16(pixel.w)
}

@inline(__always)
func grayPixel(_ value: UInt8) -> SIMD4<Float> {
    let gray = Float(value) / 255
    return SIMD4(gray, gray, gray, 1)
}

@inline(__always)
func grayPaint(_ pixel: SIMD4<Float>) -> SIMD4<Float> {
    let luma = 0.299 * pixel.x + 0.587 * pixel.y + 0.114 * pixel.z
    return SIMD4(luma, luma, luma, pixel.w)
}

@inline(__always)
func maskValue(_ pixel: SIMD4<Float>) -> UInt8 {
    UInt8(clamp(RGBA(premultiplied: pixel).luma, 0, 1) * 255 + 0.5)
}

@inline(__always)
func paintNoise(_ x: Int, _ y: Int) -> Float {
    var hash = UInt32(truncatingIfNeeded: x) &* 0x9E3779B9 ^ UInt32(truncatingIfNeeded: y) &* 0x85EBCA6B
    hash = (hash ^ (hash >> 16)) &* 0x7FEB352D
    hash = (hash ^ (hash >> 15)) &* 0x846CA68B
    return Float((hash ^ (hash >> 16)) & 0x00FFFFFF) / 16_777_216
}

@inline(__always)
func paintComposite(_ src: SIMD4<Float>, over dst: SIMD4<Float>, mode: BlendMode,
                    opacity: Float, preserveTransparency: Bool, noise: Float = 0) -> SIMD4<Float> {
    if preserveTransparency {
        guard dst.w > 0 else { return dst }
        var opaque = dst / dst.w
        opaque.w = 1
        let color = BlendMath.composite(src: src, dst: opaque, mode: mode, opacity: opacity, dissolveNoise: noise)
        return SIMD4(color.x * dst.w, color.y * dst.w, color.z * dst.w, dst.w)
    }
    return BlendMath.composite(src: src, dst: dst, mode: mode, opacity: opacity, dissolveNoise: noise)
}

/// Borrowed, immutable tile bytes. Uniform bases can skip per-pixel decoding.
struct PaintTileSource {
    let address: UnsafeRawPointer
    let format: PixelFormat
    let uniform: SIMD4<Float>?

    @inline(__always)
    func read(_ i: Int) -> SIMD4<Float> {
        uniform ?? Self.decode(address, at: i, format: format)
    }

    @inline(__always)
    static func decode(_ address: UnsafeRawPointer, at i: Int, format: PixelFormat) -> SIMD4<Float> {
        PixelConversion.read(address, at: i, format: format)
    }
}

/// Borrowed, writable tile bytes scoped to one paint edit.
struct PaintTile {
    let address: UnsafeMutableRawPointer
    let format: PixelFormat

    @inline(__always)
    func read(_ i: Int) -> SIMD4<Float> {
        PaintTileSource.decode(address, at: i, format: format)
    }

    @inline(__always)
    func write(_ pixel: SIMD4<Float>, at i: Int, dither: Float = 0) -> Bool {
        if format == .rgba8 {
            return writeRGBA8(PixelConversion.packRGBA8(pixel, dither: dither), at: i)
        }
        if format == .rgba32f {
            let dst = address + i * format.bytesPerPixel
            let value = unsafeBitCast(pixel, to: SIMD2<UInt64>.self)
            guard dst.load(as: SIMD2<UInt64>.self) != value else { return false }
            dst.storeBytes(of: value, as: SIMD2<UInt64>.self)
            return true
        }
        guard format == .rgba16f else { return false }
        let value = unsafeBitCast(simd_half(pixel), to: UInt64.self)
        let dst = address + i * 8
        guard dst.load(as: UInt64.self) != value else { return false }
        dst.storeBytes(of: value, as: UInt64.self)
        return true
    }

    @inline(__always)
    func writeRGBA8(_ value: UInt32, at i: Int) -> Bool {
        let dst = address + i * 4
        guard dst.load(as: UInt32.self) != value else { return false }
        dst.storeBytes(of: value, as: UInt32.self)
        return true
    }
}

extension Tile {
    @inline(__always)
    func withPaintSource<R>(_ body: (PaintTileSource) -> R) -> R {
        withExtendedLifetime(storage) {
            let address = UnsafeRawPointer(storage.baseAddress)
            let color = uniformPixelBits == nil ? nil : PaintTileSource.decode(address, at: 0, format: format)
            return body(PaintTileSource(address: address, format: format, uniform: color))
        }
    }
}

extension RasterContent {
    /// Edits only the affected pixels, keeping untouched bytes and tile ownership intact.
    @inline(__always)
    mutating func editPaintTile(_ coord: TileCoord, _ body: (PaintTile) -> Bool) -> Bool {
        let format = surface.format
        return surface.editTileBytes(at: coord) { body(PaintTile(address: $0, format: format)) }
    }
}

extension LayerMask {
    /// The mask is dense. Moving it far from the canvas can leave an enormous empty gap.
    func canContainPaintArea(_ area: IntRect) -> Bool {
        let existing = bounds.offset(by: origin)
        guard !area.isEmpty, !existing.contains(area) else { return true }
        let expanded = existing.union(area)
        let (bytes, overflow) = expanded.width.multipliedReportingOverflow(by: expanded.height)
        return !overflow && bytes <= 256 * 1024 * 1024 / (is16Bit ? 2 : 1)
    }

    /// A linked mask can be offset on the canvas. Preserve the implicit default pixels
    /// when the editable buffer grows to cover a newly painted area.
    mutating func containPaintArea(_ area: IntRect, canvas: IntRect) -> LayerMask? {
        let existing = bounds.offset(by: origin)
        guard !existing.contains(area) else { return nil }
        let before = self
        let expanded = existing.union(canvas)
        if let wordBuffer {
            var replacement = GrayMask16(size: expanded.size, value: UInt16(defaultValue) * 257)
            replacement.paste(wordBuffer, at: origin - expanded.origin)
            setWordBuffer(replacement)
        } else {
            var replacement = GrayBuffer(size: expanded.size, value: defaultValue)
            replacement.paste(buffer, at: origin - expanded.origin)
            buffer = replacement
        }
        origin = expanded.origin
        return before
    }
}
