@MainActor
public enum VectorTools {
    /// Tools: text, rectangle, ellipse, polygon, line.
    public static func make(_ id: ToolID) -> (any Tool)? {
        switch id {
        case .text: TypeTool()
        case .rectangle, .ellipse, .polygon, .line: ShapeTool(id: id)
        default: nil
        }
    }
}
