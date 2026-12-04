// Observation models for the Layers panel and the status bar.
//
// EditorSession refreshes the models on structural changes. Each row has its own observable state.
// Comparing LayerRowState before publishing keeps an edit to one row from invalidating the others.
import ChromaCore
import ChromaTools
import CoreGraphics
import Observation

/// Everything a Layers-panel row displays. Equal states render identically.
struct LayerRowState: Equatable {
    var name: String
    var kind: LayerKind
    var depth: Int
    var parentID: LayerID?
    /// Index inside the parent's children (bottom-to-top).
    var index: Int
    var isVisible: Bool
    var isEffectivelyVisible: Bool
    var isClippingMask: Bool
    var isActive: Bool
    var isSelected: Bool
    var locks: LayerLocks
    var style: LayerStyle?
    /// Groups: expanded state and child count.
    var groupExpanded: Bool?
    var isArtboard: Bool = false
    var childCount: Int
    var adjustmentKind: AdjustmentKind?
    var solidColor: RGBA?
    var solidColorProfileDigest: String? = nil
    /// The layer has pixels to show as a thumbnail (the thumbnail's own key is `LayerRowModel.thumbnails`).
    var hasThumbnail: Bool
    var mask: MaskState?
    var vectorMask: MaskState?
    /// The active layer's mask is the paint target.
    var paintsMask: Bool
    var canvas: IntSize

    struct MaskState: Equatable {
        var isEnabled: Bool
        var isLinked: Bool
    }
}

extension LayerRowState.MaskState {
    init(_ mask: VectorMask) { self.init(isEnabled: mask.isEnabled, isLinked: mask.isLinked) }
}

/// What a row's thumbnails show. Kept apart from `LayerRowState` so a brush stroke (new tile versions)
/// re-renders only the thumbnail, not the whole row with its buttons, menus and gestures.
struct RowThumbnails: Equatable {
    /// Changes whenever the pixels shown in the thumbnail change (tile versions, offset, canvas).
    var layer: ThumbnailKey?
    var mask: ThumbnailKey?
    /// Changes with the vector mask's revision and the canvas size only.
    var vectorMask: ThumbnailKey?
}

/// One Layers-panel row. Observed per row: views reading `state` re-render only when this row changes.
@Observable
@MainActor
final class LayerRowModel: Identifiable {
    let id: LayerID
    private(set) var state: LayerRowState
    private(set) var thumbnails: RowThumbnails
    /// The layer value the state was made from, for thumbnails, menus and drags (not observed: every
    /// visible change to it also changes `state`).
    @ObservationIgnored private(set) var layer: Layer
    @ObservationIgnored private(set) var colorSpace: CGColorSpace
    /// How the row's stored colors (a Color Fill layer's chip) are shown: as the document's canvas shows them.
    @ObservationIgnored private(set) var colors: InterfaceColors

    init(layer: Layer, state: LayerRowState, thumbnails: RowThumbnails, colorSpace: CGColorSpace, colors: InterfaceColors) {
        id = layer.id
        self.layer = layer
        self.state = state
        self.thumbnails = thumbnails
        self.colorSpace = colorSpace
        self.colors = colors
    }

    /// Returns true when the visible state or a thumbnail changed.
    @discardableResult
    func apply(_ s: LayerRowState, thumbnails t: RowThumbnails, layer: Layer, colorSpace: CGColorSpace,
               colors: InterfaceColors) -> Bool {
        self.layer = layer
        self.colorSpace = colorSpace
        self.colors = colors
        var changed = false
        if s != state { state = s; changed = true }
        if t != thumbnails { thumbnails = t; changed = true }
        return changed
    }
}

/// The active layer as the Layers header and bottom bar show it.
struct ActiveLayerSummary: Equatable {
    var id: LayerID
    var name: String
    var kind: LayerKind
    var blendMode: BlendMode
    var opacity: Float
    var fillOpacity: Float
    var locks: LayerLocks
    var isGroup: Bool
    var hasMask: Bool
}

