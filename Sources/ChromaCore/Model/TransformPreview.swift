import CoreGraphics
import simd

/// An immutable, display-only Free Transform sample. The editor keeps the source document
/// available for history and runs the final resampler only when the gesture is accepted.
public struct TransformPreview: Sendable {
    public struct Source: Sendable {
        public let id = Revision.next()
        public let layerID: LayerID
        public let raster: RasterContent
        public let bounds: IntRect
        public let remainder: RasterContent?
        public let selection: Selection?
        /// Vector geometry from the same snapshot as the raster cache.
        public let vectorContent: LayerContent?
        public let linkedMaskBounds: IntRect?
        package var linkedMaskAdjustments = MaskAdjustments.standard
        fileprivate var linkedMaskDrawingBounds: IntRect? { linkedMaskBounds.map(linkedMaskAdjustments.expanded) }
        package var linkedVectorMaskOutline: (bounds: IntRect, adjustments: MaskAdjustments)?
        fileprivate var linkedVectorMaskBounds: IntRect? {
            linkedVectorMaskOutline.map { $0.adjustments.expanded($0.bounds) }
        }

        public init(layerID: LayerID, raster: RasterContent, bounds: IntRect,
                    remainder: RasterContent?, selection: Selection?, vectorContent: LayerContent? = nil,
                    linkedMaskBounds: IntRect? = nil) {
            self.layerID = layerID
            self.raster = raster
            self.bounds = bounds
            self.remainder = remainder
            self.selection = selection
            self.vectorContent = vectorContent
            self.linkedMaskBounds = linkedMaskBounds
        }
    }

    public private(set) var revision = Revision.next()
    public let source: Source
    public let quad: [CGPoint]
    public let inverse: simd_double3x3
    /// Document-space transform for vector geometry and linked patterns.
    public let vectorAffine: CGAffineTransform?
    /// A flip can move a linked pattern while the layer itself keeps its stored pixels.
    package let preservesVectorPixels: Bool
    package var drawingAffine: CGAffineTransform? { preservesVectorPixels ? nil : vectorAffine }
    public private(set) var bounds: IntRect
    public let linkedMaskBounds: IntRect?
    /// Settings after placement. The raw destination remains available for fill alignment.
    package private(set) var linkedMaskAdjustments = MaskAdjustments.standard
    package var linkedMaskDrawingBounds: IntRect? { linkedMaskBounds.map(linkedMaskAdjustments.expanded) }
    public let nearest: Bool
    public let isIdentity: Bool
    package private(set) var additionalLayers: [TransformPreview] = []
    /// The point the box turns about, in the document. It is drawn with the handles.
    public private(set) var referencePoint: CGPoint?
    /// Where the pixels go when the box is bent. `inverse` then only undoes what comes after the bend.
    package private(set) var warp: WarpSurface?
    /// The grid that is drawn for the box's frame while it is being bent.
    package private(set) var grid: WarpSurface?
    /// Whether the frame, its handles and the reference point are drawn. They go once the transform is being applied.
    package private(set) var showsHandles = true

    public init(source: Source, quad: [CGPoint], inverse: simd_double3x3, bounds: IntRect,
                linkedMaskBounds: IntRect?, nearest: Bool, isIdentity: Bool, vectorAffine: CGAffineTransform? = nil,
                preservesVectorPixels: Bool = false) {
        self.source = source
        self.quad = quad
        self.inverse = inverse
        self.vectorAffine = vectorAffine
        self.preservesVectorPixels = preservesVectorPixels
        self.bounds = bounds
        self.linkedMaskBounds = linkedMaskBounds
        self.nearest = nearest
        self.isIdentity = isIdentity
    }

    /// Keeps the primary sample's identity and quad for the canvas and gesture.
    package func includingLayers(_ layers: [Self]) -> Self {
        var result = self
        result.additionalLayers = layers
        return result
    }

    /// The same sample with its reference point elsewhere. The pixels don't change.
    package func movingReferencePoint(to point: CGPoint) -> Self {
        var result = self
        result.referencePoint = point
        result.revision = Revision.next()
        return result
    }

    /// The same sample bent.
    package func warped(by surface: WarpSurface?) -> Self {
        var result = self
        result.warp = surface
        return result
    }

    /// The same sample showing a grid instead of the box.
    package func showing(grid: WarpSurface?) -> Self {
        var result = self
        result.grid = grid
        result.revision = Revision.next()
        return result
    }

    /// The same sample without its handles, for while its pixels are made.
    package func hidingHandles() -> Self {
        var result = self
        result.showsHandles = false
        result.revision = Revision.next()
        return result
    }

    package func adjustingLinkedMask(_ settings: MaskAdjustments) -> Self {
        var result = self
        result.linkedMaskAdjustments = settings
        return result
    }

    package private(set) var vectorMaskDrawingBounds: IntRect?

    package func includingVectorMaskBounds(_ rect: IntRect?) -> Self {
        var result = self
        result.vectorMaskDrawingBounds = rect
        return result
    }

    package var displayBounds: IntRect {
        additionalLayers.reduce(bounds.union(linkedMaskDrawingBounds ?? .zero).union(vectorMaskDrawingBounds ?? .zero)) {
            $0.union($1.bounds).union($1.linkedMaskDrawingBounds ?? .zero).union($1.vectorMaskDrawingBounds ?? .zero)
        }
    }

    /// Expands display damage for vector ink beyond the stored raster. The gesture's quad
    /// and sample revision still identify the same interaction and presented handles.
    package func includingDrawingBounds(_ drawingBounds: IntRect) -> Self {
        var result = self
        result.bounds = bounds.union(drawingBounds)
        return result
    }

    /// The rotation control sits a fixed number of view points beyond the top edge.
    public static func rotationHandle(for quad: [CGPoint], zoom: Double) -> CGPoint {
        guard quad.count == 4 else { return .zero }
        let top = simd_double2((quad[0].x + quad[1].x) / 2, (quad[0].y + quad[1].y) / 2)
        let bottom = simd_double2((quad[2].x + quad[3].x) / 2, (quad[2].y + quad[3].y) / 2)
        let outside = top - bottom
        let handle = top + outside * (24 / (zoom * max(simd_length(outside), 0.002)))
        return CGPoint(x: handle.x, y: handle.y)
    }

    /// The stationary remainder is identical across drag samples. On entering or leaving
    /// preview, the source region must also be replaced to show or remove the lifted hole.
    public var damage: IntRect {
        additionalLayers.reduce(source.bounds.union(source.linkedMaskDrawingBounds ?? .zero).union(source.linkedVectorMaskBounds ?? .zero).union(displayBounds)) {
            $0.union($1.source.bounds).union($1.source.linkedMaskDrawingBounds ?? .zero).union($1.source.linkedVectorMaskBounds ?? .zero)
        }
    }
}
