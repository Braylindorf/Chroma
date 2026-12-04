import ChromaCore
import CoreGraphics

public extension ToolID {
    /// Why this tool can't be chosen in a document of `mode` and `depth`, or nil when it can. The palette, the
    /// shortcut keys and `EditorSession.setActiveTool` all ask this one function.
    func unavailableReason(mode: ColorMode, depth: BitDepth, exact16Reason: String? = nil) -> String? {
        if !isBuilt { return "\(displayName) isn't built yet." }
        if PathTools.contains(self) { return nil }
        if let exact16Reason {
            switch self {
            case .brush, .pencil, .eraser, .patternStamp, .gradient, .paintBucket, .backgroundEraser, .magicEraser: return nil
            case .dodge, .burn, .sponge, .cloneStamp, .blur, .sharpen: return nil
            case .healingBrush, .spotHealing, .smudge, .mixerBrush: return nil
            case .redEye, .colorReplacement: break
            case .move: return nil
            case .crop, .perspectiveCrop, .colorSampler, .eyedropper: return nil
            case .artboard, .slice, .sliceSelect: return nil
            case .text, .rectangle, .ellipse, .polygon, .line: return nil
            case .hand, .zoom, .rotateView, .rectangularMarquee, .ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee,
                 .lasso, .polygonalLasso, .ruler, .magicWand, .quickSelection, .selectionBrush, .magneticLasso,
                 .objectSelection, .remove, .patch, .contentAwareMove: return nil
            default: return exact16Reason
            }
        }
        if mode == .grayscale || mode == .bitmap {
            switch self {
            case .redEye, .colorReplacement: return "\(displayName) requires a color document."
            default: break
            }
        }
        guard mode == .cmyk else { return nil }
        guard depth == .eight || depth == .sixteen else { return "CMYK requires 8 or 16 bits per channel." }
        switch self {
        case .brush, .pencil, .eraser, .eyedropper, .paintBucket, .move, .hand, .zoom, .rotateView,
             .rectangularMarquee, .ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee,
             .lasso, .polygonalLasso, .magneticLasso, .selectionBrush, .objectSelection: return nil
        case .remove, .patch, .contentAwareMove: return "\(displayName) requires a non-CMYK document."
        case .crop: return InkOperation.crop.reason(mode: mode, depth: depth)
        // Annotation tools only mark up the document; samplers read real inks (`Document.mergedInks`).
        case .colorSampler, .ruler, .slice, .sliceSelect: return nil
        case .artboard: return "Artboards require an RGB-backed document."
        default: return "\(displayName) has no native CMYK implementation."
        }
    }
}

public extension ToolFactory {
    static func makeCMYK(_ id: ToolID) -> any Tool {
        if PathTools.contains(id) { return make(id) }
        return switch id {
        case .brush, .pencil, .eraser: CMYKBrush(id)
        case .eyedropper: CMYKEyedropper()
        case .paintBucket: CMYKBucket()
        case .move, .hand, .zoom, .rotateView, .rectangularMarquee, .ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee,
             .lasso, .polygonalLasso, .magneticLasso, .selectionBrush, .objectSelection: make(id)
        case .crop, .colorSampler, .ruler, .slice, .sliceSelect: make(id)
        case .remove, .patch, .contentAwareMove: UnavailableInkTool(id)
        default: UnavailableInkTool(id)
        }
    }
}

@MainActor private final class UnavailableInkTool: Tool {
    let id: ToolID
    init(_ id: ToolID) { self.id = id }
    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        ctx.showMessage(id.unavailableReason(mode: .cmyk, depth: ctx.document.bitDepth) ?? "Unavailable in CMYK.")
    }
}
