import CoreGraphics
import Foundation

public struct Guide: Codable, Sendable, Hashable, Identifiable {
    public enum Orientation: String, Codable, Sendable { case horizontal, vertical }
    public var id = UUID()
    public var orientation: Orientation
    /// Document pixel position (y for horizontal, x for vertical).
    public var position: Double
    public init(orientation: Orientation, position: Double) { self.orientation = orientation; self.position = position }
}

/// The complete, value-typed state of an image. Copies are cheap (pixels are copy-on-write tiles),
/// which is what makes history snapshots and live previews simple.
public struct Document: Sendable {
    public var size: IntSize
    /// Pixels per inch for Image Size and export. Changing the shared value sets both print axes.
    public var resolution: Double {
        didSet { if resolution != oldValue { printResolution = nil } }
    }
    /// Separate print densities and display units, when a file specifies more than a single ppi.
    package var printResolution: PrintResolution?
    /// Descriptive metadata imported with the photo and shared by document snapshots.
    public var photoMetadata: PhotoMetadata?
    public var colorProfile: WorkingColorProfile
    /// Original ICC characterization for process inks. RGB documents have no process profile.
    public var cmykProfile: CMYKProfile?
    /// A document separated from exact additive samples returns to straight integer storage.
    package var prefersExactInkProof = false
    public var foregroundInk: CMYKSample?
    public var backgroundInk: CMYKSample?
    /// Bottom-to-top composite order. The Layers panel shows this reversed.
    public var layers: [Layer]
    public var selection: Selection?
    /// The layer tools act on.
    public var activeLayerID: LayerID? {
        didSet { if activeLayerID != oldValue { choosesVectorMask = false } }
    }
    /// Multi-selection in the Layers panel (always contains `activeLayerID` when set).
    public var selectedLayerIDs: Set<LayerID>
    public var guides: [Guide]
    /// Color Sampler points (at most `ColorSampler.limit`), numbered by their order here.
    public var colorSamplers: [ColorSampler] = []
    /// User slices in stacking order (`Annotations.swift`).
    public var slices: [Slice] = []
    /// The unsaved Work Path the Pen tools draw into (`VectorPath.swift`), nil when there is none.
    public var workPath: VectorPath?
    /// Saved paths in Paths panel order.
    public var paths: [VectorPath] = []
    /// The path shown on the canvas and targeted by the path tools: `workPath`'s or a saved path's ID, or nil.
    /// `isVectorMaskActive` is the other choice.
    public var activePathID: UUID? {
        didSet { if activePathID != nil { choosesVectorMask = false } }
    }
    /// Whether the active layer's vector mask was chosen in place of a document path. It outlives the mask, so that
    /// bringing the mask back by Undo shows it again, and ends with a new mask, another layer or a document path.
    var choosesVectorMask = false {
        didSet { if choosesVectorMask { activePathID = nil } }
    }
    /// Light direction shared by effects with `useGlobalLight` (Layer ▸ Layer Style ▸ Global Light).
    public var globalLight: GlobalLight
    /// Image ▸ Mode bit depth. New pixel rasters in this document should use it (`makeRaster`,
    /// `Layer.pixels(..., format: doc.pixelFormat)`). Rasters of another format still render correctly.
    public var pixelFormat: PixelFormat
    /// Image ▸ Mode color mode (contract: `ColorMode.swift`). RGB, Grayscale, Bitmap and Lab keep working
    /// pixels in RGBA tiles, and the mode decides which colors are allowed and how the file is written.
    /// CMYK layers hold native inks (`LayerContent.inks`).
    public var colorMode: ColorMode = .rgb {
        didSet {
            if colorMode != .grayscale, colorProfile.graySpace != nil { colorProfile = colorProfile.rgbRepresentation }
        }
    }
    /// Image ▸ Mode channel depth. `pixelFormat` is the storage that backs it.
    public var bitDepth: BitDepth = .eight
    /// View ▸ Pixel Aspect Ratio (display-only stretch for video work; pixels stay as they are).
    public var pixelAspectRatio: PixelAspectRatio = .square

    public init(size: IntSize, resolution: Double = 72, colorProfile: ColorProfile = .sRGB,
                pixelFormat: PixelFormat = .rgba8, layers: [Layer] = [], background: RGBA? = .white) {
        self.init(size: size, resolution: resolution, workingProfile: .system(colorProfile),
                  pixelFormat: pixelFormat, layers: layers, background: background)
    }