/// Everything the Properties panel shows about the active layer (or the document when none is active).
/// Equal states render identically, so commits that don't touch what Properties shows (a visibility click,
/// an opacity change, a stroke on another layer) don't re-render it.
struct PropertiesState: Equatable {
    enum Content: Equatable {
        case document(layerCount: Int)
        /// A pixel layer's content bounds as shown: measured off the main thread by the model, written only when
        /// the shown value changes (a stroke inside the current bounds doesn't re-render Properties).
        case pixels(PixelBounds)
        case adjustment(Adjustment)
        case text(TextContent)
        case shape(ShapeContent)
        case solidColor(RGBA)
        case gradientFill(GradientFill)
        case patternFill(PatternFill)
        case group(childCount: Int)
        case artboard(Artboard)
    }
    var layerID: LayerID?
    var name = ""
    var kind: LayerKind?
    var blendMode: BlendMode = .normal
    var locks: LayerLocks = []
    /// nil: no mask; otherwise whether it's enabled.
    var maskEnabled: Bool?
    var vectorMask: LayerRowState.MaskState?
    var content: Content = .document(layerCount: 0)
}

/// A pixel layer's content bounds in the Properties panel.
enum PixelBounds: Equatable, Sendable {
    /// Not measured yet (shown as dashes, same rows).
    case measuring
    case empty
    case bounds(IntRect)
}

/// Document facts the status bar and options bar show (they change rarely).
struct DocumentSummary: Equatable {
    var size: IntSize = .zero
    var resolution: Double = 72
    var profileName = ""
    var profile = DocumentProfileFacts()
}

/// Which profile the document is in and how it got it, for the status bar, Properties and the profile dialogs.
struct DocumentProfileFacts: Equatable {
    enum Origin: Equatable { case embedded, assigned, assumed }
    /// The profile's name; empty when the mode uses none (Bitmap, Lab).
    var name = ""
    var mode: ColorMode = .rgb
    var depth: BitDepth = .eight
    var digest: String?
    var origin: Origin?
    /// The file asked to be read without its profile (a PSD can).
    var untagged = false
    /// What paint and picker colors mean in this document and how to show them (`stored` for colors kept in layers).
    var interface: InterfaceColors = .sRGB

    init() {}

    /// `familiarName` maps profile bytes (SHA-256) to the catalog's familiar name when they match an entry.
    init(_ doc: Document, familiarName: (String) -> String? = { _ in nil }) {
        mode = doc.colorMode
        depth = doc.bitDepth
        switch doc.colorMode {
        case .cmyk:
            if let p = doc.cmykProfile {
                digest = Self.hex(p.digest)
                name = digest.flatMap(familiarName) ?? p.name
                origin = switch p.origin { case .embedded: .embedded; case .assigned: .assigned; case .assumed: .assumed }
            }
        case .rgb, .grayscale:
            let p = doc.colorProfile
            let shown = doc.colorMode == .grayscale && !doc.usesGrayProfile ? p.rgbRepresentation : p
            name = familiarName(shown.digest) ?? shown.displayName
            digest = p.digest
            origin = switch p.origin { case .embedded: .embedded; case .assigned: .assigned; case .assumed: .assumed }
            untagged = p.intentionallyUntagged
            interface = InterfaceColors(mode: doc.colorMode, depth: doc.bitDepth, profile: p)
        case .bitmap, .lab:
            interface = InterfaceColors(mode: doc.colorMode, depth: doc.bitDepth, profile: doc.colorProfile)
        }
    }

    /// A plain note about where the profile came from, or nil when the file embedded it or it was assigned.
    var note: String? {
        if untagged { return "Untagged: the file asked to be read without a profile, so Chroma uses this one." }
        if origin == .assumed { return "Assumed: the file had no profile, so Chroma uses this one." }
        return nil
    }

    /// "sRGB IEC61966-2.1", "… (assumed)", "… (untagged)".
    var label: String {
        guard !name.isEmpty else { return "" }
        if untagged { return name + " (untagged)" }
        if origin == .assumed { return name + " (assumed)" }
        return name
    }

    var subject: ProfileSubject { ProfileSubject(mode: mode, depth: depth, digest: digest) }

    private static let hexDigits = Array("0123456789abcdef".utf8)
    static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var out = [UInt8]()
        out.reserveCapacity(64)
        for b in bytes { out.append(hexDigits[Int(b >> 4)]); out.append(hexDigits[Int(b & 15)]) }
        return String(decoding: out, as: UTF8.self)
    }
}

/// What one `LayerRowsModel.update` changed, for AppKit views that follow the rows without SwiftUI.
struct LayerRowsChange {
    /// Rows whose state or thumbnails changed (including new rows).
    var changed: Set<LayerID>
    /// Rows were added, removed or reordered.
    var orderChanged: Bool
    /// The active layer is a different one.
    var activeChanged: Bool
}

