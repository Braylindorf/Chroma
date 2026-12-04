import CoreGraphics
import Foundation
import simd
import Synchronization

/// A path-area clip, filled with implicit closure of open contours. A path with
/// no anchors reveals everything. A nonempty path with no area reveals nothing.
public struct VectorMask: Codable, Sendable, Equatable {
    /// The editable path before its affine or projective document-space mapping.
    public let path: VectorPath
    /// Affine placement applied after any projective mapping.
    public let transform: CGAffineTransform
    public var isEnabled: Bool { didSet { if oldValue != isEnabled { revision = Revision.next() } } }
    public var isLinked: Bool { didSet { if oldValue != isLinked { revision = Revision.next() } } }
    public private(set) var revision = Revision.next()

    private let projection: VectorMaskProjection?
    private let sourceArea: PathArea?
    package var isInverted: Bool { sourceArea?.isInverted == true }
    // Core Graphics paths are immutable. The initializer copies the transient builder.
    nonisolated(unsafe) package let drawing: CGPath
    package let bounds: IntRect
    private let drawingBounds: CGRect
    private var placed = PlacedOutline()

    public init?(path: VectorPath, isEnabled: Bool = true, isLinked: Bool = true) {
        self.init(path: path, isEnabled: isEnabled, isLinked: isLinked, projection: nil, transform: .identity)
    }

    private init?(path: VectorPath, isEnabled: Bool, isLinked: Bool, projection: VectorMaskProjection?,
                  transform: CGAffineTransform, sourceArea cachedArea: PathArea? = nil) {
        guard let outline = CubicOutline(subpaths: path.subpaths), path.name.utf8.count <= 4096 else { return nil }
        let sourceArea = cachedArea ?? (path.usesBooleanGeometry
            ? PathArea.resolve(path.subpaths, startsFilled: path.startsFilled) : nil)
        let drawing: CGPath
        if let projection {
            let mapped = if let sourceArea { projection.drawing(sourceArea.boundary) }
                else { projection.drawing(outline) }
            guard let projected = mapped else { return nil }
            drawing = projected
        } else {
            let sourceDrawing = sourceArea?.boundary ?? outline.cgPath
            guard let immutable = sourceDrawing.copy() else { return nil }
            drawing = immutable
        }
        self.init(path: path, isEnabled: isEnabled, isLinked: isLinked, projection: projection,
                  transform: transform, sourceArea: sourceArea, drawing: drawing, drawingBounds: drawing.boundingBoxOfPath)
    }

    private init?(path: VectorPath, isEnabled: Bool, isLinked: Bool, projection: VectorMaskProjection?,
                  transform: CGAffineTransform, sourceArea: PathArea?, drawing: CGPath, drawingBounds: CGRect) {
        let values = [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty]
        guard transform.a * transform.d != transform.b * transform.c,
              values.allSatisfy({ $0.isFinite && abs($0) <= 1e9 }) else { return nil }
        let mapped = drawingBounds.applying(transform)
        if mapped.isNull || mapped.isEmpty {
            bounds = .zero
        } else {
            guard [mapped.minX, mapped.minY, mapped.maxX, mapped.maxY].allSatisfy({ abs($0) <= 1e10 }) else { return nil }
            bounds = IntRect(enclosing: mapped)
        }
        self.path = path
        self.isEnabled = isEnabled
        self.isLinked = isLinked
        self.projection = projection
        self.sourceArea = sourceArea
        self.transform = transform
        self.drawing = drawing
        self.drawingBounds = drawingBounds
    }

    package var affectsCoverage: Bool { isEnabled && !path.isEmpty }

    /// The editable path in document coordinates when its placement is affine.
    package var affinePath: VectorPath? { projection == nil ? outline : nil }

    /// The editable path in document coordinates. Under perspective its curves are fitted as closely as a shape's, and
    /// it is nil when they need more anchors than a path can hold. Worked out once for all copies of the mask.
    package var outline: VectorPath? {
        if projection == nil, transform.isIdentity { return path }
        return placed.value {
            guard let projection else { return path.applying(transform) }
            var result = path
            let matrix = VectorMaskProjection(transform).matrix * projection.matrix
            guard let contours = try? ShapeProjection.project(path.subpaths, through: matrix) else { return nil }
            result.subpaths = contours
            return result
        }
    }