    /// Initializes an RGB document with its exact working profile.
    public init(size: IntSize, resolution: Double = 72, workingProfile: WorkingColorProfile,
                pixelFormat: PixelFormat = .rgba8, layers: [Layer] = [], background: RGBA? = .white) {
        self.pixelFormat = pixelFormat
        self.bitDepth = pixelFormat.bitDepth
        self.size = size
        self.resolution = resolution
        self.colorProfile = workingProfile
        self.layers = layers
        self.selection = nil
        self.guides = []
        self.globalLight = GlobalLight()
        if layers.isEmpty {
            var bg = Layer.pixels(background == nil ? "Layer 1" : "Background", format: pixelFormat)
            if let background {
                // Preserve the entered color at the native storage precision.
                bg.withPixels { raster in
                    raster.surface.fill(premultiplied: background.premultiplied, in: IntRect(size: size))
                }
            }
            if background != nil { bg.locks = [.position] }
            self.layers = [bg]
        }
        self.activeLayerID = self.layers.last?.id
        self.selectedLayerIDs = Set(self.activeLayerID.map { [$0] } ?? [])
    }

    public var bounds: IntRect { IntRect(size: size) }
    public var colorSpace: CGColorSpace { colorProfile.rgbRepresentation.cgColorSpace }

    /// The presentation conversion applies to the encoded RGBA composite after blending.
    package var convertsCompositeForDisplay: Bool { colorMode != .cmyk && !colorProfile.usesTaggedPresentation }

