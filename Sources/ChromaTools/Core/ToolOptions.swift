// CONTRACT. Each tool family owns its own options struct in its own folder.

/// Settings for every tool, shown in the options bar. Held by the app, not the document, and not saved
/// to disk; a CMYK session keeps its own copy.
public struct ToolOptions: Sendable, Equatable {
    public var paint = PaintOptions()
    public var selection = SelectionOptions()
    public var vector = VectorOptions()
    public var annotation = AnnotationOptions()
    public var path = PathOptions()
    public var contentAware = ContentAwareOptions()
    public var artboard = ArtboardOptions()
    public init() {}
}
