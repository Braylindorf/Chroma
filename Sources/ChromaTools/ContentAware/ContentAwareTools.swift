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

    /// Applies Edit ▸ Fill ▸ Content-Aware without changing the active tool.
    public static func fillSelection(in ctx: any ToolContext) {
        if ctx.document.colorMode == .cmyk {
            ctx.showMessage(ContentAwareError.unavailable.localizedDescription)
            return
        }
        (ctx.tool(for: .remove) as? RemoveTool)?.fillSelection(ctx)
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
