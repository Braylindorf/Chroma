import ChromaCore
import CoreGraphics

/// Tools that mark up the document without editing pixels: Color Sampler, Ruler, Slice and Slice Select.
/// Samplers and slices are document data (`Document.colorSamplers`, `Document.slices`); the canvas draws them
/// whatever tool is active. The ruler line is session state held by the Ruler tool.
@MainActor
public enum AnnotationTools {
    /// Creates a tool in the annotation family, or nil for other tools.
    public static func make(_ id: ToolID) -> (any Tool)? {
        switch id {
        case .colorSampler: ColorSamplerTool()
        case .ruler: RulerTool()
        case .slice: SliceTool()
        case .sliceSelect: SliceSelectTool()
        default: nil
        }
    }

    /// How close (view points) the pointer must be to grab a sampler, a ruler end or a slice handle.
    static let hitSlop: Double = 7

    /// Distance in view points between two document points.
    static func viewDistance(_ a: CGPoint, _ b: CGPoint, _ ctx: any ToolContext) -> Double {
        let t = ctx.viewport.transform(viewSize: ctx.viewSize)
        return Double(a.applying(t).distance(to: b.applying(t)))
    }
}

/// How the Slice tool shapes a new slice (the Style menu).
public enum SliceStyle: String, CaseIterable, Sendable {
    case normal, fixedRatio, fixedSize

    public var displayName: String {
        switch self {
        case .normal: "Normal"
        case .fixedRatio: "Fixed Aspect Ratio"
        case .fixedSize: "Fixed Size"
        }
    }
}

/// Options-bar settings for the annotation tools.
public struct AnnotationOptions: Sendable, Equatable {
    /// The Slice tool's style and its width and height (pixels for Fixed Size, a ratio for Fixed Aspect Ratio).
    public var sliceStyle: SliceStyle = .normal
    public var sliceWidth: Double = 1
    public var sliceHeight: Double = 1
    public var sliceFixedWidth: Double = 64
    public var sliceFixedHeight: Double = 64
    public init() {}
}
