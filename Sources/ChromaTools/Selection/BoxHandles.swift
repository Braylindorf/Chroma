import ChromaCore
import CoreGraphics

enum BoxHandles {
    /// Clockwise, alternating corners and edge midpoints, starting at the top-left.
    static func points(_ quad: [CGPoint]) -> [CGPoint] {
        quad.indices.flatMap { i in [quad[i], (quad[i] + quad[(i + 1) % 4]) * 0.5] }
    }

    static func hit(_ point: CGPoint, among handles: [CGPoint], zoom: Double) -> Int? {
        guard let closest = handles.indices.min(by: { handles[$0].distance(to: point) < handles[$1].distance(to: point) }),
              handles[closest].distance(to: point) * zoom <= 7 else { return nil }
        return closest
    }
}
