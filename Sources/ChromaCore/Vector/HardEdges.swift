import CoreGraphics

/// Fills outlines without antialiasing. A pixel is filled when its center is inside, so a shape covers about the
/// area of its outline. Core Graphics fills every pixel an outline touches when its antialiasing is off.
package enum HardEdges {
    package static func fill(_ path: CGPath, using rule: CGPathFillRule, in context: CGContext) {
        fill([path], in: context) { rule == .evenOdd ? $0[0] & 1 != 0 : $0[0] != 0 }
    }

    /// Fills with the context's fill color the pixels whose winding numbers around each path pass `includes`.
    static func fill(_ paths: [CGPath], in context: CGContext, where includes: ([Int]) -> Bool) {
        var toDevice = context.ctm
        let edges = paths.enumerated().flatMap { index, path in
            path.copy(using: &toDevice).map { Self.edges(of: $0, path: index) } ?? []
        }
        let spans = spans(of: edges, paths: paths.count, width: context.width, height: context.height, where: includes)
        guard !spans.isEmpty else { return }
        context.saveGState()
        context.setShouldAntialias(false)
        context.concatenate(toDevice.inverted())
        context.fill(spans)
        context.restoreGState()
    }

    private struct Edge {
        let top: CGPoint
        let bottom: CGPoint
        let winding: Int
        let path: Int
    }

    private static func edges(of path: CGPath, path index: Int) -> [Edge] {
        var edges: [Edge] = []
        var start = CGPoint.zero, current = CGPoint.zero
        func line(to end: CGPoint) {
            if current.y < end.y { edges.append(Edge(top: current, bottom: end, winding: 1, path: index)) }
            if current.y > end.y { edges.append(Edge(top: end, bottom: current, winding: -1, path: index)) }
            current = end
        }
        path.flattened(threshold: 0.005).applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint:
                // Filling closes an open contour.
                line(to: start)
                start = points[0]
                current = start
            case .addLineToPoint: line(to: points[0])
            case .closeSubpath: line(to: start)
            default: break
            }
        }
        line(to: start)
        return edges
    }

    private struct Crossing {
        let x: Double
        let winding: Int
        let path: Int
    }

    private static func spans(of edges: [Edge], paths: Int, width: Int, height: Int, where includes: ([Int]) -> Bool) -> [CGRect] {
        // The first pixel whose center is at or after a coordinate.
        func pixel(_ value: Double, limit: Int) -> Int { Int(clamp((value - 0.5).rounded(.up), 0, Double(limit))) }
        var rows = [[Crossing]](repeating: [], count: height)
        for edge in edges {
            let slope = (edge.bottom.x - edge.top.x) / (edge.bottom.y - edge.top.y)
            for row in pixel(edge.top.y, limit: height)..<pixel(edge.bottom.y, limit: height) {
                rows[row].append(Crossing(x: edge.top.x + (Double(row) + 0.5 - edge.top.y) * slope,
                                          winding: edge.winding, path: edge.path))
            }
        }
        var spans: [CGRect] = []
        var windings = [Int](repeating: 0, count: paths)
        for (row, crossings) in rows.enumerated() where crossings.count > 1 {
            for i in windings.indices { windings[i] = 0 }
            var start: Int?
            for crossing in crossings.sorted(by: { $0.x < $1.x }) {
                windings[crossing.path] += crossing.winding
                let x = pixel(crossing.x, limit: width)
                if includes(windings) {
                    if start == nil { start = x }
                } else if let left = start {
                    // Short of the pixel edges, where rounding could reach the next pixel.
                    if x > left { spans.append(CGRect(x: Double(left) + 0.25, y: Double(row) + 0.25, width: Double(x - left) - 0.5, height: 0.5)) }
                    start = nil
                }
            }
        }
        return spans
    }
}

package extension CGContext {
    /// Fills a path with the current fill color.
    func fill(_ path: CGPath, using rule: CGPathFillRule, antialiased: Bool) {
        guard antialiased else { return HardEdges.fill(path, using: rule, in: self) }
        setShouldAntialias(true)
        addPath(path)
        fillPath(using: rule)
    }
}
