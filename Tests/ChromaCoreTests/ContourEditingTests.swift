import ChromaCore
import CoreGraphics
import Testing

@Suite struct ContourEditingTests {
    private func box(_ operation: PathOperation? = nil, _ rule: PathComponentFillRule? = nil, x: CGFloat = 0) -> Subpath {
        Subpath(anchors: [(x, 0), (x + 10, 0), (x + 10, 10), (x, 10)].map { PathAnchor(CGPoint(x: $0.0, y: $0.1)) }, isClosed: true,
                operation: operation, fillRule: rule)
    }

    @Test func contoursTakeTheirComponentsOperation() {
        #expect([box(), box(), box(.subtract), box(), box(.exclude)].operations == [.combine, .combine, .subtract, .subtract, .exclude])
        #expect([Subpath]().operations.isEmpty)
    }

    /// A selected contour leaves its component with the rule it had, and the next one left behind restarts it.
    @Test func settingSplitsOnlyTheComponentsThatChange() {
        let source = [box(), box(), box(), box(), box(.subtract, .evenOdd), box(), box(), box()]
        func changed(_ operation: PathOperation, _ selected: Set<Int>) -> [String] {
            source.setting(operation, for: selected).map { "\($0.operation?.rawValue ?? "-")\($0.fillRule == .evenOdd ? "/eo" : "")" }
        }
        #expect(changed(.subtract, [1]) == ["-", "subtract", "combine", "-", "subtract/eo", "-", "-", "-"])
        #expect(changed(.intersect, [5]) == ["-", "-", "-", "-", "subtract/eo", "intersect/eo", "subtract/eo", "-"])
        #expect(changed(.exclude, [4]) == ["-", "-", "-", "-", "exclude/eo", "subtract/eo", "-", "-"])
        #expect(changed(.exclude, [3, 5, 6, 7]) == ["-", "-", "-", "exclude", "subtract/eo", "exclude/eo", "exclude/eo", "exclude/eo"])
        #expect(changed(.subtract, [0, 6]) == ["subtract", "combine", "-", "-", "subtract/eo", "-", "-", "-"], "6 subtracts already")
        #expect(source.setting(.combine, for: [0, 1, 2]) == source && source.setting(.subtract, for: [4, 5, 7]) == source)
        #expect(source.setting(.exclude, for: []) == source && source.setting(.exclude, for: [99]) == source)
    }

    /// A contour's own rule counts only where it starts a component.
    @Test func aContourThatLeavesKeepsItsComponentsRuleNotItsOwn() {
        let split = [box(), box(nil, .evenOdd), box(nil, .evenOdd)].setting(.exclude, for: [1])
        #expect(split.map(\.fillRule) == [nil, nil, nil] && split.map(\.operation) == [nil, .exclude, .combine])
    }

    @Test func mergingIsStableOnManyContours() throws {
        let contours = (0..<40).map { box($0 % 3 == 2 ? .exclude : nil, x: CGFloat($0) * 7.3) }
        guard case .contours(let merged) = MergedContours(contours, startsFilled: false, canvas: .zero) else {
            Issue.record("expected an outline")
            return
        }
        #expect(MergedContours(merged, startsFilled: false, canvas: .zero) == .unchanged)
        #expect(MergedContours([], startsFilled: false, canvas: .zero) == .empty)
        // An even-odd hole that runs the same way needs its rule, so there is something to merge.
        let hole = Subpath(anchors: [(2, 2), (8, 2), (8, 8), (2, 8)].map { PathAnchor(CGPoint(x: $0.0, y: $0.1)) }, isClosed: true)
        guard case .contours(let ring) = MergedContours([box(nil, .evenOdd), hole], startsFilled: false, canvas: .zero) else {
            Issue.record("expected a ring")
            return
        }
        let ringPath = VectorPath(name: "Ring", subpaths: ring).cgPath
        #expect(ring.allSatisfy { $0.fillRule == nil } && ringPath.contains(CGPoint(x: 1, y: 1)) && !ringPath.contains(CGPoint(x: 5, y: 5)))
        #expect(MergedContours([box()], startsFilled: true, canvas: CGRect(x: 0, y: 0, width: 5, height: 5)) != .unchanged)
    }

    /// Merged contours draw the same area without operations, and have nothing left to merge.
    @Test func mergingKeepsTheAreaAndSettles() {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func random(_ range: ClosedRange<Double>) -> CGFloat {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return CGFloat(range.lowerBound + Double(state % 1_000_003) / 1_000_003 * (range.upperBound - range.lowerBound))
        }
        let operations: [PathOperation?] = [nil, .combine, .subtract, .intersect, .exclude]
        let canvas = CGRect(x: -500, y: -500, width: 2000, height: 2000)
        var merges = 0, unsettled = 0, misses = 0, specks = 0
        for round in 0..<4000 {
            // Straight edges anywhere, on a grid where many coincide, and curves.
            let onGrid = round % 3 == 0, curved = round % 3 == 1
            func place(_ v: CGFloat) -> CGFloat { onGrid ? (v / 50).rounded() * 50 : v }
            let contours = (0..<Int(random(1...8.9))).map { _ in
                let x = place(random(0...800)), y = place(random(0...800)), w = place(random(50...300)), h = place(random(50...300))
                let corners = [CGPoint(x: x, y: y), CGPoint(x: x + w, y: y), CGPoint(x: x + w, y: y + h), CGPoint(x: x, y: y + h)]
                func handle(_ p: CGPoint) -> CGPoint { curved ? CGPoint(x: p.x + random(-60...60), y: p.y + random(-60...60)) : p }
                return Subpath(anchors: corners.map { PathAnchor($0, in: handle($0), out: handle($0)) }, isClosed: true,
                               operation: operations[Int(random(0...4.99))])
            }
            var path = VectorPath(name: "Path", subpaths: contours)
            path.initialFill = false
            guard case .contours(let merged) = MergedContours(contours, startsFilled: false, canvas: .zero) else { continue }
            merges += 1
            if MergedContours(merged, startsFilled: false, canvas: .zero) != .unchanged { unsettled += 1 }
            for anchors in merged.map(\.anchors) {
                // A segment this short can't be seen or clicked.
                specks += anchors.indices.filter { i in
                    let next = anchors[(i + 1) % anchors.count]
                    return [anchors[i].outHandle, next.inHandle, next.point].allSatisfy { $0.distance(to: anchors[i].point) < 4e-5 }
                }.count
            }
            let before = path.filledPath(in: canvas), after = VectorPath(name: "Path", subpaths: merged).cgPath
            for _ in 0..<60 {
                // Coordinates off the grid, where no straight edge is.
                let p = CGPoint(x: random(-50...1150).rounded() + 0.37, y: random(-50...1150).rounded() + 0.41)
                if before.contains(p) != after.contains(p) { misses += 1 }
            }
        }
        #expect(merges > 2000 && unsettled == 0 && misses == 0 && specks == 0, "\(merges) merges, \(unsettled) unsettled, \(misses) points, \(specks) specks")
    }
}
