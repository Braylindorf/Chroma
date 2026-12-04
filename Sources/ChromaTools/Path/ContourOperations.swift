// Path Selection's contour commands: how the selected contours combine with those before them, and Merge.
import ChromaCore
import CoreGraphics

public extension PathOperation {
    /// In the order the options bar shows them.
    static let choices: [PathOperation] = [.combine, .subtract, .intersect, .exclude]

    var title: String {
        switch self {
        case .combine: "Combine"
        case .subtract: "Subtract"
        case .intersect: "Intersect"
        case .exclude: "Exclude"
        }
    }
}

/// The contours Path Selection edits: the selected path's or vector mask's, or the active curved shape layer's as they are stored.
struct PathContours: Equatable {
    let subpaths: [Subpath]
    /// Whether the area starts filled. Nil when that follows from the first contour: it does when that one subtracts.
    let initialFill: Bool?
    /// What bounds an area that starts filled.
    let canvas: CGRect

    var startsFilled: Bool { initialFill ?? (subpaths.first?.operation == .subtract) }

    init?(in document: Document) {
        if let path = document.activePath {
            subpaths = path.subpaths
            initialFill = path.initialFill
            canvas = document.bounds.cgRect
        } else if document.shownPathID == nil, let shape = document.activeLayer?.shapeContent, case .cubicPath(let outline) = shape.kind {
            subpaths = outline.subpaths
            initialFill = shape.initialPathFillBounds != nil
            canvas = shape.initialPathFillBounds ?? .zero
        } else { return nil }
    }
}

/// The last Merge worked out, so the options bar and the command share one.
@MainActor final class ContourMerge {
    private var last: (contours: PathContours, result: MergedContours)?

    func result(of contours: PathContours) -> MergedContours {
        if let last, last.contours == contours { return last.result }
        let result = MergedContours(contours.subpaths, startsFilled: contours.startsFilled, canvas: contours.canvas)
        last = (contours, result)
        return result
    }
}

extension MergedContours {
    /// Why Merge can't run (nil: it can).
    var reason: String? {
        switch self {
        case .contours: nil
        case .unchanged: "The contours are already merged."
        case .empty: "The contours fill no area."
        case .tooComplex: ShapeOutlineEditor.unsupported
        }
    }
}

public extension PathTools {
    /// Contours selected with `tool`, if it is Path Selection: their positions in the active path or shape.
    @MainActor static func selectedContours(with tool: any Tool, in ctx: any ToolContext) -> Set<Int> {
        (tool as? PathEditingTool)?.selectedContours(ctx) ?? []
    }

    /// Why no contour can change (nil: one can).
    @MainActor static func contourReason(in document: Document) -> String? {
        guard let contours = PathContours(in: document), contours.subpaths.contains(where: { !$0.anchors.isEmpty }) else {
            return "Draw or select a path first."
        }
        if document.isVectorMaskActive { return VectorMaskOutlineEditor.reason(document) }
        guard document.shownPathID == nil, let layer = document.activeLayerID else { return nil }
        return ShapeOutlineEditor.reason(editing: layer, in: document)
    }

    /// Why the selected contours can't take an operation (nil: they can).
    @MainActor static func operationReason(in document: Document, selected: Set<Int>) -> String? {
        if let reason = contourReason(in: document) { return reason }
        guard let contours = PathContours(in: document)?.subpaths, !selected.isEmpty, selected.allSatisfy(contours.indices.contains) else {
            return "Click a contour to select it first."
        }
        // Only contours within these limits can have operations.
        return CubicOutline(subpaths: contours) == nil ? ShapeOutlineEditor.unsupported : nil
    }

    /// The operation the selected contours share, or nil.
    static func operation(in document: Document, selected: Set<Int>) -> PathOperation? {
        guard let operations = PathContours(in: document)?.subpaths.operations else { return nil }
        let shared = Set(selected.filter(operations.indices.contains).map { operations[$0] })
        return shared.count == 1 ? shared.first : nil
    }

    /// What an operation does to the selected contours. The first contour has no contour before it.
    static func help(for operation: PathOperation, in document: Document, selected: Set<Int>) -> String {
        let help = switch operation {
        case .combine: "Add the selected contours to the area before them"
        case .subtract: "Cut the selected contours out of the area before them"
        case .intersect: "Keep the area before the selected contours only where they overlap it"
        case .exclude: "Fill the selected contours and the area before them except where they overlap"
        }
        guard selected.contains(0), let contours = PathContours(in: document) else { return help }
        switch (operation, contours.initialFill ?? (operation == .subtract)) {
        case (.subtract, true): return help + ". The first contour is cut out of the whole canvas."
        case (.subtract, false), (.intersect, false): return help + ". The first contour has nothing before it, so it fills nothing."
        default: return help
        }
    }

    @MainActor static func setOperation(_ operation: PathOperation, in ctx: any ToolContext) {
        (ctx.tool(for: .pathSelection) as? PathEditingTool)?.setOperation(operation, ctx)
    }

    /// Why the contours can't merge (nil: they can).
    @MainActor static func mergeReason(in ctx: any ToolContext) -> String? {
        if let reason = contourReason(in: ctx.document) { return reason }
        guard let contours = PathContours(in: ctx.document) else { return nil }
        return (ctx.tool(for: .pathSelection) as? PathEditingTool)?.merge.result(of: contours).reason
    }

    @MainActor static func mergeContours(in ctx: any ToolContext) {
        (ctx.tool(for: .pathSelection) as? PathEditingTool)?.mergeContours(ctx)
    }
}
