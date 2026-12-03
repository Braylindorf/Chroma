import AppKit
import ChromaCore
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

// Tool torture harness: drives every tool through a real `EditorSession` the way `CanvasNSView` does
// (mouse events to the tool that took the mouse-down, keys through the canvas's routing, the inline text
// editor opened when the Type tool asks for it), interleaves real menu/panel commands with the tools'
// gestures and pending state, and checks invariants after every step. See ToolTortureTests.swift.

// MARK: - Tool table

/// One row of the tool table: a `ToolID` (Free Transform is its own row on the Move tool, and each pen has one for
/// drawing shapes) with the gesture a user makes with it and what it is allowed to change.
struct TortureTool: Sendable, Hashable, CustomTestStringConvertible {
    enum Category: Sendable, Hashable {
        /// Changes only the selection.
        case select
        /// Moves layers or lifted pixels.
        case move
        /// Free Transform (⌘T).
        case transform
        /// Changes the canvas (every layer).
        case crop
        /// Reads pixels only (Eyedropper).
        case sample
        /// Edits the active layer's pixels (or mask) under the brush.
        case paint
        /// Edits the active layer's pixels everywhere inside the selection (Gradient).
        case fillAll
        /// Creates new layers (Type, shapes).
        case create
        /// Changes only the view.
        case view
        /// Changes only document annotations (color samplers, slices) or tool-held marks (the ruler line).
        case annotate
        /// Edits document path geometry independent of the active layer.
        case path
    }

    let name: String
    let id: ToolID
    let category: Category
    /// History steps one gesture adds on a plain unlocked pixel layer, once finished.
    let steps: Int
    var freeTransform: Bool { name == "freeTransform" }
    /// A pen with Shape chosen.
    var penShape: Bool { category == .create && Self.pens.contains(id) }
    var testDescription: String { name }

    /// Whether the tool may change pixels of the active layer.
    var editsPixels: Bool { [.paint, .fillAll, .move, .transform].contains(category) }

    /// Every built tool. Unbuilt tools can't be chosen; `ToolCatalogTests` checks that they never touch a document.
    static let all: [TortureTool] = ToolID.built.flatMap { id -> [TortureTool] in
        let row = TortureTool(name: id.rawValue, id: id, category: category(id), steps: steps(id))
        if id == .move { return [row, TortureTool(name: "freeTransform", id: .move, category: .transform, steps: 1)] }
        return pens.contains(id) ? [row, TortureTool(name: "\(id.rawValue)Shape", id: id, category: .create, steps: 1)] : [row]
    }

    private static let pens: Set<ToolID> = [.pen, .freeformPen, .curvaturePen]

    static func named(_ name: String) -> TortureTool? { all.first { $0.name == name } }

    private static func category(_ id: ToolID) -> Category {
        switch id {
        case .move, .contentAwareMove: .move
        case .rectangularMarquee, .ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee, .lasso,
             .polygonalLasso, .magneticLasso, .selectionBrush, .objectSelection, .magicWand, .quickSelection: .select
        case .crop, .perspectiveCrop: .crop
        case .eyedropper: .sample
        case .gradient: .fillAll
        case .remove, .patch, .spotHealing, .healingBrush, .redEye, .cloneStamp, .patternStamp, .brush, .pencil, .mixerBrush, .colorReplacement,
             .eraser, .backgroundEraser, .magicEraser, .paintBucket, .blur, .sharpen, .smudge, .dodge, .burn, .sponge: .paint
        case .text, .rectangle, .ellipse, .polygon, .line, .artboard: .create
        case .hand, .zoom, .rotateView: .view
        case .colorSampler, .ruler, .slice, .sliceSelect: .annotate
        case .pen, .freeformPen, .curvaturePen, .addAnchorPoint, .deleteAnchorPoint,
             .convertPoint, .pathSelection, .directSelection: .path
        default: preconditionFailure("\(id.rawValue) is built but has no torture category: add its row here")
        }
    }

    private static func steps(_ id: ToolID) -> Int {
        switch id {
        // Ruler marks aren't history; Slice Select has no slice to act on in the fixtures. The synchronous
        // harness sends Return to settle after mouse-up, cancelling unfinished Object Selection analysis.
        case .eyedropper, .hand, .zoom, .rotateView, .ruler, .sliceSelect, .objectSelection: 0
        default: 1
        }
    }
}

