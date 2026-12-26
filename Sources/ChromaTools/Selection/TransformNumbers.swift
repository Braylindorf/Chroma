// The open Free Transform box as numbers: where its reference point is, and the scale, turn and skew of its sides.
import ChromaCore
import CoreGraphics
import Foundation
import Observation

/// One number of the open box.
public enum TransformField: CaseIterable, Sendable {
    case x, y, width, height, angle, horizontalSkew, verticalSkew
    /// What a warp preset is made from.
    case bend, horizontalDistortion, verticalDistortion

    var bends: Bool { self == .bend || self == .horizontalDistortion || self == .verticalDistortion }
}

/// X and Y are the reference point in document pixels, width and height percentages of the original size (a negative
/// one flips), and the angle and skews degrees. A warp preset's own three go from −100 to 100 percent.
///
/// A box's sides come from its original ones by scaling, then skewing, then turning clockwise. A positive horizontal
/// skew moves the bottom right, and a positive vertical skew moves the right side down. That is one number more than
/// four corners can tell, so the numbers are kept while the box is open and follow it (`follow`).
public struct TransformNumbers: Equatable, Sendable {
    public var x = 0.0, y = 0.0
    public var width = 100.0, height = 100.0
    public var angle = 0.0
    public var horizontalSkew = 0.0, verticalSkew = 0.0
    public var bend = 0.0, horizontalDistortion = 0.0, verticalDistortion = 0.0

    /// Decimals the numbers are shown and entered with.
    public static let precision = 2
    /// The least a side can be scaled to, in percent: where a handle stops too.
    static let leastScale = 0.1

    public init() {}

    public subscript(field: TransformField) -> Double {
        get { self[keyPath: Self.path(field)] }
        set { self[keyPath: Self.path(field)] = newValue }
    }

    private static func path(_ field: TransformField) -> WritableKeyPath<Self, Double> {
        switch field {
        case .x: \.x
        case .y: \.y
        case .width: \.width
        case .height: \.height
        case .angle: \.angle
        case .horizontalSkew: \.horizontalSkew
        case .verticalSkew: \.verticalSkew
        case .bend: \.bend
        case .horizontalDistortion: \.horizontalDistortion
        case .verticalDistortion: \.verticalDistortion
        }
    }

    /// A number as its field shows it. An angle is the one from −180° to 180° that turns the same way.
    static func shown(_ value: Double, _ field: TransformField) -> Double {
        let grid = pow(10, Double(precision))
        return ((field == .angle ? turn(value) : value) * grid).rounded() / grid
    }

    /// The angle above −180° and up to 180° that turns as far.
    static func turn(_ degrees: Double) -> Double {
        let rest = degrees.truncatingRemainder(dividingBy: 360)
        return rest > 180 ? rest - 360 : rest <= -180 ? rest + 360 : rest
    }

    /// The sides of a box that was `size`.
    func axes(of size: CGSize) -> TransformAxes {
        let w = size.width * width / 100, h = size.height * height / 100
        return TransformAxes(x: Self.rotate(CGPoint(x: w, y: w * tan(verticalSkew * .pi / 180)), by: angle),
                             y: Self.rotate(CGPoint(x: h * tan(horizontalSkew * .pi / 180), y: h), by: angle))
    }

    /// Takes on the sides a drag or a turn gave the box. Turning it keeps the skew, and anything else keeps the angle:
    /// scaling then changes only the size, and pulling a side along itself only a skew.
    mutating func follow(_ axes: TransformAxes, from start: TransformAxes, of size: CGSize, turning: Bool) {
        if turning {
            let a = start.x, b = axes.x
            angle = Self.turn(angle + atan2(a.x * b.y - a.y * b.x, a.x * b.x + a.y * b.y) * 180 / .pi)
            return
        }
        var a = Self.rotate(axes.x, by: -angle), b = Self.rotate(axes.y, by: -angle)
        if abs(a.x) < 1e-3 * a.length || abs(b.y) < 1e-3 * b.length {
            // A side stands square to where this angle puts it. Measure from the top edge instead.
            angle = Self.turn(atan2(axes.x.y, axes.x.x) * 180 / .pi)
            a = CGPoint(x: axes.x.length, y: 0)
            b = Self.rotate(axes.y, by: -angle)
        }
        width = a.x / size.width * 100
        height = b.y / size.height * 100
        verticalSkew = atan(a.y / a.x) * 180 / .pi
        horizontalSkew = atan(b.x / b.y) * 180 / .pi
    }

