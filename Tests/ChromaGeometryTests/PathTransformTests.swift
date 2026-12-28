import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Observation
import simd
import SwiftUI
import Synchronization
import Testing

/// The transform commands while a path tool is active, through the session's commands and real canvas events. Every expected
/// point is worked out here from the box's corners.
@MainActor @Suite(.serialized) struct PathTransformTests {
    enum Subject: String, CaseIterable { case path, savedPath, shape, turnedShape, mask, perspectiveMask }

    private typealias B = VectorMaskBench

    /// A curved contour and a square, with a curved shape, vector mask or path made of them.
    @MainActor struct Scene {
        let f: PenShapeFixture
        let subject: Subject
        var s: EditorSession { f.session }

        static func contours() -> [Subpath] {
            [Subpath(anchors: [
                PathAnchor(CGPoint(x: 20, y: 20), in: CGPoint(x: 16, y: 32), out: CGPoint(x: 24, y: 8), kind: .smooth),
                PathAnchor(CGPoint(x: 60, y: 22)),
                PathAnchor(CGPoint(x: 56, y: 60), in: CGPoint(x: 66, y: 52), out: CGPoint(x: 46, y: 68), kind: .smooth)
            ], isClosed: true), B.square(70, 70, 20)]
        }
        private static let turn = CGAffineTransform(translationX: 30, y: -12).rotated(by: .pi / 9).scaledBy(x: 1.1, y: 0.8)