/// One input step of a gesture, in document coordinates.
enum TortureStep: Sendable {
    case down(CGPoint, ToolModifiers = [], clicks: Int = 1)
    case drag(CGPoint)
    case move(CGPoint)
    case up(CGPoint)
    /// Where a mid-gesture interleaving runs.
    case mid
}

extension TortureTool {
    /// The gesture for this tool in a document of `size`, scaled from the 128×96 layout the fixtures use.
    @MainActor
    func gesture(_ s: EditorSession, scale k: CGFloat = 1, dragSteps n: Int = 4) -> [TortureStep] {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * k, y: y * k) }
        func line(_ a: CGPoint, _ b: CGPoint, mods: ToolModifiers = []) -> [TortureStep] {
            var steps: [TortureStep] = [.down(a, mods)]
            for i in 1...n {
                let t = CGFloat(i) / CGFloat(n)
                steps.append(.drag(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)))
                if i == n / 2 { steps.append(.mid) }
            }
            return steps + [.up(b)]
        }
        func click(_ a: CGPoint) -> [TortureStep] { [.down(a), .mid, .up(a)] }
        if freeTransform {
            // The bottom-right handle of what the transform shows, dragged inward.
            let r = transformRect(s) ?? CGRect(x: 8 * k, y: 8 * k, width: 120 * k, height: 88 * k)
            let corner = CGPoint(x: r.maxX, y: r.maxY)
            return line(corner, CGPoint(x: corner.x - 10 * k, y: corner.y - 8 * k))
        }
        switch id {
        case .move: return line(p(20, 20), p(30, 26))
        case .remove:
            let start = p(16, 18), length = min(100, 13 * k)
            return line(start, start + CGPoint(x: length, y: length / 4))
        case .patch, .contentAwareMove:
            // Draw a small lasso when no selection is present, then drag it over nearby texture.
            let a = p(17, 17), w = min(128, 11 * k), h = min(128, 13 * k)
            let b = a + CGPoint(x: w, y: 0), c = a + CGPoint(x: w, y: h)
            let d = a + CGPoint(x: 0, y: h)
            let outline: [TortureStep] = s.document.selection == nil
                ? [.down(a), .drag(b), .drag(c), .drag(d), .up(a)] : []
            let center = a + CGPoint(x: w / 2, y: h / 2)
            let delta = CGPoint(x: min(150, 15 * k), y: min(35, 3 * k))
            return outline + line(center, center + delta)
        case .artboard: return line(p(20, 20), p(68, 63))
        case .rectangularMarquee, .ellipticalMarquee: return line(p(10, 10), p(50, 40))
        case .singleRowMarquee, .singleColumnMarquee: return line(p(10, 10), p(50, 40))
        case .lasso:
            var steps: [TortureStep] = [.down(p(10, 10))]
            let path = [p(30, 11), p(50, 12), p(45, 30), p(40, 50), p(25, 45), p(12, 40)]
            for (i, q) in path.enumerated() {
                steps.append(.drag(q))
                if i == path.count / 2 { steps.append(.mid) }
            }
            return steps + [.up(p(12, 40))]
        case .polygonalLasso:
            return [.down(p(10, 10)), .up(p(10, 10)), .down(p(50, 12)), .up(p(50, 12)), .mid, .down(p(40, 50)), .up(p(40, 50))]
        case .magneticLasso:
            let a = p(10, 10), b = p(58, 10), c = p(58, 45), d = p(10, 45)
            var steps: [TortureStep] = [.down(a), .up(a)]
            for edge in [(a, b), (b, c), (c, d)] {
                for i in 1...n {
                    let t = CGFloat(i) / CGFloat(n)
                    steps.append(.move(edge.0 + (edge.1 - edge.0) * t))
                }
                steps.append(.down(edge.1))
                // Inject during the last fastening click so Escape is followed by its mouse-up,
                // without extra clicks that would start a new, unrelated selection.
                if edge.1 == d { steps.append(.mid) }
                steps.append(.up(edge.1))
            }
            return steps
        case .magicWand: return click(p(20, 20))
        case .quickSelection: return line(p(14, 14), p(40, 40))
        case .selectionBrush: return line(p(14, 14), p(40, 40))
        case .objectSelection: return line(p(6, 6), p(56, 56))
        case .perspectiveCrop: return line(p(8, 8), p(100, 80))
        case .crop:
            let c = CGPoint(x: CGFloat(s.document.size.width), y: CGFloat(s.document.size.height))
            return line(c, CGPoint(x: c.x - 28 * k, y: c.y - 24 * k))
        case .eyedropper: return click(p(20, 20))
        case .cloneStamp, .healingBrush: return [.down(p(96, 70), .option), .up(p(96, 70))] + line(p(14, 20), p(60, 30))
        case .paintBucket: return click(p(70, 20))
        case .magicEraser: return click(p(20, 20))
        case .redEye: return line(p(98, 70), p(118, 86))
        case .text: return click(p(20, 60))
        case .rectangle, .ellipse, .polygon, .line: return line(p(14, 20), p(60, 50))
        case .hand: return line(p(60, 40), p(40, 30))
        case .rotateView: return line(p(96, 48), p(64, 80))
        case .zoom: return click(p(64, 48))
        case .colorSampler: return click(p(20, 20))
        case .ruler: return line(p(14, 20), p(60, 50))
        case .slice: return line(p(14, 20), p(60, 50))
        case .sliceSelect: return line(p(20, 20), p(30, 26))
        case .pen, .freeformPen, .convertPoint, .pathSelection, .directSelection:
            return line(p(20, 20), p(46, 39))
        case .curvaturePen: return click(p(28, 48))
        case .addAnchorPoint, .deleteAnchorPoint: return click(p(20, 20))
        default: return line(p(14, 20), p(60, 30))
        }
    }

    /// Supplies the geometry needed by tools that edit an existing path.
    static func seedPath(for id: ToolID, in document: inout Document, scale: CGFloat) {
        guard [.addAnchorPoint, .deleteAnchorPoint, .convertPoint, .pathSelection, .directSelection,
               .curvaturePen].contains(id) else { return }
        let x: CGFloat = id == .addAnchorPoint ? 6 : 20
        let anchors = [CGPoint(x: x, y: 20), CGPoint(x: 36, y: 20), CGPoint(x: 36, y: 36)]
            .map { PathAnchor($0 * scale) }
        document.editPath(VectorPath(name: "Work Path", subpaths: [Subpath(anchors: anchors)]))
    }

    /// The box Free Transform shows for the active layer (the selection's bounds when pixels are lifted).
    @MainActor
    private func transformRect(_ s: EditorSession) -> CGRect? {
        guard let layer = s.document.activeLayer else { return nil }
        if layer.kind == .pixels, let sel = s.document.selection?.bounds {
            let content = layer.raster?.contentBounds().map { $0.intersection(sel) } ?? sel
            return (content.isEmpty ? sel : content).cgRect
        }
        if let b = layer.raster?.contentBounds() { return b.cgRect }
        return nil
    }
}