    /// Quarter turns are exact, so whole pixels stay whole.
    private static func rotate(_ p: CGPoint, by degrees: Double) -> CGPoint {
        switch turn(degrees) {
        case 0: p
        case 90: CGPoint(x: -p.y, y: p.x)
        case 180: CGPoint(x: -p.x, y: -p.y)
        case -90: CGPoint(x: p.y, y: -p.x)
        default: p.applying(CGAffineTransform(rotationAngle: degrees * .pi / 180))
        }
    }
}

/// The two sides of a box, and how far its corners are from a parallelogram's (a distorted box is none). The sides are
/// then the lines between the middles of opposite edges.
struct TransformAxes {
    var x, y: CGPoint
    var twist = CGPoint.zero

    init(x: CGPoint, y: CGPoint) {
        self.x = x
        self.y = y
    }

    init(_ quad: [CGPoint]) {
        x = (quad[1] - quad[0] + quad[2] - quad[3]) * 0.5
        y = (quad[3] - quad[0] + quad[2] - quad[1]) * 0.5
        twist = quad[0] - quad[1] + quad[2] - quad[3]
    }

    var isParallelogram: Bool { twist.length < 1e-8 }

    /// `offset` in widths and heights, as a distance in the document.
    func point(_ offset: CGPoint) -> CGPoint { x * offset.x + y * offset.y }

    /// A distance in the document, in widths and heights.
    func offset(_ p: CGPoint) -> CGPoint {
        let area = x.x * y.y - x.y * y.x
        return CGPoint(x: (p.x * y.y - p.y * y.x) / area, y: (x.x * p.y - x.y * p.x) / area)
    }
}

/// The point a box is measured, turned and, with Option, scaled from. It keeps its place on the box.
enum TransformReference: Equatable {
    case anchor(Anchor)
    /// Put there by hand: widths and heights from the middle.
    case free(CGPoint)

    static let center = Self.anchor(.center)

    /// The handle an anchor is on, in the order of `BoxHandles.points`. The middle has none.
    static func handle(_ anchor: Anchor) -> Int? {
        [Anchor.topLeft, .top, .topRight, .right, .bottomRight, .bottom, .bottomLeft, .left].firstIndex(of: anchor)
    }

    /// Widths and heights from the middle of the box.
    var offset: CGPoint {
        switch self {
        case .anchor(let anchor): CGPoint(x: Double(anchor.fraction.x - 1) / 2, y: Double(anchor.fraction.y - 1) / 2)
        case .free(let offset): offset
        }
    }

    func position(in quad: [CGPoint]) -> CGPoint {
        let center = quad.reduce(.zero, +) * 0.25
        switch self {
        case .anchor(let anchor): return Self.handle(anchor).map { BoxHandles.points(quad)[$0] } ?? center
        case .free(let offset): return center + TransformAxes(quad).point(offset)
        }
    }

    /// The same point on the layer as it was when the box opened.
    func source(in rect: CGRect, quad: [CGPoint], mapping: ImageMapping) -> CGPoint {
        switch self {
        case .anchor(let anchor): return Self.handle(anchor).map { BoxHandles.points(rect.corners)[$0] } ?? rect.midpoint
        case .free:
            let p = position(in: quad), s = mapping.sourcePoint(p.x, p.y)
            return CGPoint(x: s.x, y: s.y)
        }
    }
}

/// What the options bar shows of the open box. Written when an edit or a drag ends and at most 30 times a second
/// during one, so SwiftUI never sees event-rate state.
@MainActor
@Observable
public final class TransformReadout {
    /// Which box is open. A number is entered for one box and never reaches another.
    public internal(set) var box: UInt64?
    public internal(set) var numbers = TransformNumbers()
    /// The anchor the reference point is on, or nil where it was dragged elsewhere.
    public internal(set) var anchor: Anchor? = .center
    /// What bends the box.
    public internal(set) var warpStyle = WarpStyle.flat

    /// A number typed into a field and not entered yet. It goes in before anything else happens to the box.
    @ObservationIgnored var typed: (field: TransformField, value: Double)?
    /// A number the tool took from a field that has yet to enter it.
    @ObservationIgnored var taken: (field: TransformField, value: Double)?
    /// The box refused `taken`, and its field still shows it.
    @ObservationIgnored var isRefused = false

    init() {}

    func show(_ next: TransformNumbers, _ reference: TransformReference, _ style: WarpStyle) {
        if next != numbers { numbers = next }
        if style != warpStyle { warpStyle = style }
        var anchor: Anchor?
        if case .anchor(let a) = reference { anchor = a }
        if anchor != self.anchor { self.anchor = anchor }
    }

    func close() {
        typed = nil
        taken = nil
        isRefused = false
        if box != nil { box = nil }
    }
}
