@MainActor
public enum PaintTools {
    /// Creates a tool from the paint family.
    public static func make(_ id: ToolID) -> (any Tool)? {
        switch id {
        case .brush, .pencil, .eraser, .cloneStamp, .spotHealing, .blur, .sharpen, .smudge, .dodge, .burn, .sponge:
            BrushTool(id: id)
        case .mixerBrush, .healingBrush, .patternStamp, .colorReplacement, .backgroundEraser:
            BrushTool(id: id)
        case .redEye, .magicEraser:
            AreaRetouchTool(id: id)
        case .gradient: GradientTool()
        case .paintBucket: PaintBucket()
        case .eyedropper: Eyedropper()
        default: nil
        }
    }

    /// The per-document load displayed by the Mixer Brush options.
    public static func mixerBrushLoad(in ctx: any ToolContext) -> MixerBrushLoad? {
        (ctx.tool(for: .mixerBrush) as? BrushTool)?.mixerLoad
    }

    /// Sets the brush to the foreground color or cleans it without changing the document.
    public static func setMixerBrushLoad(in ctx: any ToolContext, clean: Bool) {
        guard let tool = ctx.tool(for: .mixerBrush) as? BrushTool else { return }
        tool.resolvePendingPaint(ctx, includeInProgress: true)
        tool.mixerLoad?.source = clean ? .pigment(.zero) : .foreground
        if clean { tool.mixerLoad?.pickup = .zero }
    }
}
