import CoreGraphics

/// Maps document pixels to view points. View space: origin top-left, y down (a flipped NSView).
public struct Viewport: Sendable, Equatable {
    /// View points per document pixel. The UI multiplies this by the window's backing scale.
    public var zoom: Double
    /// Document point displayed at the view's center.
    public var center: CGPoint
    /// Canvas rotation in radians (Rotate View tool).
    public var rotation: Double
    /// The equivalent rotation within ±π, with full turns treated as level.
    public var normalizedRotation: Double {
        let turn = 2 * Double.pi
        let angle = rotation.truncatingRemainder(dividingBy: turn)
        if abs(angle) < 1e-12 { return 0 }
        if angle > .pi { return angle - turn }
        if angle < -.pi { return angle + turn }
        return angle
    }
    /// Rotation in degrees for view controls and readouts. Positive is clockwise.
    public var rotationDegrees: Double { normalizedRotation / .pi * 180 }

    /// Horizontal stretch per document pixel, applied before rotating the canvas.
    public var pixelAspect: Double = 1

    public init(zoom: Double = 1, center: CGPoint = .zero, rotation: Double = 0) {
        self.zoom = zoom; self.center = center; self.rotation = rotation
    }

    public static let minZoom = 0.01
    public static let maxZoom = 64.0
    /// The zoom steps.
    public static let zoomSteps: [Double] = [0.01, 0.02, 0.03, 0.04, 0.05, 0.0625, 0.0833, 0.125, 0.1667, 0.25,
                                             0.3333, 0.5, 0.6667, 1, 2, 3, 4, 5, 6, 7, 8, 12, 16, 24, 32, 48, 64]

    /// Document → view transform.
    public func transform(viewSize: CGSize) -> CGAffineTransform {
        CGAffineTransform(translationX: viewSize.width / 2, y: viewSize.height / 2)
            .rotated(by: rotation)
            .scaledBy(x: zoom * pixelAspect, y: zoom)
            .translatedBy(x: -center.x, y: -center.y)
    }
    public func documentToView(_ p: CGPoint, viewSize: CGSize) -> CGPoint { p.applying(transform(viewSize: viewSize)) }
    public func viewToDocument(_ p: CGPoint, viewSize: CGSize) -> CGPoint { p.applying(transform(viewSize: viewSize).inverted()) }

    /// Zoom that fits `size` into `viewSize` with `padding` points on each side (capped at 100% unless `allowUpscale`).
    public static func fit(_ size: IntSize, in viewSize: CGSize, padding: CGFloat = 24, allowUpscale: Bool = false) -> Viewport {
        fit(size, in: viewSize, padding: padding, allowUpscale: allowUpscale, pixelAspect: 1)
    }

    /// Fits the corrected pixel shape into view space.
    public static func fit(_ size: IntSize, in viewSize: CGSize, padding: CGFloat = 24, allowUpscale: Bool = false,
                           pixelAspect: Double) -> Viewport {
        let w = max(viewSize.width - padding * 2, 1), h = max(viewSize.height - padding * 2, 1)
        var z = min(w / (CGFloat(max(size.width, 1)) * pixelAspect), h / CGFloat(max(size.height, 1)))
        if !allowUpscale { z = min(z, 1) }
        var view = Viewport(zoom: Double(z), center: CGPoint(x: CGFloat(size.width) / 2, y: CGFloat(size.height) / 2))
        view.pixelAspect = pixelAspect
        return view
    }

    /// Zooms to `newZoom` keeping the document point under `anchor` (view coords) fixed.
    public mutating func zoom(to newZoom: Double, anchor: CGPoint, viewSize: CGSize) {
        let docPt = viewToDocument(anchor, viewSize: viewSize)
        zoom = clamp(newZoom, Self.minZoom, Self.maxZoom)
        let after = documentToView(docPt, viewSize: viewSize)
        pan(by: CGPoint(x: anchor.x - after.x, y: anchor.y - after.y))
    }
    /// Pans by a view-space delta.
    public mutating func pan(by viewDelta: CGPoint) {
        let inv = CGAffineTransform(rotationAngle: -rotation)
        let d = viewDelta.applying(inv)
        center.x -= d.x / (zoom * pixelAspect)
        center.y -= d.y / zoom
    }
    /// Steps through device-pixel zoom levels while returning the result in view points.
    public func nextZoomStep(up: Bool, backingScale: Double = 1) -> Double {
        let deviceZoom = zoom * backingScale
        if up {
            return Self.zoomSteps.first { $0 > deviceZoom + 1e-6 }.map { $0 / backingScale } ?? Self.maxZoom
        }
        let step = Self.zoomSteps.last { $0 >= Self.minZoom * backingScale && $0 < deviceZoom - 1e-6 }
        return step.map { $0 / backingScale } ?? Self.minZoom
    }

    /// Rotates the view around the document point under the gesture.
    public mutating func rotate(to angle: Double, anchor: CGPoint, viewSize: CGSize) {
        let point = viewToDocument(anchor, viewSize: viewSize)
        rotation = angle
        let after = documentToView(point, viewSize: viewSize)
        pan(by: CGPoint(x: anchor.x - after.x, y: anchor.y - after.y))
    }
}
