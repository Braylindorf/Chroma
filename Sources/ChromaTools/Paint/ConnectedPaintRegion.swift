import ChromaCore

/// Four-connected scanline traversal. The predicate marks every examined pixel
/// so each run needs only its span on the two neighbouring rows.
enum ConnectedPaintRegion {
    private struct Run {
        let y: Int
        let left: Int
        let right: Int
    }

    static func visit(from seed: IntPoint, in bounds: IntRect, shouldContinue: () -> Bool = { true },
                      match: (Int, Int) -> Bool) {
        guard bounds.contains(seed) else { return }
        func grow(_ x: Int, _ y: Int) -> Run? {
            guard match(x, y) else { return nil }
            var left = x, right = x
            while left > bounds.minX, match(left - 1, y) { left -= 1 }
            while right + 1 < bounds.maxX, match(right + 1, y) { right += 1 }
            return Run(y: y, left: left, right: right)
        }
        guard let first = grow(seed.x, seed.y) else { return }
        var pending = [first]
        while let run = pending.popLast(), shouldContinue() {
            for y in (run.y - 1)...(run.y + 1) where y >= bounds.minY && y < bounds.maxY && y != run.y {
                var x = run.left
                while x <= run.right {
                    if let next = grow(x, y) {
                        pending.append(next)
                        x = next.right + 1
                    } else {
                        x += 1
                    }
                }
            }
        }
    }
}