/// The Layers panel's models for one session (`EditorSession.layerRows`).
@Observable
@MainActor
public final class LayerRowsModel {
    /// Rows in panel order (top of the stack first). Reassigned only when rows are added, removed or reordered.
    private(set) var rows: [LayerRowModel] = []
    private(set) var active: ActiveLayerSummary?
    private(set) var document = DocumentSummary()
    /// The window subtitle's layer name. Separate from `document` so selecting a layer doesn't re-render
    /// the document info.
    private(set) var activeLayerName: String?
    private(set) var hasSelection = false
    /// What the Properties panel shows; written only when it changes.
    private(set) var properties = PropertiesState()
    /// The active layer the properties state was made from (not observed: every visible change to it
    /// also changes `properties`).
    @ObservationIgnored private(set) var activeLayer: Layer?
    @ObservationIgnored private var byID: [LayerID: LayerRowModel] = [:]
    /// Rows whose state changed in the last `update` (diagnostics and tests).
    @ObservationIgnored private(set) var lastChanged: Set<LayerID> = []
    /// AppKit listeners (the Layers list), called synchronously at the end of every `update`.
    @ObservationIgnored private var listeners: [Int: (LayerRowsChange) -> Void] = [:]
    @ObservationIgnored private var nextListener = 0
    /// The pixel-bounds measurement in flight for Properties, and its key.
    @ObservationIgnored private var boundsKey: LayerBounds.Key?
    @ObservationIgnored private var boundsTask: Task<Void, Never>?
    /// Measures the other pixel layers' bounds when the document is idle, so selecting one shows its bounds at
    /// once (one Properties update instead of a placeholder and then the bounds).
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    /// Number of Properties panels on screen; bounds are prefetched only while one shows them (not in
    /// headless sessions such as benchmarks and tests).
    @ObservationIgnored var boundsViewers = 0 {
        didSet { if boundsViewers == 0 { prefetchTask?.cancel(); prefetchTask = nil } }
    }
    /// The document of the last update (not observed), for starting a prefetch when a viewer appears.

    public init() {}

    /// Calls `body` after every update with what changed. Returns a token for `removeListener`.
    func addListener(_ body: @escaping (LayerRowsChange) -> Void) -> Int {
        nextListener += 1
        listeners[nextListener] = body
        return nextListener
    }

    func removeListener(_ token: Int) { listeners[token] = nil }

    private func notify(_ change: LayerRowsChange) {
        for l in listeners.values { l(change) }
    }

    func row(_ id: LayerID) -> LayerRowModel? { byID[id] }

    /// Live mask edits refresh the affected thumbnail without rebuilding the row list.
    func updateMaskThumbnail(in doc: Document, for id: LayerID) {
        guard let row = byID[id], let layer = doc.layer(id) else { return }
        var thumbnails = row.thumbnails
        thumbnails.mask = Self.maskThumbnail(for: layer, canvas: doc.size)
        guard thumbnails != row.thumbnails else { return }
        row.apply(row.state, thumbnails: thumbnails, layer: layer, colorSpace: row.colorSpace, colors: row.colors)
        notify(LayerRowsChange(changed: [id], orderChanged: false, activeChanged: false))
    }

    /// Rebuilds row states from `doc` and writes only what changed. O(layers + tiles of changed layers).
    @discardableResult
    func update(from doc: Document, paintTarget: PaintTarget) -> Set<LayerID> {
        let space = doc.colorSpace
        let colors = InterfaceColors(mode: doc.colorMode, depth: doc.bitDepth, profile: doc.colorMode == .cmyk ? nil : doc.colorProfile).stored
        var order: [LayerRowModel] = []
        var changed: Set<LayerID> = []
        func walk(_ list: [Layer], depth: Int, parent: LayerID?, parentVisible: Bool) {
            for (i, l) in list.enumerated().reversed() {
                let (s, t) = Self.state(l, doc: doc, depth: depth, parent: parent, index: i, parentVisible: parentVisible, paintTarget: paintTarget)
                if let m = byID[l.id] {
                    if m.apply(s, thumbnails: t, layer: l, colorSpace: space, colors: colors) { changed.insert(l.id) }
                    order.append(m)
                } else {
                    let m = LayerRowModel(layer: l, state: s, thumbnails: t, colorSpace: space, colors: colors)
                    byID[l.id] = m
                    order.append(m)
                    changed.insert(l.id)
                }
                if case .group(let g) = l.content, g.isExpanded {
                    walk(g.children, depth: depth + 1, parent: l.id, parentVisible: parentVisible && l.isVisible)
                }
            }
        }
        walk(doc.layers, depth: 0, parent: nil, parentVisible: true)
        // Rows of collapsed or deleted layers drop out of the panel.
        if byID.count != order.count {
            let seen = Set(order.map(\.id))
            byID = byID.filter { seen.contains($0.key) }
        }
        let orderChanged = order.map(\.id) != rows.map(\.id)
        if orderChanged { rows = order }

        let a = doc.activeLayer.map {
            ActiveLayerSummary(id: $0.id, name: $0.name, kind: $0.kind, blendMode: $0.blendMode, opacity: $0.opacity,
                               fillOpacity: $0.fillOpacity, locks: $0.locks, isGroup: $0.isGroup, hasMask: $0.mask != nil)
        }
        let activeChanged = a?.id != active?.id
        if a != active { active = a }
        let library = ProfileLibrary.shared
        let facts = DocumentProfileFacts(doc, familiarName: library.familiarName(digest:))
        let d = DocumentSummary(size: doc.size, resolution: doc.resolution, profileName: facts.label, profile: facts)
        if d != document { document = d }
        let name = doc.activeLayer?.name
        if name != activeLayerName { activeLayerName = name }
        if (doc.selection != nil) != hasSelection { hasSelection = doc.selection != nil }
        activeLayer = doc.activeLayer
        let p = properties(doc.activeLayer, doc: doc)
        if p != properties { properties = p }
        lastChanged = changed
        prefetchBounds(doc)
        notify(LayerRowsChange(changed: changed, orderChanged: orderChanged, activeChanged: activeChanged))
        return changed
    }