// MARK: - Canvas stand-in

/// Routes input the way `CanvasNSView` does: the tool that took the mouse-down gets the drags and the
/// mouse-up even if the active tool changes mid-drag; Return/Escape go to the tool first and then to
/// `commitPending`/`cancelPending`; the inline text editor opens when the session starts text editing and
/// closes when the tool changes; overlays are rebuilt whenever the session invalidates them.
@MainActor
final class TortureCanvas {
    let session: EditorSession
    private(set) var dragTool: (any Tool)?
    private(set) var textEditor: InlineTextEditorController?
    let host = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    private var time = 0.0
    /// Whether overlay rebuilds are counted (timing runs include them, like the canvas's `refreshOverlay`).
    var overlayItems = 0

    init(_ session: EditorSession) {
        self.session = session
        session.onOverlayInvalidate = { [weak self] in self?.refreshOverlay() }
        session.onInvalidate = { [weak self] rect in if rect == nil { self?.refreshOverlay() } }
    }

    func refreshOverlay() {
        overlayItems += session.activeTool.overlay(session).count + (textEditor?.overlayItems.count ?? 0)
    }

    private func event(_ p: CGPoint, _ mods: ToolModifiers = [], clicks: Int = 1) -> ToolEvent {
        time += 1.0 / 120
        let v = session.viewport.documentToView(p, viewSize: session.viewSize)
        return ToolEvent(location: p, viewLocation: v, modifiers: mods, clickCount: clicks, timestamp: time)
    }

