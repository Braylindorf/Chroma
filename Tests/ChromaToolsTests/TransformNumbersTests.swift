import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Foundation
import Testing

/// The arithmetic between corners and numbers.
@Suite struct TransformNumbersTests {
    @MainActor @Test func aRefusedTurnKeepsTheBoxAndReadout() {
        let readout = TransformReadout(), ctx = MockToolContext()
        // The base box refuses every proposal.
        let box = TransformBox(source: CGRect(x: 5, y: 6, width: 20, height: 10),
                               projectiveRefusal: nil, mode: .scale, readout: readout)
        let start = readout.numbers
        for turn in [LayerTurn.clockwise90, .counterClockwise90, .half] {
            box.turn(turn, in: ctx)
            #expect(!box.changed)
            #expect(box.numbers == start && readout.numbers == start)
        }
    }

    private struct Random {
        var state: UInt64
        mutating func next(_ range: ClosedRange<Double>) -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + Double(state >> 12) / Double(UInt64(1) << 52) * (range.upperBound - range.lowerBound)
        }
    }

    private func corners(_ axes: TransformAxes, at center: CGPoint) -> [CGPoint] {
        CGRect(x: -0.5, y: -0.5, width: 1, height: 1).corners.map { center + axes.point($0) }
    }

    /// Numbers read from any box give that box back, flipped ones included, whichever angle they start from.
    @Test func numbersReadFromACornersGiveThemBack() {
        var random = Random(state: 11)
        var flips = 0
        for _ in 0..<5_000 {
            let size = CGSize(width: random.next(1...4_000), height: random.next(1...4_000))
            let a = CGPoint(x: random.next(-900...900), y: random.next(-900...900))
            let b = CGPoint(x: random.next(-900...900), y: random.next(-900...900))
            let area = a.x * b.y - a.y * b.x
            guard abs(area) > 0.02 * a.length * b.length, a.length > 1, b.length > 1 else { continue }
            if area < 0 { flips += 1 }
            var numbers = TransformNumbers()
            numbers.angle = random.next(-180...180)
            let start = numbers.axes(of: size)
            numbers.follow(TransformAxes(corners(TransformAxes(x: a, y: b), at: CGPoint(x: 70, y: -30))), from: start, of: size, turning: false)
            let back = numbers.axes(of: size)
            #expect(back.x.distance(to: a) < 1e-6 && back.y.distance(to: b) < 1e-6)
            #expect((numbers.width * numbers.height < 0) == (area < 0) || abs(numbers.horizontalSkew) + abs(numbers.verticalSkew) > 90)
            #expect(numbers.angle > -180 && numbers.angle <= 180)
        }
        #expect(flips > 1_000)
    }

    /// The other way: any numbers are still those after a scale, a turn or a skew of one side.
    @Test func eachGestureChangesOnlyItsOwnNumbers() {
        var random = Random(state: 5)
        for _ in 0..<2_000 {
            let size = CGSize(width: random.next(1...4_000), height: random.next(1...4_000))
            var numbers = TransformNumbers()
            numbers.width = random.next(5...300) * (random.next(0...1) < 0.5 ? -1 : 1)
            numbers.height = random.next(5...300) * (random.next(0...1) < 0.5 ? -1 : 1)
            numbers.angle = random.next(-179...180)
            numbers.horizontalSkew = random.next(-40...40)
            numbers.verticalSkew = random.next(-40...40)
            let start = numbers.axes(of: size)
            func expect(_ result: TransformNumbers, _ expected: TransformNumbers) {
                for field in TransformField.allCases { #expect(abs(result[field] - expected[field]) < 1e-7, "\(field)") }
            }
            var expected = numbers, result = numbers
            expected.width *= -1.7
            expected.height *= 0.4
            result.follow(TransformAxes(x: start.x * -1.7, y: start.y * 0.4), from: start, of: size, turning: false)
            expect(result, expected)

            let degrees = random.next(-170...170), turn = CGAffineTransform(rotationAngle: degrees * .pi / 180)
            expected = numbers
            expected.angle = TransformNumbers.turn(numbers.angle + degrees)
            result = numbers
            result.follow(TransformAxes(x: start.x.applying(turn), y: start.y.applying(turn)), from: start, of: size, turning: true)
            expect(result, expected)
        }
        // Pulling the right side of an upright box down is a vertical skew, not a turn.
        var pulled = TransformNumbers()
        let size = CGSize(width: 40, height: 20)
        pulled.follow(TransformAxes(x: CGPoint(x: 40, y: 40), y: CGPoint(x: 0, y: 20)), from: pulled.axes(of: size), of: size, turning: false)
        #expect(abs(pulled.verticalSkew - 45) < 1e-9 && pulled.angle == 0 && pulled.width == 100 && pulled.height == 100)
    }

    /// A box stood on its side keeps numbers that describe it.
    @Test func aBoxPulledOntoItsSideIsStillDescribed() {
        let size = CGSize(width: 40, height: 20)
        for (a, b) in [(CGPoint(x: 0, y: 40), CGPoint(x: -20, y: 0)), (CGPoint(x: 0, y: 40), CGPoint(x: 20, y: 3)), (CGPoint(x: 1e-4, y: 5), CGPoint(x: -3, y: 1e-5))] {
            var numbers = TransformNumbers()
            numbers.follow(TransformAxes(x: a, y: b), from: numbers.axes(of: size), of: size, turning: false)
            let back = numbers.axes(of: size)
            #expect(back.x.distance(to: a) < 1e-9 && back.y.distance(to: b) < 1e-9)
        }
    }

    @Test func shownNumbersRoundAndAnglesGoRoundOnce() {
        for (angle, shown) in [(0.0, 0.0), (180, 180), (-180, 180), (270, -90), (-270, 90), (720, 0), (33.336, 33.34)] {
            #expect(TransformNumbers.shown(angle, .angle) == shown)
        }
        #expect(TransformNumbers.shown(270, .width) == 270)
    }

    @Test func aReferencePointKeepsItsPlaceOnTheBox() {
        let quad = [CGPoint(x: 3, y: 4), CGPoint(x: 43, y: 14), CGPoint(x: 35, y: 50), CGPoint(x: -5, y: 40)]
        let handles = BoxHandles.points(quad)
        for (anchor, handle) in [(Anchor.topLeft, 0), (.top, 1), (.topRight, 2), (.right, 3), (.bottomRight, 4), (.bottom, 5), (.bottomLeft, 6), (.left, 7)] {
            #expect(TransformReference.anchor(anchor).position(in: quad) == handles[handle])
            let axes = TransformAxes(quad), center = TransformReference.center.position(in: quad)
            #expect((center + axes.point(TransformReference.anchor(anchor).offset)).distance(to: handles[handle]) < 1e-9)
        }
        let p = CGPoint(x: 77, y: -12), axes = TransformAxes(quad)
        let free = TransformReference.free(axes.offset(p - TransformReference.center.position(in: quad)))
        #expect(free.position(in: quad).distance(to: p) < 1e-9)
        #expect(free.position(in: quad.map { $0 + CGPoint(x: 5, y: 6) }).distance(to: p + CGPoint(x: 5, y: 6)) < 1e-9)
    }

    @Test func optionsSavedWithoutTheLinkKeepProportions() throws {
        let options = SelectionOptions()
        #expect(options.linksTransformSize)
        let saved = try JSONEncoder().encode(options)
        #expect(!String(decoding: saved, as: UTF8.self).contains("ransformSize"))
        var apart = options
        apart.linksTransformSize = false
        #expect(try JSONDecoder().decode(SelectionOptions.self, from: JSONEncoder().encode(apart)) == apart)
    }
}