    private func properties(_ l: Layer?, doc: Document) -> PropertiesState {
        guard let l else { cancelBounds(); return PropertiesState(content: .document(layerCount: doc.allLayers.count)) }
        if case .pixels = l.content {} else { cancelBounds() }
        let content: PropertiesState.Content = switch l.content {
        case .pixels(let r): .pixels(pixelBounds(l.id, r))
        case .inks(let r): .pixels(PixelBounds(r.allocatedBounds))
        case .adjustment(let a): .adjustment(a)
        case .text(let t, _): .text(t)
        case .shape(let sh, _): .shape(sh)
        case .solidColor(let c): .solidColor(c)
        case .gradientFill(let f): .gradientFill(f)
        case .patternFill(let f): .patternFill(f)
        case .group(let g): g.artboard.map(PropertiesState.Content.artboard) ?? .group(childCount: g.children.count)
        }
        return PropertiesState(layerID: l.id, name: l.name, kind: l.kind, blendMode: l.blendMode, locks: l.locks,
                               maskEnabled: l.mask?.isEnabled, vectorMask: l.vectorMask.map(LayerRowState.MaskState.init), content: content)
    }

    /// Schedules bounds measurements for pixel layers whose current pixels haven't been measured, 0.5 s after
    /// the last update, serially at utility priority. Usually only after opening a document: a commit changes
    /// the active layer, which Properties measures anyway.
    private func prefetchBounds(_ doc: Document) {
        prefetchTask?.cancel()
        prefetchTask = nil
        guard boundsViewers > 0 else { return }
        var todo: [(LayerBounds.Key, RasterContent)] = []
        func walk(_ list: [Layer]) {
            for l in list {
                if case .pixels(let r) = l.content {
                    let key = byID[l.id]?.thumbnails.layer.map(LayerBounds.Key.init) ?? LayerBounds.Key(l.id, r)
                    if LayerBounds.cached(key) == nil, key != boundsKey { todo.append((key, r)) }
                }
                if case .group(let g) = l.content { walk(g.children) }
            }
        }
        walk(doc.layers)
        guard !todo.isEmpty else { return }
        prefetchTask = Task { [todo] in
            try? await Task.sleep(for: .milliseconds(500))
            for (key, r) in todo {
                guard !Task.isCancelled else { return }
                _ = await LayerBounds.measure(r, key: key)
            }
        }
    }

    /// A Properties panel appeared or disappeared.
    func boundsViewer(_ appeared: Bool, doc: Document) {
        boundsViewers = max(0, boundsViewers + (appeared ? 1 : -1))
        if boundsViewers == 0 { cancelBounds(); return }
        guard appeared else { return }
        let p = properties(doc.activeLayer, doc: doc)
        if p != properties {
            properties = p
            notify(LayerRowsChange(changed: [], orderChanged: false, activeChanged: false))
        }
        prefetchBounds(doc)
    }

    private func cancelBounds() {
        boundsTask?.cancel()
        boundsTask = nil
        boundsKey = nil
    }

