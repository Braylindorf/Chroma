// CONTRACT.
import ChromaCore

@MainActor
public enum ToolFactory {
    /// Creates the tool for `id`. Each family's factory answers for its own tools.
    public static func make(_ id: ToolID) -> any Tool {
        PaintTools.make(id) ?? SelectionTools.make(id) ?? VectorTools.make(id) ?? AnnotationTools.make(id)
            ?? PathTools.make(id) ?? ContentAwareTools.make(id) ?? ArtboardTools.make(id)
            ?? PlaceholderTool(id: id)
    }
}

/// Stand-in for tools not built yet.
@MainActor
public final class PlaceholderTool: Tool {
    public let id: ToolID
    public init(id: ToolID) { self.id = id }
    public func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) { ctx.showMessage("\(id.displayName) isn't available yet.") }
}
