import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// Path Selection's Combine, Subtract, Intersect, Exclude and Merge, pressed in the options bar a person sees.
@MainActor @Suite(.serialized) struct PathSelectionContourTests {
    private nonisolated static let size = IntSize(width: 200, height: 180)
    private nonisolated static let turned = CGAffineTransform(translationX: 60, y: 10).rotated(by: .pi / 6).scaledBy(x: 1.5, y: 0.75)
    private static let segments = ["Combine", "Subtract", "Intersect", "Exclude"]

    enum Target: CaseIterable { case workPath, savedPath, shape, turnedShape }

    @MainActor private final class Bench {
        let f: PenShapeFixture
        let bar: HostedPanel
        let map: CGAffineTransform
        var s: EditorSession { f.session }
        let isShape: Bool

        init(_ subpaths: [Subpath], on target: Target, mode: ColorMode = .rgb, depth: BitDepth = .eight, scheme: ColorScheme = .light,
             configure: (inout ChromaCore.Document) -> Void = { _ in }) throws {
            var document: ChromaCore.Document
            if mode == .cmyk {
                document = .init(size: PathSelectionContourTests.size, inkFormat: depth == .eight ? .cmyk8 : .cmyk16, profile: try .generic(),
                                 background: .paper(depth == .eight ? .cmyk8 : .cmyk16))
            } else {
                document = .init(size: PathSelectionContourTests.size, background: .clear)
                if mode != .rgb || depth != .eight { document.convertColorMode(to: mode, depth: depth) }
            }
            map = target == .turnedShape ? PathSelectionContourTests.turned : .identity
            isShape = target == .shape || target == .turnedShape
            switch target {
            case .workPath: document.editPath(VectorPath(name: "Work Path", subpaths: subpaths))
            case .savedPath:
                let path = VectorPath(name: "Path 1", subpaths: subpaths)
                document.paths = [path]
                document.activePathID = path.id
            case .shape, .turnedShape:
                var shape = ShapeContent(kind: .cubicPath(try #require(CubicOutline(subpaths: subpaths))), rect: .zero, fill: .white)
                shape.transform = map
                let raster = ShapeRenderer.render(shape, colorSpace: document.colorSpace, format: document.pixelFormat)
                let layer = Layer(name: "Curve", content: .shape(shape, rendered: raster))
                document.layers.append(layer)
                document.setActiveLayer(layer.id)
            }
            configure(&document)
            f = try PenShapeFixture(document)
            f.session.setActiveTool(.pathSelection)
            bar = HostedPanel(OptionsBar().environment(f.session).environment(f.session.app).environment(\.colorScheme, scheme),
                              size: CGSize(width: 900, height: OptionMetrics.barHeight))
            bar.window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            bar.settle()
        }

        var subpaths: [Subpath] { isShape ? f.outline ?? [] : s.document.activePath?.subpaths ?? [] }
        var operations: [PathOperation?] { subpaths.map(\.operation) }
        var rules: [PathComponentFillRule?] { subpaths.map(\.fillRule) }

        func select(_ points: CGPoint...) {
            for (i, point) in points.enumerated() {
                let p = point.applying(map)
                f.click(p.x, p.y, i == 0 ? [] : .shift)
            }
            bar.settle()
        }
        func press(_ label: String) throws {
            try #require(bar.wait { self.bar.button(label)?.isEnabled == true }, "\(label) is missing or disabled: \(bar.button(label)?.help ?? "none")")
            try #require(bar.press(label))
        }
        func shows(_ chosen: String?) -> Bool {
            bar.wait {
                let buttons = PathSelectionContourTests.segments.compactMap { self.bar.button($0) }
                let selected = buttons.filter { $0.node.value(forKey: "accessibilitySelected") as? Bool == true }.map(\.label)
                return buttons.count == 4 && buttons.allSatisfy(\.isEnabled) && selected == (chosen.map { [$0] } ?? [])
            }
        }
        func refuses(_ labels: [String], _ reason: String) -> Bool {
            bar.wait { labels.allSatisfy { label in
                guard let button = self.bar.button(label) else { return false }
                let hint = button.node.responds(to: NSSelectorFromString("accessibilityHint")) ? button.node.value(forKey: "accessibilityHint") as? String : nil
                return !button.isEnabled && (button.help + (hint ?? "")).contains(reason)
            } }
        }

        /// How much of each pixel the contours cover: in a pixel selection made from a path, or in a shape's pixels.
        func coverage() throws -> (CGPoint) -> Double {
            if isShape {
                let raster = try #require(f.raster), map = map
                return { Double(raster.pixel(atDocument: $0.applying(map).intPoint).w) }
            }
            let path = try #require(s.document.activePath)
            let mask = try #require(PathOps.selection(from: path, canvas: s.document.size, feather: 0, antiAlias: true,
                                                      combining: nil, mode: .replace)).mask
            return { Double(mask[Int($0.x), Int($0.y)]) / 255 }
        }
        func covers(_ points: [CGPoint]) throws -> [Bool] {
            let coverage = try coverage()
            return points.map { coverage($0) > 0.5 }
        }
        func close() { bar.close() }
    }

