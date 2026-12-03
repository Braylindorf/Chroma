// The Type tool: click for point text, drag for paragraph text, click a text layer to edit it. Typing itself
// happens in the UI's inline editor (`beginTextEditing`).
import ChromaCore
import CoreGraphics
import Foundation

@MainActor
public final class TypeTool: Tool, SnapFeedbackProviding {
    public let id: ToolID = .text
    /// Drags shorter than this (view points) are clicks.
    static let dragThreshold: CGFloat = 4

    private var downDoc: CGPoint?
    private var downView: CGPoint = .zero
    private var currentDoc: CGPoint = .zero
    private var isDragging = false
    private var snapper: Snapper?
    public private(set) var snapFeedback: SnapFeedback?
    /// The context hosting the inline editor, so the open edit counts as this tool's pending state:
    /// undo cancels it, and switching tools, saving or other commands commit it first.
    private weak var editingHost: (any TextEditingState)?

    public init() {}

    /// A press in progress, or an inline edit that hasn't been committed yet.
    public var hasPendingState: Bool { downDoc != nil || editingHost?.textEditingLayerID != nil }

    public func cursor(_ ctx: any ToolContext) -> ToolCursor { .text }

    public func activate(_ ctx: any ToolContext) {
        editingHost = ctx as? any TextEditingState
    }

    public func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        editingHost = ctx as? any TextEditingState
        // A click outside the open editor commits it before anything else changes the document. Otherwise
        // the next text layer would be inserted first and swept into the old edit's history step.
        if let host = editingHost, host.textEditingLayerID != nil { host.endTextEditing(commit: true) }
        downDoc = e.location
        downView = e.viewLocation
        currentDoc = e.location
        isDragging = false
        snapper = ctx.makeSnapper()
        snapFeedback = nil
    }

    public func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard let start = downDoc else { return }
        currentDoc = e.location
        if !isDragging, (e.viewLocation - downView).length >= Self.dragThreshold {
            isDragging = true
            // A paragraph box starts on a guide or edge when the press was near one.
            if let snapper, !e.modifiers.disablesSnapping { downDoc = snapper.snap(start, zoom: ctx.viewport.zoom) }
        }
        guard isDragging else { return }
        if let snapper {
            if !e.modifiers.disablesSnapping { currentDoc = snapper.snap(currentDoc, zoom: ctx.viewport.zoom) }
            snapFeedback = snapper.feedback(forPoint: currentDoc)
        }
        ctx.invalidateOverlay()
    }

    public func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard downDoc != nil else { return }
        if isDragging { mouseDragged(e, ctx) } else { currentDoc = e.location }
        guard let start = downDoc else { return }
        defer { downDoc = nil; isDragging = false; snapper = nil; snapFeedback = nil; ctx.invalidateOverlay() }
        if isDragging {
            let box = Self.boxRect(start, currentDoc)
            if box.width >= 1, box.height >= 1 {
                createText(at: box.origin, box: box.size, ctx)
                return
            }
        }
        if let (layerID, index) = Self.hitTextLayer(at: start, in: ctx.document, zoom: ctx.viewport.zoom) {
            edit(layerID, caret: index, ctx)
            return
        }
        // Point text: the click marks the first baseline.
        var probe = Self.newContent(ctx)
        probe.origin = .zero
        let baseline = TextLayout.firstBaselineOffset(for: probe)
        createText(at: CGPoint(x: start.x, y: start.y - baseline), box: nil, ctx)
    }

    public func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        if key == .escape, downDoc != nil {
            downDoc = nil; isDragging = false; snapper = nil; snapFeedback = nil
            ctx.invalidateOverlay()
            return true
        }
        return false
    }

    /// Commits the open inline edit (a press without a release has nothing to commit).
    public func commitPending(_ ctx: any ToolContext) {
        downDoc = nil; isDragging = false; snapper = nil; snapFeedback = nil
        (ctx as? any TextEditingState)?.endTextEditing(commit: true)
        ctx.invalidateOverlay()
    }

    /// Drops a press and discards the open inline edit, like Escape.
    public func cancelPending(_ ctx: any ToolContext) {
        downDoc = nil; isDragging = false; snapper = nil; snapFeedback = nil
        (ctx as? any TextEditingState)?.endTextEditing(commit: false)
        ctx.invalidateOverlay()
    }

    public func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        var items: [OverlayItem] = []
        if let start = downDoc, isDragging {
            let box = Self.boxRect(start, currentDoc)
            items.append(.rect(box, .dashed))
            items.append(.label("W: \(Int(box.width.rounded())) px  H: \(Int(box.height.rounded())) px", at: CGPoint(x: box.maxX, y: box.maxY)))
        }
        if let id = (ctx as? any TextEditingState)?.textEditingLayerID,
           let layer = ctx.document.layer(id), case .text(let t, _) = layer.content, t.boxSize != nil {
            // Only paragraph text has a resizable frame. Point text uses the inline editor's caret.
            items.append(.path(TextRenderer.framePath(of: t), .dashed))
            items.append(.handles(TextBoxGeometry.handles(of: t)))
        }
        return items
    }

    // MARK: Actions

    /// The default content for a new text layer from the current options and foreground color.
    static func newContent(_ ctx: any ToolContext) -> TextContent {
        let o = ctx.options.vector
        let size = TypeSizing.newTextSize(o, canvas: ctx.document.size)
        var t = TextContent(string: "", fontName: o.fontName, fontSize: size, color: ctx.foregroundColor,
                            alignment: o.textAlignment)
        t.antialiased = o.textAntialiased
        return t
    }

    private func createText(at origin: CGPoint, box: CGSize?, _ ctx: any ToolContext) {
        var content = Self.newContent(ctx)
        content.origin = origin
        content.boxSize = box
        let layer = Layer(name: "Text", content: .text(content, rendered: TextRenderer.render(content, colorSpace: ctx.document.colorSpace,
                                                                                format: ctx.document.pixelFormat)))
        let active = ctx.document.activeLayerID
        ctx.document.insertNewContent(layer, above: active)
        ctx.document.setActiveLayer(layer.id)
        // No history step yet: the inline editor commits "Type Layer" (or drops the layer if left empty).
        TextEditingHints.caretIndex[layer.id] = 0
        ctx.beginTextEditing(layerID: layer.id)
        ctx.invalidateOverlay()
    }

    private func edit(_ id: LayerID, caret: Int, _ ctx: any ToolContext) {
        guard let layer = ctx.document.layer(id) else { return }
        if layer.locks.contains(.pixels) {
            ctx.showMessage("“\(layer.name)” is locked.")
            return
        }
        if ctx.document.activeLayerID != id { ctx.document.setActiveLayer(id) }
        TextEditingHints.caretIndex[id] = caret
        ctx.beginTextEditing(layerID: id)
        ctx.invalidateOverlay()
    }

    // MARK: Geometry

    static func boxRect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x).rounded(), y: min(a.y, b.y).rounded(),
               width: abs(b.x - a.x).rounded(), height: abs(b.y - a.y).rounded())
    }

    /// Topmost visible text layer whose frame contains `p`, with the caret index there.
    static func hitTextLayer(at p: CGPoint, in document: Document, zoom: Double) -> (LayerID, Int)? {
        let tolerance = CGFloat(4 / max(zoom, 0.01))
        for layer in document.allLayers.reversed() {
            guard case .text(let t, _) = layer.content, document.isEffectivelyVisible(layer.id) else { continue }
            if let i = TextRenderer.characterIndex(in: t, at: p, tolerance: tolerance) { return (layer.id, i) }
        }
        return nil
    }
}
