import ChromaCore

/// User intent at pointer-down. Each tool reads pixels from the identified document layer.
public final class CanvasGestureInput: Sendable {
    public let tool: ToolID
    public let layer: LayerID?
    public let target: PaintTarget
    let maskIdentity: UInt64?
    let options: ToolOptions
    public let selection: Selection?
    let ink: PaintInk
    let eraserInk: PaintInk?
    let foreground, background: RGBA
    let format: CMYKFormat
    let profile: CMYKProfile?
    let zoom: Double
    let snapper: Snapper?

    @MainActor public init(tool: ToolID, format: CMYKFormat, context: any ToolContext) {
        let doc = context.document
        self.tool = tool
        layer = doc.activeLayerID
        target = context.paintTarget
        maskIdentity = doc.activeLayer?.mask?.identity
        options = context.options
        selection = doc.selection
        ink = context.paintInk(format: format)
        eraserInk = tool == .eraser && target == .pixels ? context.paintInk(format: format, background: true) : nil
        foreground = context.foregroundColor
        background = context.backgroundColor
        self.format = format
        profile = doc.cmykProfile
        zoom = context.viewport.zoom
        snapper = tool == .rectangularMarquee || tool == .ellipticalMarquee ? context.makeSnapper() : nil
    }

    /// A deleted layer, replaced mask or converted document cannot receive an old gesture.
    public func isValid(in document: Document) -> Bool {
        guard document.inkFormat == format, document.cmykProfile?.digest == profile?.digest else { return false }
        guard let layer else { return true }
        guard let destination = document.layer(layer) else { return false }
        return target != .mask || (maskIdentity != nil && maskIdentity == destination.mask?.identity)
    }
}

extension ToolEvent {
    func inputDocument(_ doc: Document) -> Document {
        guard let input else { return doc }
        var projected = doc
        projected.activeLayerID = input.layer
        projected.selection = input.selection
        return projected
    }
}