    /// This mask with another outline, given in document coordinates. Nil when a mask can't hold it.
    package func replacingOutline(with outline: VectorPath) -> Self? {
        var path = outline
        path.id = self.path.id
        path.name = self.path.name
        return Self(path: path, isEnabled: isEnabled, isLinked: isLinked)
    }

    package func applying(_ affine: CGAffineTransform) -> Self? {
        if affine.isIdentity { return self }
        if let projection, affine.a != 1 || affine.b != 0 || affine.c != 0 || affine.d != 1 {
            let matrix = VectorMaskProjection(transform.concatenating(affine)).matrix * projection.matrix
            return Self(path: path, isEnabled: isEnabled, isLinked: isLinked, projection: VectorMaskProjection(matrix),
                        transform: .identity, sourceArea: sourceArea)
        }
        return Self(path: path, isEnabled: isEnabled, isLinked: isLinked, projection: projection,
                    transform: transform.concatenating(affine), sourceArea: sourceArea, drawing: drawing, drawingBounds: drawingBounds)
    }

    package func applying(_ mapping: simd_double3x3) -> Self? {
        let (a, b, c) = mapping.columns
        if a.z == 0, b.z == 0, c.z != 0 {
            return applying(CGAffineTransform(a: a.x / c.z, b: a.y / c.z, c: b.x / c.z, d: b.y / c.z,
                                              tx: c.x / c.z, ty: c.y / c.z))
        }
        let matrix = mapping * VectorMaskProjection(transform).matrix * (projection?.matrix ?? matrix_identity_double3x3)
        return Self(path: path, isEnabled: isEnabled, isLinked: isLinked, projection: VectorMaskProjection(matrix),
                    transform: .identity, sourceArea: sourceArea)
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.path == b.path && a.isEnabled == b.isEnabled && a.isLinked == b.isLinked && a.projection == b.projection
            && a.transform == b.transform
    }

    private enum Key: String, CodingKey { case id, name, subpaths, isEnabled, isLinked, projection, transform, initialFill }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        let outline = try fields.decode(CubicOutline.self, forKey: .subpaths)
        var path = VectorPath(id: try fields.decode(UUID.self, forKey: .id),
                              name: try fields.decode(String.self, forKey: .name), subpaths: outline.subpaths)
        path.initialFill = try fields.decodeIfPresent(Bool.self, forKey: .initialFill)
        guard let mask = try Self(path: path,
                                  isEnabled: fields.decode(Bool.self, forKey: .isEnabled),
                                  isLinked: fields.decode(Bool.self, forKey: .isLinked),
                                  projection: fields.decodeIfPresent(VectorMaskProjection.self, forKey: .projection),
                                  transform: fields.decodeIfPresent(CGAffineTransform.self, forKey: .transform) ?? .identity) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "invalid vector mask geometry"))
        }
        self = mask
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Key.self)
        try fields.encode(path.id, forKey: .id)
        try fields.encode(path.name, forKey: .name)
        try fields.encode(CubicOutline(subpaths: path.subpaths), forKey: .subpaths)
        try fields.encodeIfPresent(path.initialFill, forKey: .initialFill)
        try fields.encode(isEnabled, forKey: .isEnabled)
        try fields.encode(isLinked, forKey: .isLinked)
        try fields.encodeIfPresent(projection, forKey: .projection)
        if !transform.isIdentity { try fields.encode(transform, forKey: .transform) }
    }
}

/// `VectorMask.outline` once something has asked for it.
private final class PlacedOutline: Sendable {
    private let stored = Mutex<VectorPath??>(nil)

    func value(_ place: () -> VectorPath?) -> VectorPath? {
        stored.withLock { stored in
            if let stored { return stored }
            let path = place()
            stored = .some(path)
            return path
        }
    }
}