        init(_ subject: Subject, _ contours: [Subpath] = contours(), tool: ToolID = .pathSelection, format: PixelFormat = .rgba8,
             configure: (inout ChromaCore.Document, LayerID) -> Void = { _, _ in }) throws {
            self.subject = subject
            let size = IntSize(width: 160, height: 140)
            var paint = Layer.pixels("Paint", buffer: PixelBuffer(width: 160, height: 140, fill: .black), at: .zero, format: format)
            switch subject {
            case .path, .savedPath: break
            case .shape, .turnedShape:
                let placed = subject == .shape ? CGAffineTransform.identity : Self.turn
                let stored = VectorPath(name: "", subpaths: contours).applying(placed.inverted())
                var shape = ShapeContent(kind: .cubicPath(try #require(CubicOutline(subpaths: stored.subpaths))), rect: .zero,
                                         fill: RGBA(r: 1, g: 0, b: 0))
                shape.transform = placed
                paint = Layer(name: "Curve", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace, format: format)))
            case .mask: paint.vectorMask = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: contours)))
            case .perspectiveMask:
                let matrix = simd_double3x3(rows: [SIMD3(1.1, 0.1, 5), SIMD3(0.05, 1.2, 3), SIMD3(0.002, 0.001, 1)])
                paint.vectorMask = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: contours))?.applying(matrix))
            }
            var document = ChromaCore.Document(size: size, pixelFormat: format, layers: [.pixels("Other", format: format), paint])
            document.setActiveLayer(paint.id)
            if subject == .path { document.editPath(VectorPath(name: "Work Path", subpaths: contours)) }
            if subject == .savedPath {
                let path = VectorPath(name: "Saved", subpaths: contours)
                document.paths = [VectorPath(name: "Before", subpaths: [B.square(1, 1, 5)]), path]
                document.activePathID = path.id
            }
            configure(&document, paint.id)
            f = try PenShapeFixture(document)
            s.snapPreferences.settings = .off
            if subject == .mask || subject == .perspectiveMask { s.selectPath(paint.id.raw) }
            s.setActiveTool(tool)
        }

        /// The outline in document pixels.
        var outline: [Subpath] {
            if let path = s.document.activePath { return path.subpaths }
            guard let shape = f.shape, let outline = PenShapeFixture.outline(f.active) else { return [] }
            return VectorPath(name: "", subpaths: outline).applying(shape.transform).subpaths
        }
        /// The outline the canvas draws.
        var drawn: [Subpath] {
            f.tool.overlay(s).lazy.compactMap { if case .pathGeometry(let path, _) = $0 { path.subpaths } else { nil } }.first ?? []
        }
        /// The corners of the open box, and not of one that Move has around a layer.
        var quad: [CGPoint]? {
            !PathTools.contains(s.activeToolID) ? nil : f.tool.overlay(s).lazy.compactMap { item -> [CGPoint]? in
                guard case .handles(let p) = item, p.count == 9 else { return nil }
                return [p[0], p[2], p[4], p[6]]
            }.first
        }
        func corners(_ location: SourceLocation = #_sourceLocation) throws -> [CGPoint] {
            try #require(quad, "\(subject.rawValue): no box is open around the path", sourceLocation: location)
        }
        /// Opens a box with the command and returns its corners.
        func open(_ mode: TransformMode? = nil, _ location: SourceLocation = #_sourceLocation) throws -> [CGPoint] {
            s.beginLayerTransform(mode)
            return try corners(location)
        }
        var steps: [String] { s.history.entries.dropFirst().map(\.name) }
    }

    // MARK: Expected geometry

    private func near(_ a: CGPoint, _ b: CGPoint, _ limit: CGFloat) -> Bool { hypot(a.x - b.x, a.y - b.y) < limit }

    private func expect(_ found: [Subpath], _ expected: [Subpath], _ what: String, within limit: CGFloat = 1e-6, _ location: SourceLocation = #_sourceLocation) {
        #expect(found.count == expected.count && zip(found, expected).allSatisfy { a, b in
            a.isClosed == b.isClosed && a.operation == b.operation && a.fillRule == b.fillRule && a.anchors.count == b.anchors.count
                && zip(a.anchors, b.anchors).allSatisfy {
                    near($0.point, $1.point, limit) && near($0.inHandle, $1.inHandle, limit) && near($0.outHandle, $1.outHandle, limit) && $0.kind == $1.kind
                }
        }, "\(what): \(found) is not \(expected)", sourceLocation: location)
    }

    /// The contours at `indices` with every point through `map`.
    private func mapped(_ contours: [Subpath], only indices: [Int]? = nil, _ map: (CGPoint) -> CGPoint) -> [Subpath] {
        var result = contours
        for s in indices ?? Array(contours.indices) {
            result[s].anchors = contours[s].anchors.map { PathAnchor(map($0.point), in: map($0.inHandle), out: map($0.outHandle), kind: $0.kind) }
        }
        return result
    }

    /// The map that takes the corners of an upright box to a parallelogram.
    private func affine(_ box: [CGPoint], _ quad: [CGPoint]) -> (CGPoint) -> CGPoint {
        let w = box[1].x - box[0].x, h = box[3].y - box[0].y
        return { p in
            let u = (p.x - box[0].x) / w, v = (p.y - box[0].y) / h
            return CGPoint(x: quad[0].x + u * (quad[1].x - quad[0].x) + v * (quad[3].x - quad[0].x),
                           y: quad[0].y + u * (quad[1].y - quad[0].y) + v * (quad[3].y - quad[0].y))
        }
    }

    /// The one that takes four points to any other four, from its eight equations.
    private func projective(_ box: [CGPoint], _ quad: [CGPoint]) -> (CGPoint) -> CGPoint {
        var rows: [[Double]] = []
        for (p, q) in zip(box, quad) {
            rows.append([p.x, p.y, 1, 0, 0, 0, -p.x * q.x, -p.y * q.x, q.x])
            rows.append([0, 0, 0, p.x, p.y, 1, -p.x * q.y, -p.y * q.y, q.y])
        }
        for i in 0..<8 {
            let pivot = (i..<8).max { abs(rows[$0][i]) < abs(rows[$1][i]) }!
            rows.swapAt(i, pivot)
            for k in 0..<8 where k != i {
                let factor = rows[k][i] / rows[i][i]
                for j in i..<9 { rows[k][j] -= factor * rows[i][j] }
            }
        }
        let h = (0..<8).map { rows[$0][8] / rows[$0][$0] }
        return { p in
            let w = h[6] * p.x + h[7] * p.y + 1
            return CGPoint(x: (h[0] * p.x + h[1] * p.y + h[2]) / w, y: (h[3] * p.x + h[4] * p.y + h[5]) / w)
        }
    }

    private func points(_ contour: Subpath, _ count: Int) -> [CGPoint] {
        let n = contour.anchors.count
        return (0..<(contour.isClosed ? n : n - 1)).flatMap { i -> [CGPoint] in
            let a = contour.anchors[i], b = contour.anchors[(i + 1) % n]
            return (0...count).map { k in
                let t = CGFloat(k) / CGFloat(count), u = 1 - t
                let c = [u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t]
                return CGPoint(x: c[0] * a.point.x + c[1] * a.outHandle.x + c[2] * b.inHandle.x + c[3] * b.point.x,
                               y: c[0] * a.point.y + c[1] * a.outHandle.y + c[2] * b.inHandle.y + c[3] * b.point.y)
            }
        }
    }

    /// How far the curves of `found` are from those of `original` put through `map`, at most.
    private func distance(_ found: Subpath, _ original: Subpath, _ map: (CGPoint) -> CGPoint) -> CGFloat {
        let line = points(found, 200)
        return points(original, 60).map(map).map { p in
            zip(line, line.dropFirst()).map { a, b in
                let d = CGPoint(x: b.x - a.x, y: b.y - a.y), length = max(d.x * d.x + d.y * d.y, 1e-18)
                let t = min(max(((p.x - a.x) * d.x + (p.y - a.y) * d.y) / length, 0), 1)
                return hypot(a.x + d.x * t - p.x, a.y + d.y * t - p.y)
            }.min() ?? .infinity
        }.max() ?? .infinity
    }

    // MARK: Each kind of drag on each target

    /// The whole path. Its layer's pixels, the other paths and every other layer stay as they are.
    @Test(arguments: Subject.allCases) func dragsMoveScaleRotateAndSkew(_ subject: Subject) throws {
        for (name, mode, modifiers) in [("move", nil, []), ("scale", nil, []), ("free scale", nil, .shift), ("rotate", .rotate, []), ("skew", .skew, []),
                                        ("command skew", nil, .command)] as [(String, TransformMode?, ToolModifiers)] {
            let scene = try Scene(subject), f = scene.f, s = scene.s, before = scene.outline, print = DocPrint(s.document)
            let box = try scene.open(mode)
            let bounds = VectorPath(name: "", subpaths: before).cgPath.boundingBoxOfPath
            #expect(near(box[0], bounds.origin, 1e-6) && near(box[2], CGPoint(x: bounds.maxX, y: bounds.maxY), 1e-6), "the box fits the curves")
            #expect(s.activeToolID == .pathSelection, "the path tool stays")
            let right = CGPoint(x: box[1].x, y: (box[1].y + box[2].y) / 2), middle = CGPoint(x: bounds.midX, y: bounds.midY)
            func by(_ p: CGPoint, _ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: p.x + x, y: p.y + y) }
            let quad: [CGPoint]
            switch name {
            case "move":
                f.dragged(by(middle, 9, 8), by(middle, 20.5, 2.25))
                quad = box.map { by($0, 11.5, -5.75) }
            case "scale":
                f.dragged(box[2], by(box[2], bounds.width * 0.5, bounds.height * 0.5))
                quad = box.map { CGPoint(x: box[0].x + ($0.x - box[0].x) * 1.5, y: box[0].y + ($0.y - box[0].y) * 1.5) }
            case "free scale":
                f.dragged(box[2], by(box[2], bounds.width * 0.5, -bounds.height * 0.25), modifiers)
                quad = box.map { CGPoint(x: box[0].x + ($0.x - box[0].x) * 1.5, y: box[0].y + ($0.y - box[0].y) * 0.75) }
            case "rotate":
                f.dragged(right, CGPoint(x: middle.x, y: middle.y + 40), modifiers)
                quad = box.map { CGPoint(x: middle.x - ($0.y - middle.y), y: middle.y + ($0.x - middle.x)) }
            default:
                f.dragged(right, by(right, 3, 12), modifiers)
                quad = [box[0], by(box[1], 0, 12), by(box[2], 0, 12), box[3]]
            }
            let shown = try scene.corners()
            #expect(zip(shown, quad).allSatisfy { near($0, $1, 1e-6) }, "\(subject.rawValue) \(name): \(shown) is not \(quad)")
            let expected = mapped(before, affine(box, quad))
            expect(scene.drawn, expected, "\(subject.rawValue) \(name) as drawn")
            #expect(scene.steps.isEmpty, "nothing is recorded while the box is open")
            #expect(f.key(.return))
            expect(scene.outline, expected, "\(subject.rawValue) \(name)")
            #expect(scene.steps == ["Free Transform Path"] && scene.quad == nil)
            f.checkSettled("\(subject.rawValue) \(name)")
            if subject == .shape || subject == .turnedShape { try f.checkPixels(name) }
            if subject == .path || subject == .savedPath { #expect(DocPrint(s.document).layers == print.layers, "the layers stay as they are") }
            if subject == .savedPath { #expect(s.document.paths[0].subpaths == [B.square(1, 1, 5)] && s.document.workPath == nil) }
            s.undo()
            #expect(scene.outline == before, "\(subject.rawValue) \(name) undone")
            s.redo()
            expect(scene.outline, expected, "\(subject.rawValue) \(name) redone")
        }
    }

    /// Curves follow the mapped ones within 0.02 pixels, and straight segments stay single segments.
    @Test(arguments: Subject.allCases, [TransformMode.distort, .perspective]) func perspectiveFitsTheCurves(_ subject: Subject, _ mode: TransformMode) async throws {
        let scene = try Scene(subject), f = scene.f, before = scene.outline
        let box = try scene.open(mode)
        f.dragged(box[0], CGPoint(x: box[0].x + 15, y: box[0].y + 3))
        let quad = try scene.corners()
        #expect(near(quad[0], CGPoint(x: box[0].x + 15, y: box[0].y + (mode == .distort ? 3 : 0)), 1e-9))
        #expect(near(quad[1], CGPoint(x: box[1].x - (mode == .distort ? 0 : 15), y: box[1].y), 1e-9))
        let map = projective(box, quad)
        func check(_ found: [Subpath], _ when: String) {
            for (a, b) in zip(found, before) { #expect(distance(a, b, map) < 0.0201, "\(subject.rawValue) \(when)") }
            #expect(found.count == before.count && found.allSatisfy(\.isClosed))
            #expect(found.last?.anchors.count == 4 && found.first?.anchors.filter { a in before[0].anchors.contains { near(map($0.point), a.point, 1e-6) } }.count == before[0].anchors.count)
        }
        #expect(await eventually { scene.drawn.last.map { self.near($0.anchors[0].point, map(before[before.count - 1].anchors[0].point), 1e-6) } ?? false }, "the canvas shows it")
        check(scene.drawn, "as drawn")
        #expect(f.key(.return))
        check(scene.outline, "applied")
        #expect(scene.steps == ["Free Transform Path"])
        f.checkSettled()
        if subject == .shape || subject == .turnedShape { try f.checkPixels() }
        scene.s.undo()
        #expect(scene.outline == before)
    }

    // MARK: What moves

    @Test(arguments: Subject.allCases) func onlyTheSelectedContoursMove(_ subject: Subject) throws {
        let scene = try Scene(subject), f = scene.f, before = scene.outline
        let edge = points(before[1], 2)[1]
        f.click(edge.x, edge.y)
        let box = try scene.open(), bounds = VectorPath(name: "", subpaths: [before[1]]).cgPath.boundingBoxOfPath
        #expect(near(box[0], bounds.origin, 1e-6) && near(box[2], CGPoint(x: bounds.maxX, y: bounds.maxY), 1e-6), "around that contour")
        f.dragged(box[2], CGPoint(x: box[2].x + bounds.width, y: box[2].y + bounds.height))
        #expect(f.key(.return))
        expect(scene.outline, mapped(before, only: [1]) { CGPoint(x: box[0].x + ($0.x - box[0].x) * 2, y: box[0].y + ($0.y - box[0].y) * 2) }, subject.rawValue)
        #expect(scene.outline[0] == before[0], "the other contour keeps its coordinates")
        #expect(scene.steps == ["Free Transform Path"])
        // The contour is still selected: the arrow moves it alone.
        let after = scene.outline
        #expect(f.key(.right))
        expect(scene.outline, mapped(after, only: [1]) { CGPoint(x: $0.x + 1, y: $0.y) }, "still selected")
        // So it is after perspective.
        let again = try scene.open(.perspective)
        f.dragged(again[0], CGPoint(x: again[0].x + 4, y: again[0].y))
        #expect(f.key(.return))
        let projected = scene.outline
        #expect(projected[0] == before[0] && projected[1] != after[1])
        #expect(f.key(.down))
        expect(scene.outline, mapped(projected, only: [1]) { CGPoint(x: $0.x, y: $0.y + 1) }, "selected after perspective")
    }

    @Test(arguments: Subject.allCases) func onlyTheSelectedAnchorsMove(_ subject: Subject) throws {
        let scene = try Scene(subject, tool: .directSelection), f = scene.f, s = scene.s, before = scene.outline
        let last = before[0].anchors.count - 1, a = before[0].anchors[0].point, b = before[0].anchors[last].point
        f.click(a.x, a.y)
        f.click(b.x, b.y, .shift)
        let box = try scene.open()
        #expect(near(box[0], CGPoint(x: min(a.x, b.x), y: min(a.y, b.y)), 1e-6) && near(box[2], CGPoint(x: max(a.x, b.x), y: max(a.y, b.y)), 1e-6), "around the anchors")
        let middle = CGPoint(x: (box[0].x + box[2].x) / 2, y: (box[0].y + box[2].y) / 2)
        s.turnActiveLayer(.clockwise90)
        var expected = before
        for i in [0, last] {
            expected[0].anchors[i] = mapped([Subpath(anchors: [before[0].anchors[i]])]) { CGPoint(x: middle.x - ($0.y - middle.y), y: middle.y + ($0.x - middle.x)) }[0].anchors[0]
        }
        #expect(f.key(.return))
        expect(scene.outline, expected, subject.rawValue)
        #expect(scene.outline[1] == before[1] && scene.outline[0].anchors[1] == before[0].anchors[1])
        #expect(scene.steps == ["Free Transform Points"])
    }

    @Test func someAnchorsCantBePutInPerspective() throws {
        let reason = "Perspective and Distort need whole contours. Select all their anchors."
        let scene = try Scene(.path, tool: .directSelection), f = scene.f, s = scene.s, before = scene.outline
        for p in [CGPoint(x: 20, y: 20), CGPoint(x: 56, y: 60)] { f.click(p.x, p.y, .shift) }
        for mode in [TransformMode.perspective, .distort] {
            #expect(s.layerTransformReason(mode) == reason)
            s.statusMessage = nil
            s.beginLayerTransform(mode)
            #expect(s.statusMessage == reason && scene.quad == nil)
        }
        #expect(s.layerTransformReason() == nil && s.layerTransformReason(.skew) == nil)
        let box = try scene.open()
        for modifiers in [ToolModifiers.command, [.command, .option, .shift]] {
            s.statusMessage = nil
            f.dragged(box[2], CGPoint(x: box[2].x + 9, y: box[2].y + 4), modifiers)
            #expect(s.statusMessage == reason && scene.quad == box, "\(modifiers)")
        }
        s.beginLayerTransform(.distort)
        #expect(s.statusMessage == reason && s.freeTransformMode == .scale)
        #expect(f.key(.return) && scene.steps.isEmpty && scene.outline == before)
        // All anchors of a contour are the contour.
        f.click(60, 22, .shift)
        #expect(s.layerTransformReason(.perspective) == nil)
        _ = try scene.open(.perspective)
    }

    /// The last anchor a pen touched is marked too, and isn't a choice.
    @Test func thePensTransformTheWholePath() throws {
        let scene = try Scene(.path, [], tool: .pen), f = scene.f
        for p in [(20, 20), (60, 20), (60, 70)] { f.click(CGFloat(p.0), CGFloat(p.1)) }
        let before = scene.outline
        let box = try scene.open()
        #expect(box[0] == CGPoint(x: 20, y: 20) && box[2] == CGPoint(x: 60, y: 70))
        f.dragged(CGPoint(x: 30, y: 60), CGPoint(x: 40, y: 65))
        #expect(f.key(.return))
        #expect(scene.outline == mapped(before) { CGPoint(x: $0.x + 10, y: $0.y + 5) }, "a move by whole pixels is exact")
        // Drawing goes on from where the path is.
        f.click(40, 90)
        #expect(scene.outline.count == 1 && scene.outline[0].anchors.map(\.point) == [(30, 25), (70, 25), (70, 75), (40, 90)].map { CGPoint(x: $0.0, y: $0.1) })
    }

    /// A line has no height to scale, and one anchor no size at all. Both move and turn.
    @Test func linesAndSingleAnchors() throws {
        let line = Subpath(anchors: [PathAnchor(CGPoint(x: 20, y: 50)), PathAnchor(CGPoint(x: 100, y: 50))])
        let scene = try Scene(.path, [line]), f = scene.f, s = scene.s
        func ends() -> [CGPoint] { scene.outline[0].anchors.map(\.point) }
        #expect(s.layerTransformReason(.distort) == "A straight line can’t be distorted or put in perspective.")
        _ = try scene.open()
        f.dragged(CGPoint(x: 60, y: 50), CGPoint(x: 70, y: 44))
        f.dragged(CGPoint(x: 95, y: 44), CGPoint(x: 95, y: 46))
        #expect(f.key(.return))
        #expect(ends() == [CGPoint(x: 30, y: 46), CGPoint(x: 110, y: 46)], "a press on the line moves it")
        _ = try scene.open()
        f.dragged(CGPoint(x: 110, y: 46), CGPoint(x: 70, y: 49))
        #expect(f.key(.return))
        #expect(near(ends()[0], CGPoint(x: 30, y: 46), 1e-6) && near(ends()[1], CGPoint(x: 70, y: 46), 1e-6), "a press on its end scales it: \(ends())")
        _ = try scene.open()
        f.dragged(CGPoint(x: 70, y: 46), CGPoint(x: 70, y: 56), .command)
        #expect(f.key(.return))
        #expect(near(ends()[0], CGPoint(x: 30, y: 46), 1e-6) && near(ends()[1], CGPoint(x: 70, y: 56), 1e-6), "Command slants it: \(ends())")
        s.turnActiveLayer(.clockwise90)
        #expect(near(ends()[0], CGPoint(x: 55, y: 31), 1e-6) && near(ends()[1], CGPoint(x: 45, y: 71), 1e-6), "\(ends())")

        let curve = try Scene(.path, tool: .directSelection)
        curve.f.click(20, 20)
        _ = try curve.open()
        curve.f.dragged(CGPoint(x: 20, y: 20), CGPoint(x: 25, y: 31))
        curve.s.turnActiveLayer(.half)
        #expect(curve.f.key(.return))
        let moved = curve.outline[0].anchors[0]
        #expect(near(moved.point, CGPoint(x: 25, y: 31), 1e-9) && near(moved.inHandle, CGPoint(x: 29, y: 19), 1e-6) && near(moved.outHandle, CGPoint(x: 21, y: 43), 1e-6), "\(moved)")
        #expect(curve.steps == ["Free Transform Points"])
    }

    /// With a path tool but nothing for it, and with a path but another tool, the commands take the layer.
    @Test func otherwiseTheLayerIsTransformed() throws {
        let none = try Scene(.path, []), s = none.s
        s.beginLayerTransform()
        #expect(s.activeToolID == .move && s.isFreeTransforming)
        s.activeTool.cancelPending(s)
        let other = try Scene(.path, tool: .brush), before = other.outline
        other.s.beginLayerTransform()
        #expect(other.s.activeToolID == .move && other.s.isFreeTransforming)
        other.s.turnActiveLayer(.half)
        other.s.activeTool.commitPending(other.s)
        #expect(other.outline == before && other.steps == ["Free Transform"])
    }

    // MARK: Numbers and the reference point

    @Test(arguments: [Subject.path, .turnedShape, .mask]) func theOptionsBarTakesNumbers(_ subject: Subject) throws {
        let scene = try Scene(subject), f = scene.f, s = scene.s, before = scene.outline
        let box = try scene.open()
        let bar = HostedPanel(OptionsBar().environment(s).environment(s.app), size: CGSize(width: 2400, height: OptionMetrics.barHeight), hasKeyboard: true)
        defer { bar.close() }
        func type(_ text: String, _ label: String) throws {
            try #require(bar.wait { bar.field(label) != nil }, "\(label) isn't in the options bar")
            try #require(bar.type(text, into: label))
        }
        try #require(bar.wait { bar.button("Top left reference point") != nil }, "no reference point in the options bar")
        try #require(bar.press("Top left reference point"))
        try type("12.5", "X")
        try type("7.25", "Y")
        try type("150", "W")
        #expect(bar.field("H")?.value == "150%")
        try type("30", "Angle")
        let c = cos(Double.pi / 6), n = sin(Double.pi / 6)
        let expected = mapped(before) {
            let x = ($0.x - box[0].x) * 1.5, y = ($0.y - box[0].y) * 1.5
            return CGPoint(x: 12.5 + c * x - n * y, y: 7.25 + n * x + c * y)
        }
        expect(scene.drawn, expected, "as drawn")
        for label in ["Interpolation", "Merge contours"] { #expect(!bar.elements.contains { $0.label == label }, "\(label)") }
        let toggle = try #require(bar.elements.first { $0.label == "Free Transform" && $0.isChecked == true })
        #expect(toggle.help == "Apply the transform (Return); Esc cancels it")
        #expect(f.key(.return))
        expect(scene.outline, expected, subject.rawValue)
        #expect(scene.steps == ["Free Transform Path"])
        #expect(bar.wait { bar.field("Angle") == nil && bar.button("Merge contours") != nil }, "the tool's own options come back")
    }

    /// Choosing another tool with a number still in its field takes the number first.
    @Test func aNumberStillBeingTypedCounts() throws {
        let scene = try Scene(.path, [B.square(40, 40, 40)]), s = scene.s
        _ = try scene.open()
        let bar = HostedPanel(OptionsBar().environment(s).environment(s.app), size: CGSize(width: 2400, height: OptionMetrics.barHeight), hasKeyboard: true)
        defer { bar.close() }
        try #require(bar.wait { bar.field("W") != nil })
        try #require(bar.type("150", into: "W", leaving: false))
        s.setActiveTool(.move)
        expect(scene.outline, mapped([B.square(40, 40, 40)]) { CGPoint(x: 60 + ($0.x - 60) * 1.5, y: 60 + ($0.y - 60) * 1.5) }, "half again as large")
        #expect(scene.steps == ["Free Transform Path"])
    }

    /// The menus of a window follow a path tool that was chosen in another.
    @Test func aWindowTakesUpTheToolChosenInAnother() throws {
        let scene = try Scene(.path, tool: .move), s = scene.s
        #expect(s.transformTitles.free == "Free Transform")
        let other = s.app.createDocument(NewDocumentSpec(size: IntSize(width: 20, height: 20)))
        s.app.activeSession = other
        other.setActiveTool(.pathSelection)
        s.app.activeSession = s
        #expect(s.transformTitles.free == "Free Transform Path")
    }

    /// A press on the cross drags it, and the box turns about it.
    @Test func theReferencePointCanBeDragged() throws {
        let scene = try Scene(.path, [B.square(40, 40, 40)]), f = scene.f
        _ = try scene.open()
        f.dragged(CGPoint(x: 60, y: 60), CGPoint(x: 80, y: 80), .option)
        #expect(f.tool.overlay(scene.s).contains { if case .crosshair(CGPoint(x: 80, y: 80)) = $0 { true } else { false } })
        f.dragged(CGPoint(x: 100, y: 80), CGPoint(x: 80, y: 100))
        #expect(f.key(.return))
        expect(scene.outline, mapped([B.square(40, 40, 40)]) { CGPoint(x: 80 - ($0.y - 80), y: 80 + ($0.x - 80)) }, "turned about the corner")
    }

    // MARK: Snapping

    @Test func theBoxSnapsToGuides() throws {
        let scene = try Scene(.path, [B.square(20, 20, 30)]) { document, _ in
            document.guides = [Guide(orientation: .vertical, position: 100)]
            document.layers[1].isVisible = false
        }
        let f = scene.f
        scene.s.snapPreferences.settings = SnapSettings()
        _ = try scene.open()
        f.down(30, 30)
        f.drag(79, 30)
        #expect(try scene.corners()[1].x == 100, "the right edge settles on the guide")
        f.drag(79, 30, .control)
        #expect(try scene.corners()[1].x == 99, "Control turns snapping off")
        f.up(79, 30)
        f.down(100, 35)
        f.drag(98, 35)
        #expect(f.key(.return))
        expect(scene.outline, [B.square(70, 20, 30)], "a handle snaps too")
    }

    /// A shape's outline doesn't settle on where it was when the box opened.
    @Test func aShapeDoesNotSnapToItself() throws {
        let scene = try Scene(.shape, [B.square(20, 20, 30)]), f = scene.f
        scene.s.snapPreferences.settings = SnapSettings()
        _ = try scene.open()
        f.dragged(CGPoint(x: 30, y: 30), CGPoint(x: 32, y: 33))
        #expect(f.key(.return))
        expect(scene.outline, [B.square(22, 23, 30)], "moved by 2 and 3")
    }

    /// Moving by whole pixels changes no point by a rounding error.
    @Test func wholeMovesAreExact() throws {
        for k in 1...40 {
            let x = CGFloat(k) * 1.37, y = CGFloat(k) * 0.91, side = CGFloat(k) * 2.3 + 0.1
            let path = VectorPath(name: "", subpaths: [B.square(x, y, side)])
            let scope = try #require(PathTransformScope(path))
            let quad = scope.box.corners.map { CGPoint(x: $0.x + 17, y: $0.y - 5) }
            let placement = try #require(PathPlacement(scope, quad: quad))
            let moved = try placement(path)
            #expect(moved.subpaths == mapped(path.subpaths) { CGPoint(x: $0.x + 17, y: $0.y - 5) }, "\(side) at \(x), \(y)")
        }
    }

    // MARK: Turns, flips and Again

    @Test(arguments: Subject.allCases) func turnsAndFlipsAreOneStepAboutThePathsMiddle(_ subject: Subject) throws {
        for (name, map) in [("Rotate 90° Clockwise", { CGPoint(x: -$0.y, y: $0.x) }), ("Rotate 90° Counter Clockwise", { CGPoint(x: $0.y, y: -$0.x) }),
                            ("Rotate 180°", { CGPoint(x: -$0.x, y: -$0.y) }), ("Flip Horizontal", { CGPoint(x: -$0.x, y: $0.y) }),
                            ("Flip Vertical", { CGPoint(x: $0.x, y: -$0.y) })] as [(String, (CGPoint) -> CGPoint)] {
            let scene = try Scene(subject), s = scene.s, before = scene.outline
            let bounds = VectorPath(name: "", subpaths: before).cgPath.boundingBoxOfPath
            switch name {
            case "Flip Horizontal", "Flip Vertical": s.flipActiveLayer(horizontal: name == "Flip Horizontal")
            default: s.turnActiveLayer(try #require(LayerTurn.allCases.first { $0.title == name }))
            }
            expect(scene.outline, mapped(before) {
                let p = map(CGPoint(x: $0.x - bounds.midX, y: $0.y - bounds.midY))
                return CGPoint(x: p.x + bounds.midX, y: p.y + bounds.midY)
            }, "\(subject.rawValue) \(name)")
            #expect(scene.steps == [name] && s.activeToolID == .pathSelection)
            scene.f.checkSettled(name)
            s.undo()
            #expect(scene.outline == before)
        }
    }

    @Test func againRepeatsTheTransformOnThePath() throws {
        let scene = try Scene(.path), f = scene.f, s = scene.s
        #expect(s.transformAgainReason == "Apply a transform first.")
        s.statusMessage = nil
        s.transformAgain()
        #expect(s.statusMessage == "Apply a transform first.")
        let before = scene.outline, box = try scene.open()
        f.dragged(box[2], CGPoint(x: box[2].x + (box[2].x - box[0].x) / 2, y: box[2].y + (box[2].y - box[0].y) / 2))
        #expect(f.key(.return) && s.transformAgainReason == nil)
        // Another contour: the same size and the same way from its own middle.
        f.click(85, 85)
        let edge = points(scene.outline[1], 2)[1], after = scene.outline
        f.click(edge.x, edge.y)
        s.transformAgain()
        let first = VectorPath(name: "", subpaths: before).cgPath.boundingBoxOfPath, second = VectorPath(name: "", subpaths: [after[1]]).cgPath.boundingBoxOfPath
        expect(scene.outline, mapped(after, only: [1]) {
            CGPoint(x: second.midX + first.width / 4 + ($0.x - second.midX) * 1.5, y: second.midY + first.height / 4 + ($0.y - second.midY) * 1.5)
        }, "Again")
        #expect(scene.steps == ["Free Transform Path", "Transform Again"])
        // A perspective one can't go to some anchors.
        _ = try scene.open(.perspective)
        let corner = try scene.corners()[0]
        f.dragged(corner, CGPoint(x: corner.x + 5, y: corner.y))
        #expect(f.key(.return))
        s.setActiveTool(.directSelection)
        let anchor = scene.outline[0].anchors[0].point, reason = "Perspective and Distort need whole contours. Select all their anchors."
        f.click(anchor.x, anchor.y)
        #expect(s.transformAgainReason == reason)
        let steps = scene.steps
        s.transformAgain()
        #expect(s.statusMessage == reason && scene.steps == steps)
    }

    /// The box that is open is the one to repeat, on a path as on layers.
    @Test(arguments: Subject.allCases, [false, true])
    func againAppliesTheOpenBoxAndRepeatsIt(_ subject: Subject, hasEarlier: Bool) throws {
        let scene = try Scene(subject), f = scene.f, s = scene.s
        if hasEarlier {
            s.turnActiveLayer(.half)
            s.undo()
            try #require(s.lastLayerTransform != nil && scene.steps.count == 1)
        }
        let before = scene.outline, box = try scene.open()
        f.dragged(box[2], CGPoint(x: box[2].x + (box[2].x - box[0].x) / 4, y: box[2].y + (box[2].y - box[0].y) / 4))
        let quad = try scene.corners()
        #expect(s.transformAgainReason == nil)
        s.transformAgain()
        let name = s.history.entries.dropFirst().first?.name
        #expect(scene.steps == [name, "Transform Again"] && name?.hasPrefix("Free Transform") == true && scene.quad == nil)
        // The same scale about the middle of the new box, whose middle goes as far as the first one's did.
        let once = affine(box, quad), from = CGPoint(x: (box[0].x + box[2].x) / 2, y: (box[0].y + box[2].y) / 2), to = once(from)
        let twice = mapped(mapped(before, once)) {
            CGPoint(x: 2 * to.x - from.x + ($0.x - to.x) * 1.25, y: 2 * to.y - from.y + ($0.y - to.y) * 1.25)
        }
        expect(scene.outline, twice, "\(subject.rawValue)", within: 1e-3)
    }

    @Test func againWithAnUntouchedBoxHasNothingOfItsOwnToRepeat() throws {
        let scene = try Scene(.path), s = scene.s
        _ = try scene.open()
        s.statusMessage = nil
        s.transformAgain()
        #expect(s.statusMessage == "Apply a transform first." && scene.steps.isEmpty && scene.quad != nil && s.isFreeTransforming)
    }

    @Test(arguments: FreeTransformApplyTests.refusedNumbers.indices, [(false, false), (false, true), (true, false), (true, true)])
    func againStopsAtANumberTheBoxRefuses(number: Int, state: (hasEarlier: Bool, isChanged: Bool)) throws {
        let typed = FreeTransformApplyTests.refusedNumbers[number]
        for subject in Subject.allCases {
            let scene = try Scene(subject), f = scene.f, s = scene.s, name = Comment(rawValue: subject.rawValue)
            if state.hasEarlier {
                s.turnActiveLayer(.half)
                s.undo()
                try #require(s.lastLayerTransform != nil)
            }
            let before = scene.steps, corner = try scene.open()[2]
            if state.isChanged { f.dragged(corner, CGPoint(x: corner.x + 9, y: corner.y + 7)) }
            let quad = scene.quad, readout = try #require(SelectionTools.transformReadout(s)), box = try #require(readout.box)
            SelectionTools.typeTransformNumber(typed.value, for: typed.field, box: box, in: s)
            for _ in 0..<2 {
                s.statusMessage = nil
                s.transformAgain()
                #expect(s.statusMessage?.isEmpty == false && s.statusMessage != "Apply a transform first.", name)
                #expect(s.isFreeTransforming && readout.box == box && scene.quad == quad && scene.steps == before, name)
            }
        }
    }

    // MARK: Ending it

    @Test(arguments: [Subject.path, .shape, .mask], [false, true])
    func groupDisclosureKeepsTheOpenPathTransform(subject: Subject, cancel: Bool) async throws {
        let group = Layer.group("Group")
        let scene = try Scene(subject) { document, _ in document.layers.insert(group, at: 0) }
        let before = scene.outline, box = try scene.open()
        scene.f.dragged(CGPoint(x: 40, y: 40), CGPoint(x: 50, y: 48))
        let moved = try scene.corners()
        #expect(moved != box)
        scene.s.setGroupExpanded(group.id, false)
        try #require(scene.quad == moved && scene.steps.isEmpty)
        let expected = mapped(before, affine(box, moved))
        if subject != .path {
            #expect(await eventually { scene.outline != before })
        }
        #expect(scene.f.key(cancel ? .escape : .return))
        expect(scene.outline, cancel ? before : expected, subject.rawValue)
        #expect(scene.steps == (cancel ? [] : ["Free Transform Path"]))
        #expect(scene.quad == nil)
    }

    @Test(arguments: Subject.allCases) func cancellingPutsBackWhatWasThere(_ subject: Subject) async throws {
        let ways: [(String, (Scene) -> Void)] = [
            ("Escape", { $0.f.key(.escape) }), ("Escape while dragging", { $0.f.down(50, 50); $0.f.drag(58, 61); $0.f.key(.escape); $0.f.up(58, 61) }),
            ("undo", { $0.s.undo() }), ("undo while dragging", { $0.f.down(50, 50); $0.f.drag(58, 61); $0.s.undo(); $0.f.drag(70, 70); $0.f.up(70, 70) })
        ]
        for (name, end) in ways {
            let scene = try Scene(subject), f = scene.f, s = scene.s, before = DocPrint(s.document), outline = scene.outline
            let box = try scene.open()
            f.dragged(box[2], CGPoint(x: box[2].x + 20, y: box[2].y + 20))
            if subject != .path, subject != .savedPath {
                #expect(await eventually { scene.outline != outline }, "\(subject.rawValue): the layer follows before it is applied")
            }
            end(scene)
            #expect(scene.quad == nil && scene.steps.isEmpty && !s.isFreeTransforming, "\(subject.rawValue) \(name)")
            #expect(scene.outline == outline && DocPrint(s.document) == before, "\(subject.rawValue) \(name)")
            f.checkSettled("\(subject.rawValue) \(name)")
            expect(scene.drawn, outline, "\(subject.rawValue) \(name): the canvas")
        }
    }

    /// Another tool, layer or path, a command and Return in the middle of a drag all apply it first, as one step.
    @Test(arguments: Subject.allCases) func switchingAppliesIt(_ subject: Subject) throws {
        let ways: [(String, [String], (Scene) -> Void)] = [
            ("tool", [], { $0.s.setActiveTool(.move) }), ("other path tool", [], { $0.s.setActiveTool(.directSelection) }),
            ("layer", [], { $0.s.selectLayer($0.s.document.layers[0].id) }), ("command", ["New Layer"], { $0.s.newLayer() }),
            ("command in a drag", ["New Layer"], { $0.f.down(50, 50); $0.f.drag(50, 50); $0.s.newLayer(); $0.f.drag(80, 80); $0.f.up(80, 80) }),
            ("Return in a drag", [], { $0.f.down(50, 50); $0.f.drag(50, 50); $0.f.key(.return); $0.f.drag(80, 80); $0.f.up(80, 80) }),
            ("path", [], { if $0.s.document.activePath != nil { $0.s.selectPath(nil) } else { $0.s.setActiveTool(.move) } })
        ]
        for (name, more, end) in ways {
            let scene = try Scene(subject), f = scene.f, s = scene.s, before = scene.outline, id = try #require(s.document.activeLayerID)
            let box = try scene.open()
            f.dragged(box[2], CGPoint(x: box[2].x + (box[2].x - box[0].x), y: box[2].y + (box[2].y - box[0].y)))
            end(scene)
            #expect(scene.steps == ["Free Transform Path"] + more, "\(subject.rawValue) \(name)")
            #expect(!s.isFreeTransforming)
            s.selectLayer(id)
            switch subject {
            case .path, .savedPath: s.selectPath(s.document.workPath?.id ?? s.document.paths.last?.id)
            case .mask, .perspectiveMask: s.selectPath(id.raw)
            case .shape, .turnedShape: break
            }
            expect(scene.outline, mapped(before) { CGPoint(x: box[0].x + ($0.x - box[0].x) * 2, y: box[0].y + ($0.y - box[0].y) * 2) }, "\(subject.rawValue) \(name)")
        }
    }

    /// A turn and another kind of drag, chosen while the button is down, keep the box open and end the drag.
    @Test func commandsForTheBoxInTheMiddleOfADrag() throws {
        let scene = try Scene(.path, [B.square(40, 40, 40)]), f = scene.f, s = scene.s
        _ = try scene.open()
        f.down(50, 50)
        f.drag(60, 50)
        s.turnActiveLayer(.clockwise90)
        f.drag(90, 90)
        f.up(90, 90)
        s.beginLayerTransform(.skew)
        f.down(90, 60)
        f.drag(90, 70)
        s.beginLayerTransform(.scale)
        f.drag(90, 90)
        f.up(90, 90)
        #expect(f.key(.return) && scene.steps == ["Free Transform Path"])
        expect(scene.outline, mapped([B.square(40, 40, 40)]) {
            let p = CGPoint(x: 70 - ($0.y - 60), y: 60 + ($0.x - 60))
            return CGPoint(x: p.x, y: p.y + (p.x - 50) / 4)
        }, "moved, turned and slanted")
    }

    /// The transform goes with what it was for, and leaves no step of its own.
    @Test(arguments: Subject.allCases) func deletingWhatIsTransformed(_ subject: Subject) throws {
        let scene = try Scene(subject), f = scene.f, s = scene.s, before = scene.outline
        let box = try scene.open()
        f.dragged(box[2], CGPoint(x: box[2].x + 10, y: box[2].y + 10))
        switch subject {
        case .path, .savedPath:
            s.deletePath(try #require(s.document.activePathID))
            #expect(scene.steps == ["Delete Path"] && s.document.activePath == nil)
        case .mask:
            s.deletePath(try #require(s.document.activePath?.id))
            #expect(scene.steps == ["Delete Vector Mask"] && f.active?.vectorMask == nil)
        case .perspectiveMask:
            s.deleteVectorMask(try #require(f.active?.id))
            #expect(scene.steps == ["Delete Vector Mask"] && f.active?.vectorMask == nil)
        case .shape, .turnedShape:
            _ = s.deleteSelectedLayers()
            #expect(scene.steps == ["Delete Layer"] && f.names == ["Other"])
        }
        #expect(!s.isFreeTransforming && !f.tool.hasPendingState)
        s.undo()
        if subject == .mask || subject == .perspectiveMask { s.selectPath(f.active?.id.raw) }
        #expect(scene.outline == before, "undo brings it back as it was")
    }

    /// Return on an untouched box, and turning all the way round, record nothing. Delete leaves the layer alone.
    @Test func nothingChangedIsNoStep() throws {
        for subject in Subject.allCases {
            let scene = try Scene(subject), f = scene.f, s = scene.s, before = DocPrint(s.document)
            _ = try scene.open()
            #expect(f.key(.delete) && f.key(.return))
            _ = try scene.open()
            for _ in 0..<4 { s.turnActiveLayer(.clockwise90) }
            #expect(f.key(.return))
            #expect(scene.steps.isEmpty && DocPrint(s.document) == before, "\(subject.rawValue): \(scene.steps)")
            f.checkSettled(subject.rawValue)
        }
    }

    // MARK: Locks

    @Test func eachTargetFollowsItsOwnLocks() throws {
        func expectRefused(_ scene: Scene, _ reason: String, _ what: String) {
            let s = scene.s, before = DocPrint(s.document)
            #expect(s.layerTransformReason() == reason && s.layerTransformReason(.perspective) == reason, "\(what): \(s.layerTransformReason() ?? "allowed")")
            let commands: [(EditorSession) -> Void] = [{ $0.beginLayerTransform() }, { $0.beginLayerTransform(.perspective) }, { $0.turnActiveLayer(.half) }, { $0.flipActiveLayer(horizontal: true) }]
            for command in commands {
                s.statusMessage = nil
                command(s)
                #expect(s.statusMessage == reason, "\(what): \(s.statusMessage ?? "nothing")")
            }
            #expect(scene.steps.isEmpty && scene.quad == nil && DocPrint(s.document) == before && s.activeToolID == .pathSelection, "\(what)")
        }
        // A document path needs no layer.
        let free = try Scene(.path) { document, id in document.updateLayer(id) { $0.locks = .all; $0.isVisible = false } }
        #expect(free.s.layerTransformReason() == nil)
        _ = try free.open()
        free.s.activeTool.cancelPending(free.s)
        free.s.turnActiveLayer(.half)
        #expect(free.steps == ["Rotate 180°"])

        expectRefused(try Scene(.shape) { document, id in document.updateLayer(id) { $0.isVisible = false } }, "The layer is hidden.", "hidden shape")
        for locks in [LayerLocks.pixels, .position] {
            let scene = try Scene(.shape) { document, id in document.updateLayer(id) { $0.locks = locks } }
            // The reason Path Selection itself gives.
            scene.s.statusMessage = nil
            scene.f.dragged(CGPoint(x: 80, y: 70), CGPoint(x: 90, y: 70))
            expectRefused(scene, try #require(scene.s.statusMessage), "\(locks)")
        }
        for locks in [LayerLocks.pixels, .transparency] {
            expectRefused(try Scene(.mask) { document, id in document.updateLayer(id) { $0.locks = locks } }, VectorMaskBench.locked, "mask \(locks)")
        }
        // A hidden layer's mask can be edited, and so can a mask that is off.
        let hidden = try Scene(.mask) { document, id in document.updateLayer(id) { $0.isVisible = false; $0.locks = .position; $0.vectorMask?.isEnabled = false } }
        _ = try hidden.open()
        hidden.s.turnActiveLayer(.half)
        #expect(hidden.f.key(.return) && hidden.steps == ["Free Transform Path"])
        #expect(hidden.f.active?.vectorMask?.isEnabled == false && hidden.f.active?.vectorMask?.path.name == "Clip")
    }

    // MARK: Documents

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba16f, .rgba32f]) func shapesKeepTheirDepth(_ format: PixelFormat) throws {
        let scene = try Scene(.turnedShape, format: format), before = scene.outline
        scene.s.turnActiveLayer(.half)
        #expect(scene.outline != before)
        try scene.f.checkPixels("\(format)")
    }

    @Test(arguments: CMYKFormat.allCases, [false, true]) func nativeInkDocuments(_ format: CMYKFormat, _ masked: Bool) throws {
        let contours = [B.curve()]
        let mode = VectorMaskFixture.Mode.all.first { $0.ink == format }
        let bench = try B(contours, mode: try #require(mode)), f = bench.f, s = bench.s
        if !masked { s.perform("Path") { $0.editPath(VectorPath(name: "Work Path", subpaths: contours)) } }
        if masked { try bench.choose(.pathSelection) } else { s.setActiveTool(.pathSelection) }
        let start = s.history.currentIndex
        #expect(s.layerTransformReason() == nil && s.layerTransformReason(.perspective) == nil)
        s.beginLayerTransform(.skew)
        #expect(s.isFreeTransforming && s.activeToolID == .pathSelection)
        s.turnActiveLayer(.half)
        #expect(f.key(.return))
        let bounds = VectorPath(name: "", subpaths: contours).cgPath.boundingBoxOfPath
        expect(bench.outline, mapped(contours) { CGPoint(x: 2 * bounds.midX - $0.x, y: 2 * bounds.midY - $0.y) }, "\(format)")
        #expect(s.history.currentIndex == start + 1 && f.active?.inkRaster?.sample(at: .init(x: 30, y: 30)) == .black(format), "the plates stay as they are")
        if masked { try bench.check(bench.outline) }
        // The layer itself still can't be.
        s.setActiveTool(.move)
        #expect(s.layerTransformReason() == "Free Transform is unavailable for native CMYK plates.")
    }

    /// Operations and fill rules stay with their contours, and what they cut out moves along.
    @Test(arguments: [Subject.path, .shape, .mask], [false, true]) func combinedContours(_ subject: Subject, _ projects: Bool) async throws {
        func contour(_ c: Subpath, _ operation: PathOperation?, _ rule: PathComponentFillRule? = nil) -> Subpath {
            Subpath(anchors: c.anchors, isClosed: true, operation: operation, fillRule: rule)
        }
        let contours = [contour(B.square(20, 20, 60), .combine), contour(B.square(30, 30, 20), .subtract),
                        contour(B.square(60, 60, 40), .exclude, .evenOdd), contour(B.square(70, 70, 10), nil)]
        let scene = try Scene(subject, contours), f = scene.f, s = scene.s
        let box = try scene.open(projects ? .perspective : nil)
        f.dragged(box[0], CGPoint(x: box[0].x + 8, y: box[0].y + (projects ? 0 : 8)))
        let quad = try scene.corners(), map = projects ? projective(box, quad) : affine(box, quad)
        #expect(f.key(.return))
        expect(scene.outline, mapped(contours, map), subject.rawValue)
        // The hole is still one.
        if subject == .shape {
            try f.checkPixels()
            let inside = map(CGPoint(x: 25, y: 40)), hole = map(CGPoint(x: 40, y: 40))
            #expect(f.alpha(Int(inside.x), Int(inside.y)) == 1 && f.alpha(Int(hole.x), Int(hole.y)) == 0)
        }
        #expect(scene.steps == ["Free Transform Path"])
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        let saved = await withCheckedContinuation { done in DocumentActions.write(s, to: url, format: .chroma) { done.resume(returning: $0) } }
        try #require(saved)
        let opened = try DocumentIO.read(from: url)
        switch subject {
        case .shape: #expect(PenShapeFixture.outline(opened.activeLayer) == f.outline)
        case .mask: #expect(opened.activeLayer?.vectorMask == f.active?.vectorMask)
        default: #expect(opened.workPath?.subpaths == scene.outline)
        }
    }

    /// The box would fit, but a handle above it lies past the horizon.
    @Test func aHandleBeyondTheHorizonIsRefused() throws {
        var contour = B.square(40, 60, 40)
        contour.anchors[0].outHandle = CGPoint(x: 40, y: 0)
        let scene = try Scene(.path, [contour]), f = scene.f, s = scene.s
        let box = try scene.open(.perspective)
        f.dragged(box[0], CGPoint(x: box[0].x - 80, y: box[0].y))
        #expect(s.statusMessage == "The perspective horizon crosses a control point of the path.")
        #expect(scene.quad == box)
        f.dragged(box[0], CGPoint(x: box[0].x - 4, y: box[0].y))
        #expect(try scene.corners()[1].x == box[1].x + 4, "a gentler one is fine")
        #expect(f.key(.return) && scene.steps == ["Free Transform Path"])
    }

    /// A step recorded behind the open box's back wins over the path the box started from.
    @Test func aPathChangedElsewhereIsNotOverwritten() throws {
        let scene = try Scene(.path, [B.square(20, 20, 30)]), f = scene.f, s = scene.s
        _ = try scene.open()
        f.dragged(CGPoint(x: 30, y: 30), CGPoint(x: 40, y: 30))
        var path = try #require(s.document.activePath)
        path.subpaths = [B.square(70, 70, 20)]
        s.document.editPath(path)
        s.commit("Elsewhere")
        f.tool.commitPending(s)
        #expect(scene.outline == [B.square(70, 70, 20)] && scene.steps == ["Elsewhere"] && scene.quad == nil)
    }

    /// Nothing is known to change the document under an open box without closing it first, so this commits directly.
    /// Drawing finds the box stale, and SwiftUI may be the one drawing, so what the options bar reads changes after that.
    @Test(arguments: Subject.allCases) func drawingAStaleBoxTurnsFreeTransformOffAfterwards(_ subject: Subject) async throws {
        let scene = try Scene(subject), f = scene.f, s = scene.s, outline = scene.outline
        let box = try scene.open()
        f.dragged(box[2], CGPoint(x: box[2].x + 20, y: box[2].y + 20))
        let onLayer = subject != .path && subject != .savedPath
        if onLayer { #expect(await eventually { scene.outline != outline }) }
        let readout = try #require(SelectionTools.transformReadout(s)), shown = scene.outline
        func isStale() -> Bool { f.tool.hasStaleState(s) }
        try #require(s.isFreeTransforming && readout.box != nil && !isStale())
        s.document.layers[0].opacity = 0.5
        s.commit("Elsewhere")

        let changed = Mutex(false)
        withObservationTracking {
            _ = (s.isFreeTransforming, s.freeTransformMode, s.overlayRevision, readout.box, readout.numbers)
        } onChange: { changed.withLock { $0 = true } }
        #expect(scene.quad == nil && isStale(), "a stale box isn't drawn")
        expect(scene.drawn, shown, "\(subject.rawValue): the canvas")
        #expect(!changed.withLock { $0 }, "drawing changed what a view observes")

        #expect(await eventually { !s.isFreeTransforming })
        #expect(s.freeTransformMode == nil && readout.box == nil && !isStale())
        #expect(scene.steps == ["Elsewhere"] && scene.outline == shown)
        f.checkSettled(subject.rawValue)
    }

    /// Coordinates too large to store are refused, and what the box had stays.
    @Test func anUnstorableTransformIsRefused() throws {
        let scene = try Scene(.path), f = scene.f, s = scene.s
        let box = try scene.open()
        f.dragged(box[2], CGPoint(x: 1e11, y: 1e11))
        #expect(s.statusMessage == "The path is too complex or contains coordinates outside the supported range.")
        #expect(scene.quad == box)
        f.dragged(CGPoint(x: 50, y: 50), CGPoint(x: 51, y: 50))
        #expect(f.key(.return) && scene.steps == ["Free Transform Path"])
    }
}