    func mouseDown(_ p: CGPoint, _ mods: ToolModifiers = [], clicks: Int = 1) {
        let tool = session.activeTool
        dragTool = tool
        tool.mouseDown(event(p, mods, clicks: clicks), session)
    }

    func mouseDragged(_ p: CGPoint) {
        dragTool?.mouseDragged(event(p), session)
    }

    func mouseUp(_ p: CGPoint) {
        guard let tool = dragTool else { return }
        dragTool = nil
        tool.mouseUp(event(p), session)
        syncTextEditor()
    }

    func perform(_ step: TortureStep) {
        switch step {
        case .down(let p, let mods, let clicks): mouseDown(p, mods, clicks: clicks)
        case .drag(let p): mouseDragged(p)
        case .move(let p): session.activeTool.mouseMoved(event(p), session)
        case .up(let p): mouseUp(p)
        case .mid: break
        }
    }

    /// Return / Escape as the canvas routes them. The inline text editor has focus while it is open: Escape cancels
    /// the edit there and this stands for ⌘Return, which commits it.
    @discardableResult
    func key(_ key: ToolKey) -> Bool {
        if let editor = textEditor, key == .return || key == .escape {
            textEditor = nil
            editor.end(commit: key == .return)
            return true
        }
        let tool = session.activeTool
        if tool.keyDown(key, modifiers: [], session) { refreshOverlay(); return true }
        switch key {
        case .escape where tool.hasPendingState: tool.cancelPending(session); return true
        case .return where tool.hasPendingState: tool.commitPending(session); return true
        default: return false
        }
    }

    /// `CanvasNSView.syncTextEditor`: opens the inline editor for the session's text-editing layer and
    /// types a word into it, like a user would.
    func syncTextEditor() {
        let id = session.textEditingLayerID
        if let editor = textEditor, editor.layerID != id {
            textEditor = nil
            editor.end(commit: true)
        }
        if let id, textEditor == nil {
            let editor = InlineTextEditorController(session: session, layerID: id, hostView: host)
            textEditor = editor
            editor.insert("Hi")
        }
    }

    /// `CanvasNSView.toolChanged`.
    func toolChanged() {
        if textEditor != nil, session.activeToolID != .text { endTextEditing(commit: true) }
        refreshOverlay()
    }

    func endTextEditing(commit: Bool) {
        guard let editor = textEditor else { return }
        textEditor = nil
        editor.end(commit: commit)
        if session.textEditingLayerID != nil { session.textEditingLayerID = nil }
    }

    var overlay: [OverlayItem] { session.activeTool.overlay(session) + (textEditor?.overlayItems ?? []) }
}

// MARK: - Fingerprints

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

// MARK: - Fixtures

/// Layer kinds the active (target) layer can be.
enum TortureKind: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case pixel, empty, text, shape, group, masked, maskTarget
    case lockTransparency, lockPixels, lockPosition, lockAll
    case hidden, background, adjustment
    var testDescription: String { rawValue }

    /// Kinds also run with a selection (the ones where a selection changes what a tool may touch).
    static let selectionKinds: Set<TortureKind> = [.pixel, .empty, .masked, .maskTarget, .lockTransparency, .lockPixels,
                                                    .lockPosition, .hidden, .background, .text, .group]
    /// Kinds also run at 16 bits per channel.
    static let deepKinds: Set<TortureKind> = [.pixel, .empty, .maskTarget, .lockTransparency, .background, .text, .shape]
}

/// Builds the small documents the matrix runs on: 128×96, a white locked Background, an "Other" pixel layer
/// with a green square, and the target layer (active) on top.
@MainActor
enum TortureFixture {
    static let size = IntSize(width: 128, height: 96)
    static let blue = RGBA(r: 0.2, g: 0.4, b: 0.8)
    static let red = RGBA(r: 0.9, g: 0.2, b: 0.1)
    /// Inside the red block, away from every gesture: filters' effects are read back here.
    static let probe = IntPoint(x: 110, y: 80)
    /// The selection used by "with selection" cases: covers the start of every gesture, not its end.
    static let selectionRect = IntRect(x: 4, y: 4, width: 40, height: 50)

