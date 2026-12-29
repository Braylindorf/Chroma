import ChromaCore
import CoreGraphics

/// The default manipulation for a Free Transform gesture. Modifier chords still select their own manipulation.
public enum TransformMode: String, CaseIterable, Sendable {
    case scale, rotate, skew, distort, perspective, warp

    public var title: String { rawValue.capitalized }

    package var usesProjectiveCorners: Bool { self == .perspective || self == .distort }
}

/// A clockwise, counterclockwise or half turn in document space.
public enum LayerTurn: CaseIterable, Sendable {
    case half, clockwise90, counterClockwise90

    public var title: String {
        switch self {
        case .half: "Rotate 180°"
        case .clockwise90: "Rotate 90° Clockwise"
        case .counterClockwise90: "Rotate 90° Counter Clockwise"
        }
    }

    private var canvasRotation: CanvasRotation {
        switch self {
        case .half: .half
        case .clockwise90: .clockwise90
        case .counterClockwise90: .counterClockwise90
        }
    }

    func affine(in bounds: IntRect) -> CGAffineTransform {
        guard let turn = ImageOps.rotationGeometry(bounds.size, canvasRotation) else { return .identity }
        // Anchor the same integer center after swapping width and height. This avoids a pixel of drift
        // when the two dimensions have different parity.
        let x = bounds.x + bounds.width / 2 - turn.size.width / 2
        let y = bounds.y + bounds.height / 2 - turn.size.height / 2
        return CGAffineTransform(translationX: -Double(bounds.x), y: -Double(bounds.y))
            .concatenating(turn.transform)
            .concatenating(CGAffineTransform(translationX: Double(x), y: Double(y)))
    }

    func affine(for quad: [CGPoint]) -> CGAffineTransform {
        let bounds = boundingRect(quad)
        if quad.allSatisfy({ $0.x == $0.x.rounded() && $0.y == $0.y.rounded() }) {
            return affine(in: IntRect(enclosing: bounds))
        }
        return affine(around: bounds.midpoint)
    }

    /// The turn about any point, with no pixel grid to stay on.
    func affine(around center: CGPoint) -> CGAffineTransform {
        let size = IntSize(width: 1, height: 1)
        guard var turn = ImageOps.rotationGeometry(size, canvasRotation)?.transform else { return .identity }
        turn.tx = 0
        turn.ty = 0
        return CGAffineTransform(translationX: -center.x, y: -center.y)
            .concatenating(turn)
            .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
    }
}

/// The geometry and interpolation of a committed transform, with no reference to its source layer.
public struct TransformRepeat: Sendable {
    enum Geometry: Sendable {
        case turn(LayerTurn)
        case flip(horizontal: Bool)
        case affine(CGAffineTransform)
        case projective([CGPoint], offset: CGPoint)
    }

    let geometry: Geometry
    let interpolation: Interpolation
    /// The bend before it.
    private(set) var warp: Warp?

    public static func turn(_ turn: LayerTurn) -> Self {
        Self(geometry: .turn(turn), interpolation: .nearestNeighbor)
    }

    public static func flip(horizontal: Bool) -> Self {
        Self(geometry: .flip(horizontal: horizontal), interpolation: .nearestNeighbor)
    }

    init(geometry: Geometry, interpolation: Interpolation) {
        self.geometry = geometry
        self.interpolation = interpolation
    }

    init(source: CGRect, mapping: ImageMapping, interpolation: Interpolation) {
        let center = source.midpoint
        if let affine = mapping.affine {
            geometry = .affine(CGAffineTransform(translationX: center.x, y: center.y)
                .concatenating(affine)
                .concatenating(CGAffineTransform(translationX: -center.x, y: -center.y)))
        } else {
            let mappedCenter = mapping.point(center)
            let quad = source.corners.map {
                let point = mapping.point($0) - mappedCenter
                return CGPoint(x: point.x / Double(source.width), y: point.y / Double(source.height))
            }
            geometry = .projective(quad, offset: mappedCenter - center)
        }
        self.interpolation = interpolation
    }

    /// Whether it puts something in perspective, which not everything can take.
    public var isProjective: Bool { if case .projective = geometry { true } else { false } }

    /// Whether it bends what it moves.
    public var isWarp: Bool { warp != nil }

    func bending(_ warp: Warp, interpolation: Interpolation) -> Self {
        var result = Self(geometry: geometry, interpolation: interpolation)
        result.warp = warp
        return result
    }

