import ChromaCore
@testable import ChromaTools
import Testing

@Suite struct SelectionRefineTests {
    private let size = IntSize(width: 64, height: 48)
    private var square: Selection { Selection(rect: IntRect(x: 16, y: 12, width: 32, height: 24), canvas: size) }

    @Test func identityLeavesTheSelectionUnchanged() {
        #expect(SelectionRefinement().isIdentity)
        let selection = square
        #expect(SelectionOps.refine(selection, SelectionRefinement()) == selection)
    }

    @Test func edgeCurveKeepsTheEndsAndMovesTheMidpoint() {
        for (contrast, shift) in [(0.0, 0.0), (0.5, 0.0), (1.0, 0.0), (0.0, 1.0), (0.0, -1.0), (0.7, -0.4)] {
            let curve = SelectionOps.edgeCurve(contrast: contrast, shiftEdge: shift)
            #expect(curve[0] == 0 && curve[255] == 255)
            #expect(zip(curve, curve.dropFirst()).allSatisfy { $0 <= $1 }, "curve must not decrease")
        }
        #expect(SelectionOps.edgeCurve(contrast: 0, shiftEdge: 0) == (0...255).map { UInt8($0) })
        // Positive Shift Edge raises partial coverage (the edge moves out); negative lowers it.
        #expect(SelectionOps.edgeCurve(contrast: 0, shiftEdge: 0.5)[128] > 128)
        #expect(SelectionOps.edgeCurve(contrast: 0, shiftEdge: -0.5)[128] < 128)
        // Full contrast is a hard threshold at 50%.
        let hard = SelectionOps.edgeCurve(contrast: 1, shiftEdge: 0)
        #expect(hard[1...254].allSatisfy { $0 == 0 || $0 == 255 })
        #expect(hard[100] == 0 && hard[200] == 255)
    }

    @Test func featherThenContrastRestoresAHardEdge() {
        let soft = SelectionOps.refine(square, SelectionRefinement(feather: 6))
        #expect(soft.mask.data.contains { $0 > 0 && $0 < 255 })
        let hard = SelectionOps.refine(square, SelectionRefinement(feather: 6, contrast: 1))
        #expect(hard.isHardEdged)
        #expect(hard.mask[32, 24] == 255 && hard.mask[2, 2] == 0)
    }

    /// Both skip pixels that can't change the answer, so they are compared with a look at every pixel.
    @Test func boundsAndHardEdgesCountEveryPixel() {
        var state: UInt64 = 7
        func pick(_ range: ClosedRange<Int>) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + Int(state >> 33) % range.count
        }
        for _ in 0..<400 {
            let size = IntSize(width: pick(1...70), height: pick(1...20))
            var mask = GrayBuffer(size: size)
            for _ in 0..<pick(0...6) { mask[pick(0...size.width - 1), pick(0...size.height - 1)] = [1, 254, 255, 255, 255, 255][pick(0...5)] }
            let area = IntRect(x: pick(-9...40), y: pick(-9...12), width: pick(0...60), height: pick(0...20))
            func scan(_ area: IntRect) -> IntRect? {
                (0..<size.area).reduce(nil as IntRect?) { found, i in
                    let pixel = IntRect(x: i % size.width, y: i / size.width, width: 1, height: 1)
                    return mask.data[i] != 0 && area.contains(pixel) ? found.union(pixel) : found
                }
            }
            #expect(mask.nonZeroBounds() == scan(mask.bounds))
            #expect(mask.nonZeroBounds(in: area) == scan(area))
            #expect(Selection(mask: mask).isHardEdged == mask.data.allSatisfy { $0 == 0 || $0 == 255 })
        }
    }

    @Test func shiftEdgeGrowsAndShrinksASoftSelection() {
        let base = SelectionOps.refine(square, SelectionRefinement(feather: 8))
        let grown = SelectionOps.refine(square, SelectionRefinement(feather: 8, shiftEdge: 0.6))
        let shrunk = SelectionOps.refine(square, SelectionRefinement(feather: 8, shiftEdge: -0.6))
        func total(_ s: Selection) -> Int { s.mask.data.reduce(0) { $0 + Int($1) } }
        #expect(total(grown) > total(base) && total(base) > total(shrunk))
        // Pixels with no coverage stay unselected, however far the edge shifts.
        #expect(grown.mask[0, 0] == 0)
    }

    @Test func emptyAndExtremeInputsAreSafe() {
        let empty = Selection(size: size)
        #expect(SelectionOps.refine(empty, SelectionRefinement(feather: 10, contrast: 1)).isEmpty)
        let wild = SelectionRefinement(smooth: .nan, feather: .infinity, contrast: .nan, shiftEdge: -.infinity)
        _ = SelectionOps.refine(square, wild)
        let scaled = SelectionRefinement(smooth: 10, feather: 20, contrast: 0.3, shiftEdge: 0.2).scaled(by: 0.25)
        #expect(scaled.smooth == 2.5 && scaled.feather == 5 && scaled.contrast == 0.3 && scaled.shiftEdge == 0.2)
    }

    @Test func downsampledMaskFitsTheLongerSide() {
        let big = Selection(rect: IntRect(x: 0, y: 0, width: 1000, height: 400), canvas: IntSize(width: 2000, height: 800))
        let (mask, scale) = SelectionOps.downsampledMask(big, maxSide: 500)
        #expect(mask.width == 500 && mask.height == 200 && scale == 0.25)
        #expect(mask[100, 50] == 255 && mask[400, 50] == 0)
        #expect(SelectionOps.downsampledMask(square, maxSide: 512).scale == 1)
    }
}
