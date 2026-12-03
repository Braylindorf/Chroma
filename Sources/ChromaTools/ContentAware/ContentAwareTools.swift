import ChromaCore
import Foundation

/// Remove, Patch and Content-Aware Move synthesize pixels from the surrounding image.
@MainActor
public enum ContentAwareTools {
    /// Creates a tool in the content-aware family, or nil for other tools.
    public static func make(_ id: ToolID) -> (any Tool)? {
        switch id {
        case .remove: RemoveTool()
        case .patch, .contentAwareMove: ContentAwareDragTool(id)
        default: nil
        }
    }

    /// Explains why the active target cannot take a Content-Aware Fill, independent of whether there is a selection.
    public static func fillTargetUnavailableReason(in document: Document, target: PaintTarget) -> String? {
        if document.colorMode == .cmyk { return "Content-Aware Fill requires a non-CMYK document." }
        let layer = document.activeLayer
        if target == .mask, layer?.mask == nil { return "Select a layer mask first." }
        return PaintDestination.unavailableReason(in: document, layer: layer, isMask: target == .mask,
                                                  paintBounds: PaintDestination.paintBounds(in: document), allowsExact16: true)
    }

    /// Explains why Content-Aware Fill cannot run for the current selection and paint target.
    public static func fillUnavailableReason(in document: Document, target: PaintTarget) -> String? {
        if let reason = fillTargetUnavailableReason(in: document, target: target) { return reason }
        return document.selection?.isEmpty == false ? nil : "Make a selection to fill."
    }

    /// Applies Edit ▸ Fill ▸ Content-Aware to the current paint target without changing the active tool.
    public static func fillSelection(in ctx: any ToolContext, sampleAllLayers: Bool = false,
                                     opacity: Float = 1, blendMode: BlendMode = .normal) {
        guard opacity > 0 else { return }
        if let reason = fillUnavailableReason(in: ctx.document, target: ctx.paintTarget) {
            ctx.showMessage(reason)
            return
        }
        (ctx.tool(for: .remove) as? RemoveTool)?.fillSelection(ctx, sampleAllLayers: sampleAllLayers,
                                                              opacity: min(opacity, 1), blendMode: blendMode)
    }

    /// Interrupts active synthesis, including Edit ▸ Fill while another tool is selected.
    @discardableResult
    public static func cancelFill(in ctx: any ToolContext) -> Bool {
        for id in [ToolID.remove, .patch, .contentAwareMove] {
            if let tool = ctx.pendingTool(for: id) as? ContentAwareTool, tool.isFilling {
                tool.cancelPending(ctx)
                return true
            }
        }
        return false
    }
}

/// Settings for Remove, Patch and Content-Aware Move.
public struct ContentAwareOptions: Sendable, Equatable {
    public enum PatchMode: String, CaseIterable, Sendable { case normal = "Normal", contentAware = "Content-Aware" }
    public enum PatchDirection: String, CaseIterable, Sendable { case source = "Source", destination = "Destination" }
    public enum MoveMode: String, CaseIterable, Sendable { case move = "Move", extend = "Extend" }

    public var removeDiameter: Double = 30
    public var removeAfterEachStroke = true
    public var removeSampleAllLayers = false
    public var patchMode = PatchMode.normal
    public var patchDirection = PatchDirection.source
    public var patchTransparent = false
    public var patchSampleAllLayers = false
    public var moveMode = MoveMode.move
    public var moveSampleAllLayers = false
    public var transformOnDrop = false
    public var structure: Double = 4
    public var color: Double = 3

    public init() {}
}
