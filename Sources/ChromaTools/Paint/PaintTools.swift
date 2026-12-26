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

    /// A metadata change can invalidate worker snapshots without ending unrelated live edits.
    package static func finishSubmittedPaint(_ tool: any Tool, in ctx: any ToolContext) {
        if let remove = tool as? RemoveTool {
            remove.finishSubmittedStrokes(ctx)
        } else if let fill = tool as? ContentAwareTool, fill.isFilling {
            fill.resolvePendingBeforeCommand(removing: [], ctx)
        } else if let brush = tool as? BrushTool {
            brush.finishSubmittedPaint(ctx)
        } else if tool.id != .eyedropper {
            tool.resolvePendingPaint(ctx, includeInProgress: tool is AreaRetouchTool)
        }
    }

    /// Puts the colors the Eyedropper has been asked for in their swatches. Waits for a sample that is still being read.
    package static func finishColorSamples(in ctx: any ToolContext) {
        (ctx.pendingTool(for: .eyedropper) as? Eyedropper)?.finishSamples(ctx)
    }

    /// The same for the foreground ink of a native-ink document, whose swatches are its own.
    package static func finishForegroundInkSample(in ctx: any ToolContext) {
        (ctx.pendingTool(for: .eyedropper) as? CMYKEyedropper)?.finishForegroundSample(ctx)
    }

    package static func groupDisclosureDidChange(from revision: UInt64, in ctx: any ToolContext) {
        (ctx.pendingTool(for: .remove) as? RemoveTool)?.groupDisclosureDidChange(from: revision, in: ctx)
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
