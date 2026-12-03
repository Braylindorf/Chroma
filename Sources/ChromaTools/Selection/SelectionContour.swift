import ChromaCore
import CoreGraphics

enum SelectionContour {
    private struct Crossing {
        /// Key identifying a shared grid edge, independent of its interpolated coordinate.
        var edge: IntPoint
        var point: CGPoint
    }

    static func path(of selection: Selection) -> CGPath {
        let path = CGMutablePath()
        guard let bounds = selection.bounds else { return path }
        let mask = selection.mask
        var links: [IntPoint: [Crossing]] = [:]
        var positions: [IntPoint: CGPoint] = [:]

        func link(_ a: Crossing, _ b: Crossing) {
            positions[a.edge] = a.point
            positions[b.edge] = b.point
            links[a.edge, default: []].append(b)
            links[b.edge, default: []].append(a)
        }

        for y in (bounds.minY - 1)..<bounds.maxY {
            for x in (bounds.minX - 1)..<bounds.maxX {
                let tl = mask[x, y], tr = mask[x + 1, y]
                let br = mask[x + 1, y + 1], bl = mask[x, y + 1]
                let top = (tl >= 128) != (tr >= 128)
                let right = (tr >= 128) != (br >= 128)
                let bottom = (bl >= 128) != (br >= 128)
                let left = (tl >= 128) != (bl >= 128)
                guard top || right || bottom || left else { continue }
                let px = CGFloat(x) + 0.5, py = CGFloat(y) + 0.5
                var edges: [Crossing] = []
                if top {
                    edges.append(Crossing(edge: IntPoint(x: x * 2 + 1, y: y * 2),
                                          point: CGPoint(x: px + fraction(tl, tr), y: py)))
                }
                if right {
                    edges.append(Crossing(edge: IntPoint(x: x * 2 + 2, y: y * 2 + 1),
                                          point: CGPoint(x: px + 1, y: py + fraction(tr, br))))
                }
                if bottom {
                    edges.append(Crossing(edge: IntPoint(x: x * 2 + 1, y: y * 2 + 2),
                                          point: CGPoint(x: px + fraction(bl, br), y: py + 1)))
                }
                if left {
                    edges.append(Crossing(edge: IntPoint(x: x * 2, y: y * 2 + 1),
                                          point: CGPoint(x: px, y: py + fraction(tl, bl))))
                }
                if edges.count == 2 {
                    link(edges[0], edges[1])
                } else if edges.count == 4 {
                    let centerSelected = Int(tl) + Int(tr) + Int(br) + Int(bl) > 510
                    if centerSelected == (tl >= 128) {
                        link(edges[0], edges[1])
                        link(edges[2], edges[3])
                    } else {
                        link(edges[0], edges[3])
                        link(edges[1], edges[2])
                    }
                }
            }
        }
        while let start = links.keys.first, let point = positions[start] {
            path.move(to: point)
            var current = start
            var previous: IntPoint?
            while let neighbors = links.removeValue(forKey: current),
                  let next = neighbors.first(where: { $0.edge != previous }) {
                if next.edge == start {
                    path.closeSubpath()
                    break
                }
                path.addLine(to: next.point)
                previous = current
                current = next.edge
            }
        }
        return path
    }

    private static func fraction(_ a: UInt8, _ b: UInt8) -> CGFloat {
        (127.5 - CGFloat(a)) / (CGFloat(b) - CGFloat(a))
    }
}