    /// The bounds to show now for the active pixel layer: cached if measured, else the value already shown for
    /// this layer (kept while re-measuring), else `.measuring`. Starts a measurement when needed; its result
    /// lands in `properties` only if it changes what's shown.
    private func pixelBounds(_ id: LayerID, _ r: RasterContent) -> PixelBounds {
        let key = LayerBounds.Key(id, r)
        if let cached = LayerBounds.cached(key) {
            if boundsKey != key { cancelBounds() }
            return PixelBounds(cached)
        }
        var shown = PixelBounds.measuring
        if properties.layerID == id, case .pixels(let b) = properties.content { shown = b }
        // Measure only while a Properties panel shows it (a scan per commit in a headless session costs CPU and
        // keeps older pixels alive until it finishes).
        guard boundsKey != key, boundsViewers > 0 else { return shown }
        boundsTask?.cancel()
        boundsKey = key
        boundsTask = Task { [weak self] in
            guard let result = await LayerBounds.measure(r, key: key), !Task.isCancelled, let self, self.boundsKey == key,
                  self.properties.layerID == id, case .pixels(let old) = self.properties.content else { return }
            let new = PixelBounds(result.bounds)
            guard new != old else { return }
            self.properties.content = .pixels(new)
            self.notify(LayerRowsChange(changed: [], orderChanged: false, activeChanged: false))
        }
        return shown
    }

    private static func maskThumbnail(for l: Layer, canvas: IntSize) -> ThumbnailKey? {
        l.mask.map {
            ThumbnailKey(layer: l.id, isMask: true, version: $0.revision, tileCount: 0, offset: $0.origin, canvas: canvas,
                         maxSide: LayerThumbnail.pixelSide)
        }
    }

    private static func state(_ l: Layer, doc: Document, depth: Int, parent: LayerID?, index: Int, parentVisible: Bool,
                              paintTarget: PaintTarget) -> (LayerRowState, RowThumbnails) {
        let isActive = doc.activeLayerID == l.id
        let canvas = doc.size
        var groupExpanded: Bool?, childCount = 0, adjustment: AdjustmentKind?, solid: RGBA?
        switch l.content {
        case .group(let g): groupExpanded = g.isExpanded; childCount = g.children.count
        case .adjustment(let a): adjustment = a.kind
        case .solidColor(let c): solid = c
        default: break
        }
        let thumb = l.raster.map {
            ThumbnailKey(layer: l.id, isMask: false, version: $0.surface.maxVersion, tileCount: $0.surface.tiles.count,
                         offset: $0.offset, canvas: canvas, maxSide: LayerThumbnail.pixelSide,
                         workingProfile: doc.colorProfile)
        }
        ?? l.inkRaster.map {
            ThumbnailKey(layer: l.id, isMask: false, version: $0.revision, tileCount: $0.tiles.count, offset: $0.offset,
                         canvas: canvas, maxSide: LayerThumbnail.pixelSide, inkProfile: doc.cmykProfile)
        }
        ?? ThumbnailKey(gradientFillOf: l, in: doc)
        ?? ThumbnailKey(patternFillOf: l, in: doc)
        let mask = l.mask.map { LayerRowState.MaskState(isEnabled: $0.isEnabled, isLinked: $0.isLinked) }
        let maskThumb = maskThumbnail(for: l, canvas: canvas)
        let vectorThumb = l.vectorMask.map {
            ThumbnailKey(layer: l.id, isMask: true, version: $0.revision, tileCount: 0, offset: .zero, canvas: canvas,
                         maxSide: LayerThumbnail.pixelSide, isVectorMask: true)
        }
        let state = LayerRowState(name: l.name, kind: l.kind, depth: depth, parentID: parent, index: index,
                             isVisible: l.isVisible, isEffectivelyVisible: parentVisible && l.isVisible,
                             isClippingMask: index > 0 && l.isClippingMask, isActive: isActive,
                             isSelected: isActive || doc.selectedLayerIDs.contains(l.id), locks: l.locks, style: l.style,
                             groupExpanded: groupExpanded, isArtboard: l.artboard != nil, childCount: childCount, adjustmentKind: adjustment, solidColor: solid,
                             solidColorProfileDigest: solid == nil ? nil : doc.colorProfile.digest,
                             hasThumbnail: thumb != nil, mask: mask, vectorMask: l.vectorMask.map(LayerRowState.MaskState.init),
                             paintsMask: isActive && l.mask != nil && paintTarget == .mask,
                             canvas: canvas)
        return (state, RowThumbnails(layer: thumb, mask: maskThumb, vectorMask: vectorThumb))
    }
}

extension PixelBounds {
    init(_ bounds: IntRect?) { self = bounds.map { .bounds($0) } ?? .empty }
}
