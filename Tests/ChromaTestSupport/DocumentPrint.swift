import ChromaCore
import Foundation

/// What a layer looks like, compared by value. Pixel hashes are position-independent, so moving a layer
/// changes `bounds` but not `pixels`.
struct LayerPrint: Equatable, CustomStringConvertible {
    var id: LayerID
    var name: String
    var kind: LayerKind
    var visible: Bool
    var opacity: Float
    var fillOpacity: Float
    var blend: String
    var locks: Int
    var clipping: Bool
    var bounds: IntRect?
    var pixels: Int
    var mask: Int?
    var content: String
    var children: [LayerID]
    var artboard: Artboard?

    var description: String { "\(name)[\(kind.rawValue)]" }

    /// Raster fingerprint: allocated bounds in document space, and a hash of the tiles' bytes relative to the
    /// raster's offset (moving a pixel layer only changes its offset, so the hash survives moves). Cached by
    /// tile versions (a version identifies a tile's contents).
    @MainActor private static var cache: [Int: (IntRect?, Int)] = [:]

    @MainActor static func rasterPrint(_ r: RasterContent) -> (IntRect?, Int) {
        let tiles = r.surface.tiles.sorted { ($0.key.y, $0.key.x) < ($1.key.y, $1.key.x) }
        var k = Hasher()
        k.combine(r.surface.format)
        for (c, t) in tiles { k.combine(c); k.combine(t.version) }
        let key = k.finalize()
        let bounds = r.surface.allocatedBounds?.offset(by: r.offset)
        if let hit = cache[key] { return (bounds, hit.1) }
        var h = Hasher()
        for (c, t) in tiles {
            h.combine(c)
            t.withUnsafeBytes { h.combine(bytes: $0) }
        }
        let result = (bounds, h.finalize())
        if cache.count > 50_000 { cache.removeAll() }
        cache[key] = result
        return result
    }

    /// Hash of the alpha channel over the layer's content (for transparency locks; slow in debug).
    static func alphaPrint(_ l: Layer?) -> Int {
        guard let r = l?.raster, let b = r.contentBounds() else { return 0 }
        let data = r.read(documentRect: b).data
        var alphas = [UInt16](repeating: 0, count: data.count / 4)
        data.withUnsafeBufferPointer { p in
            alphas.withUnsafeMutableBufferPointer { o in for i in 0..<o.count { o[i] = p[i &* 4 &+ 3].bitPattern } }
        }
        var h = Hasher()
        h.combine(b)
        alphas.withUnsafeBytes { h.combine(bytes: $0) }
        return h.finalize()
    }

    @MainActor init(_ l: Layer) {
        id = l.id; name = l.name; kind = l.kind; visible = l.isVisible; opacity = l.opacity
        fillOpacity = l.fillOpacity; blend = "\(l.blendMode)"; locks = l.locks.rawValue; clipping = l.isClippingMask
        if let r = l.raster {
            (bounds, pixels) = Self.rasterPrint(r)
        } else {
            bounds = nil; pixels = 0
        }
        if let m = l.mask {
            var h = Hasher()
            m.buffer.data.withUnsafeBytes { h.combine(bytes: $0) }; h.combine(m.origin.x); h.combine(m.origin.y); h.combine(m.defaultValue); h.combine(m.isEnabled)
            mask = h.finalize()
        } else {
            mask = nil
        }
        switch l.content {
        case .text(let t, _): content = "\(t)"
        case .shape(let s, _): content = "\(s)"
        case .adjustment(let a): content = "\(a)"
        case .solidColor(let c): content = "\(c)"
        default: content = ""
        }
        children = l.children?.map(\.id) ?? []
        artboard = l.artboard
    }
}

/// What a document looks like, compared by value.
struct DocPrint: Equatable {
    var size: IntSize
    var format: PixelFormat
    var layers: [LayerPrint]
    var active: LayerID?
    var selection: Int?
    /// Color samplers and slices.
    var annotations: Int
    var workPath: VectorPath?
    var paths: [VectorPath]
    var activePath: UUID?

    @MainActor init(_ d: Document) {
        size = d.size
        format = d.pixelFormat
        layers = d.allLayers.map(LayerPrint.init)
        active = d.activeLayerID
        selection = d.selection.map { s in
            var h = Hasher(); s.mask.data.withUnsafeBytes { h.combine(bytes: $0) }; h.combine(s.bounds?.x); h.combine(s.bounds?.width); return h.finalize()
        }
        workPath = d.workPath
        paths = d.paths
        activePath = d.activePathID
        var h = Hasher(); h.combine(d.colorSamplers); h.combine(d.slices); annotations = h.finalize()
    }

    /// Ignores layer and path focus, which can change independently of history.
    var ignoringActive: DocPrint { var p = self; p.active = nil; p.activePath = nil; return p }

    func layer(_ id: LayerID) -> LayerPrint? { layers.first { $0.id == id } }
    var ids: Set<LayerID> { Set(layers.map(\.id)) }

    /// A short description of how `other` differs (for violation messages).
    func diff(_ other: DocPrint) -> String {
        var parts: [String] = []
        if size != other.size { parts.append("size \(size)→\(other.size)") }
        if active != other.active { parts.append("active layer") }
        if selection != other.selection { parts.append("selection") }
        if annotations != other.annotations { parts.append("samplers or slices") }
        if workPath != other.workPath || paths != other.paths { parts.append("paths") }
        if activePath != other.activePath { parts.append("active path") }
        let mine = Dictionary(uniqueKeysWithValues: layers.map { ($0.id, $0) })
        let theirs = Dictionary(uniqueKeysWithValues: other.layers.map { ($0.id, $0) })
        for l in layers where theirs[l.id] == nil { parts.append("-\(l)") }
        for l in other.layers where mine[l.id] == nil { parts.append("+\(l)") }
        for l in layers { if let o = theirs[l.id], o != l { parts.append("~\(l)") } }
        return parts.isEmpty ? "same" : parts.joined(separator: " ")
    }
}