    /// Blue block where gestures start (a fine two-tone checker, so retouch tools have detail to work on),
    /// red block where the probe is.
    static func blocks(_ name: String, format: PixelFormat, scale k: Int = 1) -> Layer {
        var buf = PixelBuffer(width: 120 * k, height: 88 * k)
        let b = blue.premultiplied, b2 = RGBA(r: 0.3, g: 0.5, b: 0.7).premultiplied, r = red.premultiplied
        buf.data.withUnsafeMutableBufferPointer { p in
            for y in 0..<(88 * k) {
                for x in 0..<(120 * k) {
                    // Document coordinates = buffer + (8, 8)·k.
                    let dx = x + 8 * k, dy = y + 8 * k
                    let c: SIMD4<Float>? = dx < 48 * k && dy < 48 * k ? ((dx / 2 + dy / 2) % 2 == 0 ? b : b2)
                        : (dx >= 80 * k && dy >= 56 * k ? r : nil)
                    guard let c else { continue }
                    let i = (y * 120 * k + x) * 4
                    p[i] = Float16(c.x); p[i + 1] = Float16(c.y); p[i + 2] = Float16(c.z); p[i + 3] = Float16(c.w)
                }
            }
        }
        return Layer.pixels(name, buffer: buf, at: IntPoint(x: 8 * k, y: 8 * k), format: format)
    }

    /// Built once per variant and shared: documents are values with copy-on-write tiles, so every case starts
    /// from the same tiles and the caches keyed by tile version (snapping bounds, fingerprints) stay warm.
    private static var built: [String: Document] = [:]

    static func document(_ kind: TortureKind, format: PixelFormat, selection: Bool) -> Document {
        let key = "\(kind.rawValue)|\(format.rawValue)|\(selection)"
        if let d = built[key] { return d }
        let d = make(kind, format: format, selection: selection)
        built[key] = d
        return d
    }

    /// The marker layer interleaving cases add as their last history step before the gesture.
    static let marker = Layer.pixels("Marker", buffer: PixelBuffer(width: 4, height: 4, fill: .black), at: IntPoint(x: 2, y: 90),
                                     format: .rgba8)

    private static func make(_ kind: TortureKind, format: PixelFormat, selection: Bool) -> Document {
        var d = Document(size: size, pixelFormat: format, background: .white)
        let green = PixelBuffer(width: 8, height: 8, fill: RGBA(r: 0, g: 0.8, b: 0.2))
        d.layers.append(Layer.pixels("Other", buffer: green, at: IntPoint(x: 100, y: 8), format: format))
        var target = blocks("Target", format: format)
        switch kind {
        case .pixel, .maskTarget, .masked: break
        case .empty: target = Layer.pixels("Empty", format: format)
        case .text:
            let t = TextContent(string: "Ab", fontSize: 24, color: .black, origin: CGPoint(x: 10, y: 10))
            target = Layer(name: "Text", content: .text(t, rendered: TextRenderer.render(t, colorSpace: d.colorSpace, format: format)))
        case .shape:
            let sh = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 10, y: 10, width: 40, height: 30), fill: blue)
            target = Layer(name: "Shape", content: .shape(sh, rendered: ShapeRenderer.render(sh, colorSpace: d.colorSpace, format: format)))
        case .group: target = Layer.group("Group", children: [blocks("Child", format: format)])
        case .lockTransparency: target.locks = [.transparency]
        case .lockPixels: target.locks = [.pixels]
        case .lockPosition: target.locks = [.position]
        case .lockAll: target.locks = .all
        case .hidden: target.isVisible = false
        case .background: break
        case .adjustment: target = Layer(name: "Invert", content: .adjustment(.invert))
        }
        if kind == .masked || kind == .maskTarget {
            var m = LayerMask(size: size)
            m.buffer.data.withUnsafeMutableBufferPointer { p in for i in 0..<(p.count / 2) { p[i] = 128 } }
            m.touch()
            target.mask = m
        }
        if kind != .background { d.layers.append(target) }
        d.setActiveLayer(kind == .background ? d.layers[0].id : target.id)
        if selection { d.selection = Selection(rect: selectionRect, canvas: size) }
        return d
    }
}

