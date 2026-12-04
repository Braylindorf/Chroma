import ChromaCore
import CoreGraphics

extension PathOps {
    /// Geometry facts for Make Shape. Capture these when the active path changes, independently of shape options.
    package struct ShapeAvailability: Equatable {
        /// Why no command can draw with the path (nil: one can).
        package let pathReason: String?
        private let canFill: Bool
        private let canStroke: Bool
        private let canStrokeInside: Bool

        package init(path: VectorPath?, canvas: IntRect = .zero) {
            self.init(path: path, outline: path.flatMap { CubicOutline(subpaths: $0.subpaths) }, canvas: canvas)
        }

        fileprivate init(path: VectorPath?, outline: CubicOutline?, canvas: IntRect) {
            guard let path, !path.isEmpty else {
                pathReason = "Draw or select a path first."
                canFill = false
                canStroke = false
                canStrokeInside = false
                return
            }
            guard let outline else {
                pathReason = "The path is too complex or contains coordinates outside the supported range."
                canFill = false
                canStroke = false
                canStrokeInside = false
                return
            }
            pathReason = nil
            let domain = path.startsFilled ? canvas.cgRect : nil
            let geometry = outline.drawing(initialFill: domain)
            if outline.usesBooleanGeometry || domain != nil {
                canFill = !geometry.isEmpty
                canStroke = canFill
                canStrokeInside = canFill
                return
            }
            let bounds = geometry.boundingBoxOfPath
            canFill = outline.subpaths.contains(where: Self.enclosesArea)
            canStroke = bounds.width > 0 || bounds.height > 0
            let open = CubicOutline.cgPath(for: outline.subpaths.filter { !$0.isClosed }).boundingBoxOfPath
            canStrokeInside = open.width > 0 || open.height > 0
                || outline.subpaths.contains { $0.isClosed && Self.enclosesArea($0) }
        }

        /// Whether the contour leaves the line through its first anchor and the point farthest from it. The path
        /// changes with every edit, so this reads each point twice rather than resolving how the contour crosses itself.
        private static func enclosesArea(_ contour: Subpath) -> Bool {
            guard contour.anchors.count > 1, let start = contour.anchors.first?.point else { return false }
            let last = contour.anchors.count - 1
            let offsets = contour.anchors.enumerated().lazy.flatMap { i, anchor in
                // The outer handles of an open contour draw nothing.
                [anchor.point, i == 0 && !contour.isClosed ? anchor.point : anchor.inHandle,
                 i == last && !contour.isClosed ? anchor.point : anchor.outHandle]
            }.map { CGPoint(x: $0.x - start.x, y: $0.y - start.y) }
            let far = offsets.max { hypot($0.x, $0.y) < hypot($1.x, $1.y) } ?? .zero
            let length = hypot(far.x, far.y)
            return length > 0 && offsets.contains { abs($0.x * far.y - $0.y * far.x) / length > 1e-6 }
        }

        static let paintReason = "Choose a visible fill or stroke that draws on this path."

        /// Why a document can't hold shape layers (nil: it can).
        package static func modeReason(mode: ColorMode, depth: BitDepth) -> String? {
            if mode == .cmyk { return "Shape layers are unavailable in native CMYK." }
            return mode.supportedDepths.contains(depth) ? nil : "Shape layers are unavailable at this channel depth."
        }

        private static func fills(_ options: VectorOptions, foreground: RGBA) -> Bool {
            options.fillEnabled && (options.fillColor ?? foreground).a > 0
        }

        private static func strokes(_ options: VectorOptions) -> Bool {
            options.strokeEnabled && options.strokeColor.a > 0 && options.strokeWidth.isFinite && options.strokeWidth > 0
        }

        /// Whether a new shape would have a visible fill or stroke.
        static func paints(_ options: VectorOptions, foreground: RGBA) -> Bool {
            fills(options, foreground: foreground) || strokes(options)
        }

        package func reason(mode: ColorMode, depth: BitDepth, options: VectorOptions, foreground: RGBA) -> String? {
            if let reason = pathReason ?? Self.modeReason(mode: mode, depth: depth) { return reason }
            let fills = canFill && Self.fills(options, foreground: foreground)
            let strokes = (options.strokeAlignment == .inside ? canStrokeInside : canStroke) && Self.strokes(options)
            return fills || strokes ? nil : Self.paintReason
        }
    }

    /// Creates a shape above the active layer, or inside an active artboard. The source path stays active.
    @MainActor public static func makeShape(in ctx: any ToolContext) {
        ctx.finishReleasedPaint()
        let path = ctx.document.activePath
        let outline = path.flatMap { CubicOutline(subpaths: $0.subpaths) }
        let availability = ShapeAvailability(path: path, outline: outline, canvas: ctx.document.bounds)
        let options = ctx.options.vector
        let foreground = ctx.foregroundColor
        if let reason = availability.reason(mode: ctx.document.colorMode, depth: ctx.document.bitDepth,
                                            options: options, foreground: foreground) {
            ctx.showMessage(reason)
            return
        }
        guard let outline else { return }
        var shape = options.styledShape(.cubicPath(outline), rect: .zero, document: ctx.document, foreground: foreground)
        if path?.startsFilled == true { shape.initialPathFillBounds = ctx.document.bounds.cgRect }
        let raster = ShapeRenderer.render(shape, colorSpace: ctx.document.colorSpace, format: ctx.document.pixelFormat)
        guard let bounds = raster.contentBounds() else {
            ctx.showMessage("The path produces no drawable shape at these settings.")
            return
        }
        insertShape(shape, raster, in: &ctx.document)
        if let color = [shape.fill, shape.stroke].compactMap({ $0 }).first(where: { $0.a > 0 }) {
            ctx.commit("Make Shape", painting: .color(color))
        } else {
            ctx.commit("Make Shape")
        }
        ctx.invalidate(bounds)
    }

    /// Adds a shape layer beside the active layer, or inside an active artboard, and selects it.
    @discardableResult
    static func insertShape(_ shape: ShapeContent, _ raster: RasterContent, in document: inout Document) -> Layer {
        let layer = Layer(name: document.nextLayerName(prefix: "Shape"), content: .shape(shape, rendered: raster))
        document.insertNewContent(layer, above: document.activeLayerID)
        document.setActiveLayer(layer.id)
        return layer
    }
}