    var target: TransformTarget {
        if isWarp { return .warp }
        return switch geometry {
        case .turn, .flip: .permutation
        case .affine: .interactive
        case .projective: .perspective
        }
    }

    func quad(in bounds: IntRect) -> [CGPoint] { quad(in: bounds.cgRect) { $0.affine(in: bounds) } }

    func quad(in bounds: CGRect, turning: (LayerTurn) -> CGAffineTransform) -> [CGPoint] {
        let center = bounds.midpoint
        switch geometry {
        case .turn(let turn):
            return bounds.corners.map { $0.applying(turning(turn)) }
        case .flip(let horizontal):
            return bounds.corners.map {
                CGPoint(x: horizontal ? 2 * center.x - $0.x : $0.x,
                        y: horizontal ? $0.y : 2 * center.y - $0.y)
            }
        case .affine(let affine):
            return bounds.corners.map { center + ($0 - center).applying(affine) }
        case .projective(let points, let offset):
            return points.map { center + offset + CGPoint(x: $0.x * Double(bounds.width), y: $0.y * Double(bounds.height)) }
        }
    }
}

enum TransformTarget {
    case interactive, perspective, warp, permutation, canvasFlip
    /// Move's whole-pixel placement of whole layers, in every color mode.
    case move

    init(_ mode: TransformMode?) {
        self = mode == .warp ? .warp : mode?.usesProjectiveCorners == true ? .perspective : .interactive
    }

    /// Returns a reason using only layer metadata. Tight pixel bounds are read when a transform opens.
    func reason(in doc: Document, hardSelection: Bool? = nil) -> String? {
        do {
            _ = try TransformLayers(doc, target: self, hardSelection: hardSelection)
            return nil
        } catch {
            return error.reason
        }
    }
}

func transformRasterBounds(_ raster: RasterContent) -> IntRect? {
    raster.surface.format == .rgba16u ? raster.planeBounds() : raster.contentBounds()
}

func transformBounds(_ layer: Layer, rasterBounds: (RasterContent) -> IntRect? = transformRasterBounds) -> IntRect? {
    if let raster = layer.raster, let bounds = rasterBounds(raster) { return bounds }
    let rect: CGRect
    switch layer.content {
    case .text(let text, _):
        let affine = CGAffineTransform(translationX: -text.origin.x, y: -text.origin.y)
            .concatenating(text.transform)
            .concatenating(CGAffineTransform(translationX: text.origin.x, y: text.origin.y))
        rect = TextRenderer.bounds(of: text).applying(affine)
    case .shape(let shape, _):
        rect = ShapeRenderer.path(of: shape).boundingBoxOfPath
    default:
        return nil
    }
    return !rect.isNull && !rect.isInfinite && !rect.isEmpty ? IntRect(enclosing: rect) : nil
}

extension ImageOps {
    /// Moves selected samples, or the whole layer and its linked mask, in native storage.
    static func permuteLayer(_ doc: Document, id: LayerID, with permutation: PixelPermutation,
                             selection: Selection?) -> Document? {
        let mapping = permutation.mapping
        var linkedMask: LayerMask?
        if selection == nil, let mask = doc.layer(id)?.mask, mask.isLinked {
            guard let mapped = permutation.mask(mask) else { return nil }
            linkedMask = mapped
        }
        var out = doc
        var valid = true
        out.updateLayer(id) { layer in
            if let selection {
                layer.withPixels { $0 = $0.permuting(selection, with: permutation) }
                layer.withInks { $0 = $0.permuting(selection, with: permutation) }
                return
            }
            layer.withPixels {
                if let raster = $0.permuting(mapping) { $0 = raster } else { valid = false }
            }
            layer.withInks {
                if let raster = $0.permuting(permutation) { $0 = raster } else { valid = false }
            }
            if let affine = mapping.affine {
                valid = layer.mapPatternFill(by: affine, linkedOnly: true)
                    && layer.mapPatternOverlay(by: affine, linkedOnly: true) && valid
                valid = valid && VectorGeometry.apply(&layer, affine: affine, colorSpace: doc.colorSpace, format: doc.pixelFormat,
                                                       interpolation: .nearestNeighbor, preserveCache: true)
            }
            valid = VectorMaskGeometry.apply(&layer, mapping: mapping, linkedOnly: true) && valid
            if let linkedMask { layer.mask = linkedMask }
        }
        if let selection { out.selection = permutation.selection(selection, in: doc.bounds) }
        return valid ? out : nil
    }
}