// MARK: - Known issues and findings

/// Records violations for one case: as known issues when the table lists the case, otherwise as failures.
/// A listed case that stops failing fails the suite ("known issue was not recorded"): remove its entry.
@MainActor
enum TortureReport {
    nonisolated static let dumpPath = ProcessInfo.processInfo.environment["CHROMA_TORTURE_DUMP"]
    nonisolated static let profiling = ProcessInfo.processInfo.environment["CHROMA_TORTURE_PROFILE"] != nil

    /// `CHROMA_TORTURE_PROFILE=1`: one stderr line per case with its wall time (to keep the debug matrix fast).
    static func profile(_ label: String, since start: ContinuousClock.Instant) {
        guard profiling else { return }
        FileHandle.standardError.write(Data("PROFILE \(label) \(ContinuousClock.now - start)\n".utf8))
    }
    private static var dump: [String] = []

    static func record(_ tool: TortureTool, _ scenario: String, _ violations: [String],
                       sourceLocation: SourceLocation = #_sourceLocation) {
        let key = "\(tool.name)|\(scenario)"
        if dumpPath != nil { for v in violations { dump.append("\(key)\t\(v)") } }
        if let reason = TortureKnownIssues.reason(tool: tool.name, scenario: scenario) {
            withKnownIssue(Comment(rawValue: reason.text), isIntermittent: reason.intermittent) {
                for v in violations { Issue.record(Comment(rawValue: "\(key): \(v)"), sourceLocation: sourceLocation) }
            }
        } else {
            for v in violations { Issue.record(Comment(rawValue: "\(key): \(v)"), sourceLocation: sourceLocation) }
        }
    }

    static func flush(_ label: String) {
        guard let base = dumpPath else { return }
        let url = URL(fileURLWithPath: base + ".\(label).tsv")
        try? (dump.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        dump.removeAll()
    }
}

/// Resize handles at rest are valid only for the active, visible artboard's current bounds.
@MainActor
func idleArtboardOverlayProblem(_ items: [OverlayItem], session: EditorSession) -> String? {
    var expected: [OverlayItem] = []
    if let layer = ArtboardTools.active(in: session.document), layer.isVisible, let board = layer.artboard,
       board.rect.intersects(session.document.bounds) {
        let rect = board.rect.cgRect
        expected.append(.rect(rect, .accent))
        if !layer.locks.contains(.position) {
            let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                           CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
            let handles = corners.indices.flatMap { i in [corners[i], (corners[i] + corners[(i + 1) % 4]) * 0.5] }
            expected.append(.handles(handles))
        }
    }
    let matches = items.count == expected.count && zip(items, expected).allSatisfy { actual, expected in
        actual.drawsSame(as: expected)
    }
    return matches ? nil : "idle artboard outline or handles differ from the active board"
}

// MARK: - One run

/// One session, one tool, one gesture: the state a case needs and the invariant checks.
@MainActor
final class TortureRun {
    let app = AppModel()
    let session: EditorSession
    let canvas: TortureCanvas
    let tool: TortureTool
    var violations: [String] = []
    /// Layers a command deleted: they must never come back.
    var deleted: Set<LayerID> = []

    init(_ doc: Document, tool: TortureTool, paintTarget: PaintTarget = .pixels, viewSize: CGSize = CGSize(width: 800, height: 600),
         zoom: Double = 4) {
        app.openWindow = nil
        for kp in [\ToolOptions.paint.brush, \.paint.pencil, \.paint.eraser, \.paint.cloneStamp, \.paint.healing,
                   \.paint.retouch, \.paint.toning, \.paint.healingBrush, \.paint.patternStamp,
                   \.paint.colorReplacement.brush, \.paint.backgroundEraser.brush] as [WritableKeyPath<ToolOptions, BrushSettings>] {
            app.toolOptions[keyPath: kp].diameter = 10
        }
        app.toolOptions.paint.pencil.diameter = 3
        app.toolOptions.contentAware.removeDiameter = 10
        app.foregroundColor = RGBA(r: 0.1, g: 0.7, b: 0.3)
        self.tool = tool
        if tool.penShape, let options = try? app.toolOptions.vector.drawingPenShapes() { app.toolOptions.vector = options }
        var doc = doc
        TortureTool.seedPath(for: tool.id, in: &doc, scale: CGFloat(doc.size.width) / CGFloat(TortureFixture.size.width))
        session = EditorSession(document: doc, name: "Torture", app: app)
        session.viewSize = viewSize
        session.viewport = Viewport(zoom: zoom, center: CGPoint(x: Double(doc.size.width) / 2, y: Double(doc.size.height) / 2))
        canvas = TortureCanvas(session)
        if paintTarget == .mask { session.paintTarget = .mask }
        session.setActiveTool(tool.id)
    }

