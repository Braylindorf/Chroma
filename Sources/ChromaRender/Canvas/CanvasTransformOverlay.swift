import ChromaCore
import CoreGraphics
import Metal

/// Screen-space styling shared with the editor's other canvas controls.
public struct CanvasTransformStyle: Sendable {
    let lineWidth: CGFloat
    let haloWidth: CGFloat
    let handleSize: CGFloat
    let crosshairSize: CGFloat
    let light: SIMD4<Float>
    let halo: SIMD4<Float>
    let border: SIMD4<Float>

    public init(lineWidth: CGFloat, haloWidth: CGFloat, handleSize: CGFloat, crosshairSize: CGFloat = 12,
                light: RGBA, halo: RGBA, border: RGBA) {
        self.lineWidth = lineWidth
        self.haloWidth = haloWidth
        self.handleSize = handleSize
        self.crosshairSize = crosshairSize
        self.light = light.premultiplied
        self.halo = halo.premultiplied
        self.border = border.premultiplied
    }

    static let benchmark = Self(lineWidth: 1, haloWidth: 3, handleSize: 7, light: .white,
                                halo: RGBA(white: 0, a: 0.55), border: .black)
}

struct CanvasTransformVertex {
    let position: SIMD2<Float>
    let color: SIMD4<Float>
}

/// Draws the handles in the image's drawable, so they cannot get ahead of or behind its transform.
func encodeTransformHandles(_ sample: TransformPreview, style: CanvasTransformStyle,
                            viewport: Viewport, viewSize: CGSize, encoder: FrameRenderEncoder,
                            pipeline: any MTLRenderPipelineState) throws {
    guard sample.quad.count == 4, viewSize.width > 0, viewSize.height > 0 else { return }
    let transform = viewport.transform(viewSize: viewSize)
    let lines: [(CGPoint, CGPoint)], handles: [CGPoint]
    if let grid = sample.grid {
        lines = grid.lines.flatMap { line in
            let points = line.map { $0.applying(transform) }
            return Array(zip(points, points.dropFirst()))
        }
        handles = grid.handles.map { $0.applying(transform) }
    } else {
        let corners = sample.quad.map { $0.applying(transform) }
        let rotation = TransformPreview.rotationHandle(for: sample.quad, zoom: viewport.zoom).applying(transform)
        let edges = zip(corners, corners.dropFirst() + [corners[0]])
        let centers = edges.map { CGPoint(x: ($0.x + $1.x) / 2, y: ($0.y + $1.y) / 2) }
        lines = Array(edges) + [(centers[0], rotation)]
        handles = corners + centers + [rotation]
    }
    var vertices: [CanvasTransformVertex] = []
    vertices.reserveCapacity((lines.count * 2 + handles.count * 2 + 4) * 6)
    func quad(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint, color: SIMD4<Float>) {
        for p in [a, b, c, b, d, c] {
            let position = SIMD2(Float(p.x / viewSize.width * 2 - 1), Float(1 - p.y / viewSize.height * 2))
            vertices.append(CanvasTransformVertex(position: position, color: color))
        }
    }
    func line(_ a: CGPoint, _ b: CGPoint, width: CGFloat, color: SIMD4<Float>) {
        let dx = b.x - a.x, dy = b.y - a.y
        let scale = width / (2 * max(0.001, hypot(dx, dy)))
        let x = -dy * scale, y = dx * scale
        quad(CGPoint(x: a.x + x, y: a.y + y), CGPoint(x: b.x + x, y: b.y + y),
             CGPoint(x: a.x - x, y: a.y - y), CGPoint(x: b.x - x, y: b.y - y), color: color)
    }
    func handle(_ p: CGPoint, half: CGFloat, color: SIMD4<Float>) {
        quad(CGPoint(x: p.x - half, y: p.y - half), CGPoint(x: p.x + half, y: p.y - half),
             CGPoint(x: p.x - half, y: p.y + half), CGPoint(x: p.x + half, y: p.y + half), color: color)
    }
    for (a, b) in lines { line(a, b, width: style.haloWidth, color: style.halo) }
    for (a, b) in lines { line(a, b, width: style.lineWidth, color: style.light) }
    for p in handles {
        let half = style.handleSize / 2
        handle(p, half: half, color: style.border)
        handle(p, half: half - style.lineWidth, color: style.light)
    }
    if sample.grid == nil, let p = sample.referencePoint?.applying(transform) {
        let reach = style.crosshairSize / 2
        let cross = [(CGPoint(x: p.x - reach, y: p.y), CGPoint(x: p.x + reach, y: p.y)),
                     (CGPoint(x: p.x, y: p.y - reach), CGPoint(x: p.x, y: p.y + reach))]
        for (a, b) in cross { line(a, b, width: style.haloWidth, color: style.halo) }
        for (a, b) in cross { line(a, b, width: style.lineWidth, color: style.light) }
    }
    try encoder.drawTransformHandles(vertices, pipeline: pipeline)
}
