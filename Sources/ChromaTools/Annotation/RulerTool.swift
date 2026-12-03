import ChromaCore
import CoreGraphics
import Observation

/// A measured line in document coordinates.
public struct RulerMeasurement: Sendable, Equatable {
    public var start: CGPoint
    public var end: CGPoint

    public init(start: CGPoint, end: CGPoint) { self.start = start; self.end = end }

    public var width: Double { Double(end.x - start.x) }
    public var height: Double { Double(end.y - start.y) }
    public var length: Double { (width * width + height * height).squareRoot() }
    /// The A readout: degrees counterclockwise from the positive x axis (y up), in −180…180.
    public var angle: Double { length == 0 ? 0 : atan2(-height, width) * 180 / .pi }

    /// The rotation (degrees clockwise on screen) that makes the line level with the nearest axis, or nil
    /// when it already is.
    public var straighteningRotation: Double? {
        guard length > 0 else { return nil }
        // Fold the line's angle into −45…45 around the nearest axis.
        var a = angle.truncatingRemainder(dividingBy: 90)
        if a > 45 { a -= 90 } else if a < -45 { a += 90 }
        // The angle is counterclockwise (y up); a clockwise screen rotation by the same amount levels it.
        return abs(a) < 1e-9 ? nil : a
    }
}

/// What the options bar shows for the Ruler. Written when a gesture ends and at most ~30 times a second
/// during one, so SwiftUI never sees event-rate state.
@MainActor
@Observable
public final class RulerReadout {
    public internal(set) var measurement: RulerMeasurement?
    init() {}
}

/// Ruler (I): drag to measure distance and angle; Shift constrains to 45°; dragging an end adjusts it and
/// dragging the line moves it; a click without a drag clears it. The line belongs to this tool instance (one
/// per document window), is not saved and never makes a history step or pending state.
@MainActor
public final class RulerTool: Tool {
    public let id = ToolID.ruler
    /// The line the options bar reads.
    public let readout = RulerReadout()

    public private(set) var line: RulerMeasurement?

    private enum Grab { case newLine(CGPoint), start, end, whole(CGPoint) }
    private struct Gesture {
        let grab: Grab
        let before: RulerMeasurement?
        var moved = false
        var lastPublish = -Double.infinity
    }
    private var gesture: Gesture?
    private var hovering = false

    public func cursor(_ ctx: any ToolContext) -> ToolCursor { hovering || gesture != nil ? .move : .crosshair }

    public func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let line, line.length > 0 else { return [] }
        return [.line(from: line.start, to: line.end, .solid)]
    }

    /// Removes the line (the options bar's Clear button and after Straighten Layer).
    public func clear(_ ctx: any ToolContext) {
        gesture = nil
        setLine(nil, ctx, publish: true)
    }

    private func grab(at p: CGPoint, _ ctx: any ToolContext) -> Grab? {
        guard let line else { return nil }
        if AnnotationTools.viewDistance(line.end, p, ctx) <= AnnotationTools.hitSlop { return .end }
        if AnnotationTools.viewDistance(line.start, p, ctx) <= AnnotationTools.hitSlop { return .start }
        let t = ctx.viewport.transform(viewSize: ctx.viewSize)
        let a = line.start.applying(t), b = line.end.applying(t), q = p.applying(t)
        let d = b - a
        let len2 = Double(d.x * d.x + d.y * d.y)
        guard len2 > 0 else { return nil }
        let u = max(0, min(1, Double((q.x - a.x) * d.x + (q.y - a.y) * d.y) / len2))
        let foot = CGPoint(x: a.x + d.x * u, y: a.y + d.y * u)
        return Double(foot.distance(to: q)) <= AnnotationTools.hitSlop / 2 ? .whole(p) : nil
    }

    public func mouseMoved(_ e: ToolEvent, _ ctx: any ToolContext) {
        hovering = grab(at: e.location, ctx) != nil
    }

    public func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        let grab = grab(at: e.location, ctx) ?? .newLine(e.location)
        gesture = Gesture(grab: grab, before: line)
    }

    public func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard var g = gesture else { return }
        let p = e.location
        let shift = e.modifiers.contains(.shift)
        var next = line
        switch g.grab {
        case .newLine(let origin):
            guard g.moved || AnnotationTools.viewDistance(origin, p, ctx) >= 2 else { return }
            next = RulerMeasurement(start: origin, end: shift ? Self.constrained(p, from: origin) : p)
        case .end:
            guard let before = g.before else { return }
            next?.end = shift ? Self.constrained(p, from: before.start) : p
        case .start:
            guard let before = g.before else { return }
            next?.start = shift ? Self.constrained(p, from: before.end) : p
        case .whole(let origin):
            guard let before = g.before else { return }
            let d = p - origin
            next = RulerMeasurement(start: before.start + d, end: before.end + d)
        }
        g.moved = true
        let publish = e.timestamp - g.lastPublish >= 1.0 / 30
        if publish { g.lastPublish = e.timestamp }
        gesture = g
        setLine(next, ctx, publish: publish)
    }

    public func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard let g = gesture else { return }
        mouseDragged(e, ctx)
        gesture = nil
        if !g.moved, case .newLine = g.grab {
            // A click without a drag clears the ruler.
            setLine(nil, ctx, publish: true)
        } else {
            setLine(line, ctx, publish: true)
        }
    }

    public func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, let g = gesture else { return false }
        gesture = nil
        setLine(g.before, ctx, publish: true)
        return true
    }

    public func deactivate(_ ctx: any ToolContext) {
        // A drag cut short by a tool switch keeps the line it reached.
        if gesture != nil { gesture = nil; setLine(line, ctx, publish: true) }
    }

    private func setLine(_ next: RulerMeasurement?, _ ctx: any ToolContext, publish: Bool) {
        let changed = next != line
        line = next
        if publish, readout.measurement != next { readout.measurement = next }
        if changed { ctx.invalidateOverlay() }
    }

    /// `p` moved onto the nearest 45° ray from `origin`, keeping its distance along that ray.
    static func constrained(_ p: CGPoint, from origin: CGPoint) -> CGPoint {
        let d = p - origin
        let length = Double(d.x * d.x + d.y * d.y).squareRoot()
        guard length > 0 else { return p }
        let step = Double.pi / 4
        let angle = (atan2(Double(d.y), Double(d.x)) / step).rounded() * step
        let along = Double(d.x) * cos(angle) + Double(d.y) * sin(angle)
        return CGPoint(x: Double(origin.x) + along * cos(angle), y: Double(origin.y) + along * sin(angle))
    }
}