    var s: EditorSession { session }
    var toolInstance: any Tool { s.tool(for: tool.id) }
    /// Pending as the user sees it: the tool holds state, or the inline text editor is open.
    var pending: Bool { toolInstance.hasPendingState || canvas.textEditor != nil }

    func fail(_ message: String) { violations.append(message) }

    /// Starts the tool (Free Transform starts with ⌘T before the gesture).
    func begin() {
        if tool.freeTransform { SelectionTools.beginFreeTransform(s) }
    }

    /// Ends whatever the tool still holds the way a user would: Return (or closing the text editor).
    func finish() {
        canvas.endTextEditing(commit: true)
        if s.activeTool.hasPendingState { canvas.key(.return) }
        if tool.id == .magneticLasso || tool.id == .perspectiveCrop, toolInstance.hasPendingState {
            s.endPendingToolEdits()
        }
        // A tool that is no longer active keeps nothing pending: deactivate commits it.
        if toolInstance.hasPendingState {
            fail("\(tool.name) still has pending state after it was deactivated or committed")
            toolInstance.commitPending(s)
        }
    }

    // MARK: Invariants

    /// No deleted layer is back in the live document, the committed document or the current history entry.
    func checkDeleted(_ when: String) {
        guard !deleted.isEmpty else { return }
        for (what, d) in [("document", s.document), ("committedDocument", s.committedDocument), ("history", s.history.current.document)] {
            let back = deleted.filter { d.layer($0) != nil }
            if !back.isEmpty { fail("\(when): deleted layer reappeared in \(what)") }
        }
    }

    /// The tool holds nothing, the live document is committed, and the committed document is the history's.
    func checkSettled(_ when: String) {
        if pending { fail("\(when): still pending") }
        let live = DocPrint(s.document), committed = DocPrint(s.committedDocument), hist = DocPrint(s.history.current.document)
        if live != committed { fail("\(when): document != committedDocument (\(committed.diff(live)))") }
        if committed.ignoringActive != hist.ignoringActive { fail("\(when): committedDocument != history.current (\(hist.diff(committed)))") }
        checkDeleted(when)
        if !pending {
            let overlay = s.activeTool.overlay(s)
            if s.activeToolID == .artboard {
                if let problem = idleArtboardOverlayProblem(overlay, session: s) { fail("\(when): \(problem)") }
            } else if s.activeToolID != .crop, overlay.contains(where: { if case .handles = $0 { true } else { false } }) {
                fail("\(when): overlay shows handles with nothing pending")
            }
        }
    }

    /// The last history step changes the document, and undo then redo returns to the same document.
    func checkHistoryRoundTrip(toolSteps: Int) {
        let h = s.history
        if toolSteps > 0, h.currentIndex > 0,
           DocPrint(h.entries[h.currentIndex - 1].document) == DocPrint(h.current.document) {
            fail("empty history step “\(h.current.name)”")
        }
        guard h.canUndo else { return }
        let before = DocPrint(s.document)
        s.undo()
        if DocPrint(s.document) == before, h.currentIndex > 0,
           DocPrint(h.entries[h.currentIndex - 1].document) != before { fail("undo after the gesture changed nothing") }
        s.redo()
        let after = DocPrint(s.document)
        if after.ignoringActive != before.ignoringActive { fail("undo+redo doesn't restore the document (\(before.diff(after)))") }
    }

    /// Runs the gesture, calling `mid` at the mid-gesture point.
    func runGesture(_ steps: [TortureStep], mid: () -> Void = {}) {
        for step in steps {
            if case .mid = step { mid() } else { canvas.perform(step) }
        }
    }
}