    /// Color space of pixels returned by the display compositor.
    public var presentationColorSpace: CGColorSpace {
        colorMode == .cmyk || convertsCompositeForDisplay ? CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)! : colorSpace
    }

    // MARK: Tree queries

    /// Index path from the root (`[3]` = top-level index 3; `[3, 0]` = first child of that group).
    public func indexPath(of id: LayerID) -> [Int]? { Self.find(id, in: layers) }

    private static func find(_ id: LayerID, in list: [Layer]) -> [Int]? {
        var parents: [(siblings: [Layer], index: Int)] = []
        var siblings = list
        var index = 0
        while true {
            if index == siblings.count {
                guard let parent = parents.popLast() else { return nil }
                siblings = parent.siblings
                index = parent.index + 1
            } else if siblings[index].id == id {
                return parents.map(\.index) + [index]
            } else if let children = siblings[index].children, !children.isEmpty {
                parents.append((siblings, index))
                siblings = children
                index = 0
            } else {
                index += 1
            }
        }
    }

    public func layer(_ id: LayerID) -> Layer? {
        guard let path = indexPath(of: id) else { return nil }
        return layer(at: path)
    }
    public func layer(at path: [Int]) -> Layer? {
        var list = layers
        for (n, i) in path.enumerated() {
            guard list.indices.contains(i) else { return nil }
            if n == path.count - 1 { return list[i] }
            guard let kids = list[i].children else { return nil }
            list = kids
        }
        return nil
    }

    public var activeLayer: Layer? { activeLayerID.flatMap { layer($0) } }

    /// Whether a raster or editable vector cache uses exact 16-bit storage.
    public var containsExact16BitRasters: Bool { layerTree.contains { $0.layer.raster?.surface.format == .rgba16u } }

    /// Reason to disable destructive operations whose working representation loses exact samples.
    public var exact16BitEditingUnavailableReason: String? {
        let exact = pixelFormat == .rgba16u || containsExact16BitRasters
            || (colorMode != .cmyk && bitDepth != .thirtyTwo && layerTree.contains { $0.layer.mask?.is16Bit == true })
        return exact ? PixelFormat.exact16BitEditingUnavailableReason : nil
    }

    /// Why the layers of a document that edits exact 16-bit pixels can't be composited without losing samples.
    package var exactCompositeReason: String? {
        exact16BitEditingUnavailableReason == nil ? nil : Self.exactCompositeReason(mode: colorMode, depth: bitDepth)
    }

    package static func exactCompositeReason(mode: ColorMode, depth: BitDepth) -> String? {
        guard depth == .sixteen, mode == .rgb || mode == .grayscale || mode == .lab else {
            return "This needs a 16-bit RGB, Grayscale or Lab document."
        }
        return nil
    }

    /// Parent group id, or nil for top-level layers.
    public func parentID(of id: LayerID) -> LayerID? {
        guard let path = indexPath(of: id), path.count > 1 else { return nil }
        return layer(at: Array(path.dropLast()))?.id
    }

    /// Siblings list containing `id` (bottom-to-top) and its index there.
    public func siblings(of id: LayerID) -> (layers: [Layer], index: Int)? {
        guard let path = indexPath(of: id) else { return nil }
        if path.count == 1 { return (layers, path[0]) }
        guard let kids = layer(at: Array(path.dropLast()))?.children else { return nil }
        return (kids, path.last!)
    }

    /// Iterate without using a worker's call stack for deeply nested documents.
    package struct LayerTraversal: Sequence, IteratorProtocol {
        fileprivate var siblings: ArraySlice<Layer>
        private var parents: [ArraySlice<Layer>] = []

        fileprivate init(_ layers: [Layer]) { siblings = layers[...] }

        package mutating func next() -> (layer: Layer, depth: Int)? {
            while siblings.isEmpty {
                guard let next = parents.popLast() else { return nil }
                siblings = next
            }
            let layer = siblings.removeFirst()
            let depth = parents.count
            if let children = layer.children, !children.isEmpty {
                parents.append(siblings)
                siblings = children[...]
            }
            return (layer, depth)
        }
    }

    package var layerTree: LayerTraversal { LayerTraversal(layers) }

    /// Depth-first, bottom-to-top list of every layer (groups appear before their children).
    public var allLayers: [Layer] { layerTree.map(\.layer) }

    /// Visible after accounting for hidden parent groups.
    public func isEffectivelyVisible(_ id: LayerID) -> Bool {
        guard let path = indexPath(of: id) else { return false }
        for n in 1...path.count {
            if layer(at: Array(path.prefix(n)))?.isVisible == false { return false }
        }
        return true
    }

    // MARK: Tree mutation

    /// Mutates a layer in place (no tile copies). Returns false if `id` isn't found.
    @discardableResult
    public mutating func updateLayer(_ id: LayerID, _ body: (inout Layer) throws -> Void) rethrows -> Bool {
        guard let path = indexPath(of: id) else { return false }
        try Self.update(&layers, path: path[...], body)
        return true
    }

    private static func update(_ list: inout [Layer], path: ArraySlice<Int>, _ body: (inout Layer) throws -> Void) rethrows {
        let i = path.first!
        if path.count == 1 { try body(&list[i]); return }
        if path.count <= 8 {
            try list[i].withChildren { kids in try update(&kids, path: path.dropFirst(), body) }
            return
        }
        // Move sibling arrays out and back, retaining unique storage even on a throwing edit.
        var parents: [[Layer]] = []
        for index in path.dropLast() {
            var children: [Layer] = []
            list[index].withChildren { swap(&$0, &children) }
            parents.append(list)
            list = children
        }
        defer {
            for index in path.dropLast().reversed() {
                var parent = parents.removeLast()
                parent[index].withChildren { swap(&$0, &list) }
                list = parent
            }
        }
        try body(&list[path.last!])
    }

    /// Mutates the sibling array that contains the given index path's last element.
    private mutating func withSiblings(parentPath: ArraySlice<Int>, _ body: (inout [Layer]) -> Void) {
        if parentPath.isEmpty { body(&layers); return }
        Self.update(&layers, path: parentPath) { parent in parent.withChildren { body(&$0) } }
    }

    /// Places new content inside an active artboard, or above the active layer elsewhere.
    public mutating func insertNewContent(_ layer: Layer, above sibling: LayerID?) {
        if let sibling, self.layer(sibling)?.artboard != nil {
            insert(layer, intoGroup: sibling)
        } else {
            insert(layer, above: sibling)
        }
    }

    /// Inserts directly above `sibling` (same parent), or at the top of the root when nil.
    public mutating func insert(_ layer: Layer, above sibling: LayerID?) {
        if let s = sibling, let path = indexPath(of: s) {
            withSiblings(parentPath: path.dropLast()) { $0.insert(layer, at: path.last! + 1) }
        } else {
            layers.append(layer)
        }
    }
    /// Inserts directly below `sibling` (same parent).
    public mutating func insert(_ layer: Layer, below sibling: LayerID) {
        guard let path = indexPath(of: sibling) else { layers.insert(layer, at: 0); return }
        withSiblings(parentPath: path.dropLast()) { $0.insert(layer, at: path.last!) }
    }
    /// Inserts as the top child of a group.
    public mutating func insert(_ layer: Layer, intoGroup group: LayerID) {
        updateLayer(group) { $0.withChildren { $0.append(layer) } }
    }

    /// Removes and returns a layer and its subtree, clearing focus on removed layers.
    @discardableResult
    public mutating func removeLayer(_ id: LayerID) -> Layer? {
        guard let path = indexPath(of: id) else { return nil }
        var removed: Layer?
        withSiblings(parentPath: path.dropLast()) { removed = $0.remove(at: path.last!) }
        selectedLayerIDs = selectedLayerIDs.filter { layer($0) != nil }
        if let activeLayerID, layer(activeLayerID) == nil { self.activeLayerID = nil }
        return removed
    }

    /// The layer to make active once `id` is gone: the one below it, else the one above, else its group.
    package func neighbor(of id: LayerID, removing ids: Set<LayerID>) -> LayerID? {
        guard let sib = siblings(of: id) else { return nil }
        let stays = { (layer: Layer) in !ids.contains(layer.id) }
        return (sib.layers[..<sib.index].last(where: stays) ?? sib.layers[(sib.index + 1)...].first(where: stays))?.id
            ?? parentID(of: id)
    }

    /// Why these layers can't all be deleted (nil: they can).
    package func lastLayerDeletionReason(removing ids: Set<LayerID>) -> String? {
        // A descendant can disappear with its parent, but it can never remove a root.
        guard layers.count <= ids.count, layers.allSatisfy({ ids.contains($0.id) }) else { return nil }
        return "A document needs at least one layer."
    }

    /// The format a text or shape layer's pixels are drawn in.
    package func vectorRasterFormat(_ id: LayerID) -> PixelFormat {
        if let format = layer(id)?.raster?.surface.format, format == .rgba16u || pixelFormat == .rgba16u { return format }
        return pixelFormat
    }

    /// Moves a layer up (+1) or down (−1) among its siblings. Returns false at the ends.
    @discardableResult
    public mutating func moveLayer(_ id: LayerID, by delta: Int) -> Bool {
        guard let path = indexPath(of: id) else { return false }
        var ok = false
        withSiblings(parentPath: path.dropLast()) { list in
            let i = path.last!, j = i + delta
            guard list.indices.contains(j) else { return }
            list.swapAt(i, j); ok = true
        }
        return ok
    }

    public mutating func setActiveLayer(_ id: LayerID?) {
        activeLayerID = id
        selectedLayerIDs = Set(id.map { [$0] } ?? [])
    }

    /// Selection coverage at a document pixel; 1 everywhere when nothing is selected.
    @inline(__always) public func selectionCoverage(_ x: Int, _ y: Int) -> Float {
        selection.map { $0.coverage(x, y) } ?? 1
    }

    /// A raster in this document's pixel format.
    public func makeRaster(_ buffer: PixelBuffer? = nil, at origin: IntPoint = .zero) -> RasterContent {
        buffer.map { RasterContent(buffer: $0, at: origin, format: pixelFormat) } ?? RasterContent(format: pixelFormat, at: origin)
    }

    /// Converts the storage of all rasters, including hidden layers and editable vector caches.
    /// Keeps masks, selections, layer identities, and off-canvas offsets intact.
    public mutating func convertPixelFormat(to format: PixelFormat) {
        guard colorMode != .cmyk else { return }
        let depth = colorMode.clampedDepth(format.bitDepth)
        guard format != .rgba16u || colorMode == .rgb || colorMode == .grayscale || colorMode == .lab else { return }
        let storage = depth == format.bitDepth ? format : colorMode.pixelFormat(for: depth)
        for i in layers.indices { layers[i].convertRasters(to: storage) }
        pixelFormat = storage
        bitDepth = depth
    }

    /// A unique "Layer N" name.
    public func nextLayerName(prefix: String = "Layer") -> String {
        let names = Set(allLayers.map(\.name))
        var n = 1
        while names.contains("\(prefix) \(n)") { n += 1 }
        return "\(prefix) \(n)"
    }
}