    private static func square(_ x: CGFloat, _ y: CGFloat, _ side: CGFloat = 40, _ operation: PathOperation? = nil,
                               _ rule: PathComponentFillRule? = nil) -> Subpath {
        let corners = [(x, y), (x + side, y), (x + side, y + side), (x, y + side)]
        return Subpath(anchors: corners.map { PathAnchor(CGPoint(x: $0.0, y: $0.1)) }, isClosed: true, operation: operation, fillRule: rule)
    }
    private static func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ operation: PathOperation? = nil) -> Subpath {
        let k = r * 4 * (sqrt(2) - 1) / 3
        func anchor(_ dx: CGFloat, _ dy: CGFloat) -> PathAnchor {
            let p = CGPoint(x: x + dx * r, y: y + dy * r)
            return PathAnchor(p, in: CGPoint(x: p.x + dy * k, y: p.y - dx * k), out: CGPoint(x: p.x - dy * k, y: p.y + dx * k), kind: .smooth)
        }
        return Subpath(anchors: [anchor(1, 0), anchor(0, 1), anchor(-1, 0), anchor(0, -1)], isClosed: true, operation: operation)
    }

    // Squares from 10 to 50 and from 30 to 70 in both directions: they overlap from 30 to 50.
    private static let pair = [square(10, 10), square(30, 30)]
    private static let onlyFirst = CGPoint(x: 20, y: 20), both = CGPoint(x: 40, y: 40), onlySecond = CGPoint(x: 60, y: 60)
    private static let neither = CGPoint(x: 60, y: 20)
    private static let samples = [onlyFirst, both, onlySecond, neither]

    // MARK: Operations

    @Test(arguments: Target.allCases)
    func twoSquaresCombineAsEachSegmentSays(target: Target) throws {
        let b = try Bench(Self.pair, on: target)
        defer { b.close() }
        #expect(b.refuses(Self.segments, "Click a contour to select it first."))
        #expect(try b.covers(Self.samples) == [true, true, true, false])
        b.select(Self.onlySecond)
        #expect(b.shows("Combine"), "contours drawn one after another add up")

        let table: [(String, PathOperation, [Bool])] = [
            ("Subtract", .subtract, [true, false, false, false]),
            ("Intersect", .intersect, [false, true, false, false]),
            ("Exclude", .exclude, [true, false, true, false]),
            ("Combine", .combine, [true, true, true, false])
        ]
        for (i, (label, operation, expected)) in table.enumerated() {
            try b.press(label)
            #expect(b.operations == [nil, operation] && b.f.step == i + 1, "\(label)")
            #expect(try b.covers(Self.samples) == expected, "\(label)")
            #expect(b.shows(label), "the contour stays selected")
            #expect(b.s.history.current.name == "\(label) Contours")
            #expect(b.subpaths.map(\.anchors) == Self.pair.map(\.anchors))
            if b.isShape { try b.f.checkPixels(label) }
            // What is chosen already changes nothing.
            try b.press(label)
            #expect(b.f.step == i + 1)
        }
        b.s.undo()
        #expect(b.operations == [nil, .exclude] && b.shows("Exclude"))
        for _ in 0..<3 { b.s.undo() }
        #expect(b.subpaths == Self.pair && b.f.step == 0 && b.shows("Combine"))
        #expect(try b.covers(Self.samples) == [true, true, true, false])
        // The selection survives Undo, so another choice needs no click.
        try b.press("Subtract")
        #expect(b.operations == [nil, .subtract] && b.f.step == 1)
        b.s.undo()
        b.s.redo()
        #expect(b.operations == [nil, .subtract] && b.shows("Subtract"))
        #expect(try b.covers(Self.samples) == [true, false, false, false])
        b.f.checkSettled()
    }

    private nonisolated static let modes = [ColorMode.rgb, .grayscale, .lab, .cmyk].flatMap { mode in mode.supportedDepths.map { (mode, $0) } }

    @Test(arguments: modes)
    func everyModeAndDepth(mode: ColorMode, depth: BitDepth) throws {
        for target in mode == .cmyk ? [Target.savedPath] : [.savedPath, .turnedShape] {
            let b = try Bench(Self.pair, on: target, mode: mode, depth: depth)
            defer { b.close() }
            #expect(b.s.document.colorMode == mode && b.s.document.bitDepth == depth)
            b.select(Self.onlySecond)
            try b.press("Subtract")
            #expect(b.operations == [nil, .subtract])
            #expect(try b.covers(Self.samples) == [true, false, false, false])
            try b.press("Merge contours")
            #expect(b.operations == [nil])
            #expect(try b.covers(Self.samples) == [true, false, false, false])
            if b.isShape { try b.f.checkPixels() }
            b.s.undo()
            b.s.undo()
            #expect(b.subpaths == Self.pair)
            #expect(try b.covers(Self.samples) == [true, true, true, false])
            b.f.checkSettled()
        }
    }

    private static let row = [square(10, 10, 30), square(50, 10, 30), square(90, 10, 30), square(130, 10, 30)]

    /// Contours drawn with the Pen share a component. The one that changes leaves it, and those after it keep their part.
    @Test(arguments: [Target.savedPath, .shape])
    func aContourLeavesItsComponentAloneAndTheRestKeepTheirPart(target: Target) throws {
        let b = try Bench(Self.row, on: target)
        defer { b.close() }
        b.select(CGPoint(x: 65, y: 25))
        try b.press("Subtract")
        #expect(b.operations == [nil, .subtract, .combine, nil] && b.rules == [nil, nil, nil, nil])
        #expect(try b.covers([CGPoint(x: 25, y: 25), CGPoint(x: 65, y: 25), CGPoint(x: 105, y: 25), CGPoint(x: 145, y: 25)]) == [true, false, true, true])
        b.s.undo()
        #expect(b.subpaths == Self.row)

        // Two that are not neighbors each leave, and each is followed by one that stays.
        b.select(CGPoint(x: 25, y: 25), CGPoint(x: 105, y: 25))
        #expect(b.shows("Combine"))
        try b.press("Exclude")
        #expect(b.operations == [.exclude, .combine, .exclude, .combine] && b.f.step == 1)
        #expect(b.shows("Exclude"))

        // Selected contours that differ show no choice, and choosing one changes only those that aren't it already.
        b.select(CGPoint(x: 65, y: 25), CGPoint(x: 105, y: 25))
        #expect(b.shows(nil))
        try b.press("Combine")
        #expect(b.operations == [.exclude, .combine, .combine, .combine] && b.shows("Combine") && b.f.step == 2)
    }

    /// Outer square, hole and island of one even-odd component, after a base it cuts. The island touches nothing else.
    @Test func anEvenOddComponentKeepsItsRule() throws {
        let contours = [Self.square(10, 10, 120), Self.square(20, 20, 100, .subtract, .evenOdd), Self.square(40, 40, 60), Self.square(55, 55, 30)]
        let ring = CGPoint(x: 30, y: 30), hole = CGPoint(x: 47, y: 70), island = CGPoint(x: 70, y: 70), rim = CGPoint(x: 15, y: 70)
        for target in [Target.workPath, .turnedShape] {
            let b = try Bench(contours, on: target)
            defer { b.close() }
            #expect(try b.covers([rim, ring, hole, island]) == [true, false, true, false])
            b.select(hole)
            #expect(b.shows("Subtract"), "a contour without an operation has its component's")
            try b.press("Exclude")
            #expect(b.operations == [nil, .subtract, .exclude, .subtract] && b.rules == [nil, .evenOdd, .evenOdd, .evenOdd])
            // The base loses the outer square, gets the middle one back and then loses the island.
            #expect(try b.covers([rim, ring, hole, island]) == [true, false, true, false])
            b.s.undo()
            #expect(b.subpaths == contours)
            // Without its hole the outer square cuts everything inside it, and the two left are a ring of their own.
            b.select(ring)
            try b.press("Intersect")
            #expect(b.operations == [nil, .intersect, .subtract, nil] && b.rules == [nil, .evenOdd, .evenOdd, nil])
            #expect(try b.covers([rim, ring, hole, island]) == [false, true, false, true])
        }
    }

    /// Nothing comes before the first contour. The help says what that does, and it does it.
    @Test func theFirstContourSaysWhatItDoes() throws {
        for target in [Target.workPath, .shape] {
            let b = try Bench(Self.pair, on: target)
            defer { b.close() }
            b.select(Self.onlySecond)
            #expect(b.bar.button("Subtract")?.help == "Cut the selected contours out of the area before them")
            b.select(Self.onlyFirst)
            let wholeCanvas = target == .workPath
            let subtract = wholeCanvas ? "The first contour is cut out of the whole canvas." : "The first contour has nothing before it, so it fills nothing."
            #expect(b.bar.wait { b.bar.button("Subtract")?.help.hasSuffix(subtract) == true }, "\(b.bar.button("Subtract")?.help ?? "")")
            #expect(b.bar.button("Intersect")?.help.hasSuffix("The first contour has nothing before it, so it fills nothing.") == true)
            try b.press("Subtract")
            #expect(b.operations == [.subtract, .combine])
            #expect(try b.covers(Self.samples) == [false, true, true, wholeCanvas])
            try b.press("Intersect")
            #expect(try b.covers(Self.samples) == [false, true, true, false])
        }
    }

    @Test func operationsAndMergedContoursSurviveSavingAndReopening() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("contours-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for target in Target.allCases {
            let b = try Bench(Self.row, on: target)
            defer { b.close() }
            b.select(CGPoint(x: 65, y: 25))
            for label in ["Exclude", "Merge contours"] {
                try b.press(label)
                let url = folder.appendingPathComponent("\(target)-\(label).chroma")
                try DocumentIO.writeNative(b.s.document, to: url)
                let read = try DocumentIO.read(from: url)
                let stored = b.isShape ? PenShapeFixture.outline(read.activeLayer) : read.activePath?.subpaths
                #expect(stored == b.subpaths && stored?.map(\.operation) == (label == "Exclude" ? [nil, .exclude, .combine, nil] : [nil, nil, nil, nil]))
            }
        }
    }

    // MARK: Merge

    @Test(arguments: [Target.workPath, .savedPath, .shape, .turnedShape])
    func mergeKeepsCurvesAndCoverage(target: Target) throws {
        let circles = [Self.circle(60, 60, 45), Self.circle(95, 70, 35, .subtract), Self.circle(45, 55, 12, .exclude)]
        let b = try Bench(circles, on: target)
        defer { b.close() }
        let points = stride(from: 5.5, to: 135, by: 1).flatMap { y in stride(from: 5.5, to: 135, by: 1).map { CGPoint(x: $0, y: y) } }
        let before = try b.coverage()
        let raster = b.f.raster
        try b.press("Merge contours")
        let merged = b.subpaths
        #expect(merged.count == 2 && merged.allSatisfy { $0.isClosed && $0.operation == nil && $0.fillRule == nil })
        #expect(merged.flatMap(\.anchors).count <= 12, "cubic curves, not chords: \(merged.map(\.anchors.count))")
        #expect(merged.flatMap(\.anchors).allSatisfy { $0.hasInHandle && $0.hasOutHandle })
        #expect(merged.flatMap(\.anchors).contains { $0.kind == .smooth } && merged.flatMap(\.anchors).filter { $0.kind == .corner }.count == 2,
                "only where the circles cross is there a corner")
        if b.isShape {
            let after = try #require(b.f.raster), drawn = try #require(raster)
            var worst: Float = 0
            for y in 0..<Self.size.height {
                for x in 0..<Self.size.width {
                    worst = max(worst, abs(after.pixel(atDocument: IntPoint(x: x, y: y)).w - drawn.pixel(atDocument: IntPoint(x: x, y: y)).w))
                }
            }
            #expect(worst <= 2.0 / 255)
            try b.f.checkPixels()
        } else {
            let after = try b.coverage()
            #expect(points.map { abs(before($0) - after($0)) }.max() ?? 1 <= 2.0 / 255)
        }
        #expect(b.f.step == 1 && b.s.history.current.name == "Merge Contours")
        #expect(b.shows("Combine"), "the outline is selected")
        #expect(b.refuses(["Merge contours"], "The contours are already merged."))
        b.s.undo()
        #expect(b.subpaths == circles)
        b.s.redo()
        #expect(b.subpaths == merged)
        b.f.checkSettled()
    }

    /// A stroke follows the area's edge, so it stays where it was, as do the layer's transform, effects and mask.
    @Test(arguments: StrokeAlignment.allCases)
    func mergeKeepsAStrokedTransformedMaskedShape(alignment: StrokeAlignment) throws {
        let b = try Bench([Self.circle(45, 45, 30), Self.square(45, 45, 45, .subtract)], on: .turnedShape) { document in
            guard let id = document.activeLayerID, var shape = document.activeLayer?.shapeContent else { return }
            shape.fill = RGBA(r: 0.2, g: 0.4, b: 0.9, a: 0.5)
            shape.stroke = RGBA(r: 1, g: 0, b: 0)
            shape.strokeWidth = 6
            shape.strokeAlignment = alignment
            let raster = ShapeRenderer.render(shape, colorSpace: document.colorSpace, format: document.pixelFormat)
            var mask = LayerMask(size: document.size, fill: 180)
            mask.isLinked = true
            var style = LayerStyle()
            style.dropShadow = DropShadowEffect()
            document.updateLayer(id) {
                $0.content = .shape(shape, rendered: raster)
                $0.mask = mask
                $0.style = style
            }
        }
        defer { b.close() }
        let before = try #require(b.f.active), print = LayerPrint(before), drawn = try #require(before.raster)
        try b.press("Merge contours")
        let after = try #require(b.f.active), raster = try #require(after.raster)
        let old = try #require(before.shapeContent)
        var expected = try #require(after.shapeContent)
        #expect(expected.kind != old.kind && b.subpaths.count == 1 && b.operations == [nil])
        expected.kind = old.kind
        #expect(expected == old && after.style == before.style && LayerPrint(after).mask == print.mask && after.mask?.isLinked == true)
        var worst: Float = 0
        for y in 0..<Self.size.height {
            for x in 0..<Self.size.width {
                let d = raster.pixel(atDocument: IntPoint(x: x, y: y)) - drawn.pixel(atDocument: IntPoint(x: x, y: y))
                worst = max(worst, [d.x, d.y, d.z, d.w].map(abs).max() ?? 0)
            }
        }
        // Straight edges are stored as curves, so antialiasing rounds the stroke's edge pixels a little differently.
        #expect(worst <= 10.0 / 255, "\(worst * 255) levels")
        try b.f.checkPixels()
        b.s.undo()
        #expect(b.f.active.map(LayerPrint.init) == print)
        b.f.checkSettled()
    }

    /// A path that starts filled covers the canvas outside its first contour. Merge writes that area, and only that.
    @Test func mergeBoundsAnInvertedPathByTheCanvas() throws {
        let b = try Bench([Self.square(10, 10, 40, .subtract)], on: .savedPath) { $0.paths[0].initialFill = true }
        defer { b.close() }
        let points = [Self.onlyFirst, Self.neither, CGPoint(x: 199, y: 179)]
        #expect(try b.covers(points) == [false, true, true])
        try b.press("Merge contours")
        #expect(b.s.document.activePath?.initialFill == nil && b.operations == [nil, nil])
        #expect(try b.covers(points) == [false, true, true])
        b.s.undo()
        #expect(b.s.document.activePath?.initialFill == true)
    }

    /// A shape made from such a path keeps the canvas it was made on as its bounds until a merge writes them.
    @Test func mergeBoundsAnInvertedShapeByItsCanvas() throws {
        let bounds = CGRect(x: 0, y: 0, width: 120, height: 100)
        let b = try Bench([Self.square(10, 10, 40, .subtract)], on: .shape) { document in
            guard let id = document.activeLayerID, var shape = document.activeLayer?.shapeContent else { return }
            shape.initialPathFillBounds = bounds
            let raster = ShapeRenderer.render(shape, colorSpace: document.colorSpace, format: document.pixelFormat)
            document.updateLayer(id) { $0.content = .shape(shape, rendered: raster) }
        }
        defer { b.close() }
        func filled() -> [Bool] {
            [Self.onlyFirst, Self.neither, CGPoint(x: 130, y: 50)].map { (b.f.active?.raster?.pixel(atDocument: IntPoint(x: Int($0.x), y: Int($0.y))).w ?? -1) == 1 }
        }
        #expect(filled() == [false, true, false])
        try b.press("Merge contours")
        #expect(b.f.active?.shapeContent?.initialPathFillBounds == nil && b.operations == [nil, nil])
        #expect(filled() == [false, true, false])
        try b.f.checkPixels()
        #expect(b.refuses(["Merge contours"], "The contours are already merged."))
        b.s.undo()
        #expect(b.f.active?.shapeContent?.initialPathFillBounds == bounds && filled() == [false, true, false])
    }

    @Test func mergeNeedsSomethingToChangeAndAnArea() throws {
        var midpoint = Self.square(10, 10)
        midpoint.anchors.insert(PathAnchor(CGPoint(x: 30, y: 10)), at: 1)
        let hole = Subpath(anchors: Self.square(20, 20, 20).anchors.reversed(), isClosed: true)
        let simple: [[Subpath]] = [[Self.square(10, 10)], [midpoint], [Self.circle(60, 60, 45)], Self.row, [Self.square(10, 10), hole],
                                   [Self.square(10, 10, 40, .combine)]]
        for (i, contours) in simple.enumerated() {
            for target in [Target.workPath, .shape] {
                let b = try Bench(contours, on: target)
                defer { b.close() }
                #expect(b.refuses(["Merge contours"], "The contours are already merged."), "\(i) \(target)")
            }
        }
        let same = [Self.square(10, 10), Self.square(10, 10, 40, .exclude)]
        let line = [Subpath(anchors: [PathAnchor(CGPoint(x: 10, y: 10)), PathAnchor(CGPoint(x: 90, y: 60))])]
        for contours in [same, line] {
            let b = try Bench(contours, on: .workPath)
            defer { b.close() }
            #expect(b.refuses(["Merge contours"], "The contours fill no area."))
        }
        // Overlapping contours, one that crosses itself and an open one each have a simpler outline.
        let bow = Subpath(anchors: [(10, 10), (60, 60), (60, 10), (10, 60)].map { PathAnchor(CGPoint(x: $0.0, y: $0.1)) }, isClosed: true)
        let open = Subpath(anchors: Self.square(10, 10).anchors, isClosed: false)
        for (contours, count) in [(Self.pair, 1), ([bow], 2), ([open], 1)] {
            let b = try Bench(contours, on: .workPath)
            defer { b.close() }
            try b.press("Merge contours")
            #expect(b.subpaths.count == count && b.subpaths.allSatisfy(\.isClosed))
            #expect(b.refuses(["Merge contours"], "The contours are already merged."))
        }
    }

    // MARK: Refusals

    @Test func aBarWithoutAPathSaysSo() throws {
        let b = try Bench([], on: .workPath) { $0.workPath = nil; $0.activePathID = nil }
        defer { b.close() }
        #expect(b.refuses(Self.segments + ["Merge contours"], "Draw or select a path first."))
    }

    @Test func lockedAndHiddenShapesDisableTheControls() throws {
        let b = try Bench(Self.pair, on: .shape), s = b.s, id = try #require(b.f.active?.id)
        defer { b.close() }
        b.select(Self.onlySecond)
        #expect(b.shows("Combine"))
        let all = Self.segments + ["Merge contours"]
        s.setLocks(id, [.pixels])
        #expect(b.refuses(all, "“Curve” is locked."))
        s.setLocks(id, [.position])
        #expect(b.refuses(all, "“Curve” is locked. Unlock its position to move or resize it."))
        s.setLocks(id, [])
        s.setVisibility(id, false)
        #expect(b.refuses(all, "The layer is hidden."))
        s.setVisibility(id, true)
        #expect(b.shows("Combine"))
        // A document path is not the layer's, and its own contours decide.
        s.setLocks(id, [.pixels])
        let path = VectorPath(name: "Path 1", subpaths: Self.pair)
        s.perform("Path") { $0.paths = [path]; $0.activePathID = path.id }
        #expect(b.refuses(Self.segments, "Click a contour to select it first."))
        b.select(Self.onlySecond)
        try b.press("Subtract")
        #expect(b.operations == [nil, nil] && s.document.paths[0].subpaths.map(\.operation) == [nil, .subtract], "the shape keeps its outline")
    }

    // MARK: Drags

    @Test(arguments: [Target.workPath, .shape])
    func aCommandOrUndoDuringADragActsOnTheContoursAsTheyWere(target: Target) throws {
        let b = try Bench(Self.pair, on: target), s = b.s
        defer { b.close() }
        b.select(Self.onlySecond)
        for label in ["Subtract", "Merge contours", "undo"] {
            let step = b.f.step, before = b.subpaths
            b.f.down(60, 60)
            b.f.drag(90, 75)
            #expect(b.f.tool.hasPendingState)
            if label == "undo" { s.undo() } else { try b.press(label) }
            b.f.drag(95, 80)
            b.f.up(95, 80)
            #expect(!b.f.tool.hasPendingState)
            switch label {
            case "Subtract":
                #expect(b.subpaths.map(\.anchors) == Self.pair.map(\.anchors) && b.operations == [nil, .subtract] && b.f.step == step + 1)
                #expect(b.shows("Subtract"))
            case "Merge contours":
                #expect(b.subpaths.count == 1 && b.f.step == step + 1)
                #expect(try b.covers(Self.samples) == [true, false, false, false])
                s.undo()
                #expect(b.subpaths == before)
                b.select(Self.onlySecond)
            default: #expect(b.subpaths == before && b.f.step == step, "undo takes the drag")
            }
            b.f.checkSettled(label)
        }
        // After Option-drag the copies are what is selected, and after Undo the originals are there without it.
        b.f.dragged(Self.onlySecond, CGPoint(x: 130, y: 60), .option)
        #expect(b.subpaths.count == 3 && b.shows("Subtract"))
        s.undo()
        #expect(b.subpaths.count == 2 && b.refuses(Self.segments, "Click a contour to select it first."))
    }

    // MARK: Appearance

    /// The chosen segment stands out, and every symbol can be seen, in light and dark.
    @Test(arguments: [ColorScheme.light, .dark]) func theChoiceShowsInLightAndDark(scheme: ColorScheme) throws {
        let b = try Bench(Self.pair, on: .savedPath, scheme: scheme)
        defer { b.close() }
        b.select(Self.onlySecond)
        try b.press("Subtract")
        #expect(b.shows("Subtract"))
        b.bar.window.displayIfNeeded()
        let host = b.bar.host, rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        if let folder = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS"] {
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent("options-contours-\(scheme).png"))
        }
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        func grays(_ label: String) throws -> (background: CGFloat, contrast: CGFloat) {
            let box = b.bar.window.convertFromScreen(try #require(b.bar.button(label)).frame).insetBy(dx: 4, dy: 4)
            var values: [CGFloat] = []
            for y in stride(from: box.minY, to: box.maxY, by: 0.5) {
                for x in stride(from: box.minX, to: box.maxX, by: 0.5) {
                    let color = rep.colorAt(x: Int(x * scale), y: Int((host.bounds.height - y) * scale))?.usingColorSpace(.genericGray)
                    values.append(try #require(color).whiteComponent)
                }
            }
            values.sort()
            let background = values[values.count / 2]
            return (background, max(values[values.count - 1] - background, background - values[0]))
        }
        let looks = try Self.segments.map(grays)
        #expect(looks.allSatisfy { $0.contrast > 0.3 }, "\(looks)")
        #expect(abs(looks[0].background - looks[2].background) < 0.02 && abs(looks[1].background - looks[0].background) > 0.03, "\(looks)")
    }
}
