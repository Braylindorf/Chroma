import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Testing

@MainActor @Suite struct ShapePerspectiveTests {
    private let box = IntRect(x: 0, y: 0, width: 100, height: 100)

    @Test(arguments: [
        ShapeKind.rectangle(cornerRadius: 0), .rectangle(cornerRadius: 8), .ellipse,
        .polygon(sides: 5, starInset: 0), .polygon(sides: 5, starInset: 0.45),
        .line(arrowStart: false, arrowEnd: false), .line(arrowStart: true, arrowEnd: true),
        .path([CGPoint(x: 20, y: 20), CGPoint(x: 60, y: 22), CGPoint(x: 45, y: 55)], closed: true),
        .path([CGPoint(x: 20, y: 20), CGPoint(x: 60, y: 22), CGPoint(x: 45, y: 55)], closed: false)
    ])
    func parametricOutlinesMatchDenseProjection(_ kind: ShapeKind) throws {
        var shape = ShapeContent(kind: kind, rect: CGRect(x: 22, y: 24, width: 48, height: 32),
                                 fill: selectionRed, stroke: selectionBlue, strokeWidth: 2)
        shape.transform = CGAffineTransform(rotationAngle: 0.22)
            .concatenating(CGAffineTransform(a: 1, b: 0.2, c: 0.3, d: 1, tx: 2, ty: -3))
        shape.antialiased = false
        let result = try commit(shape)
        #expect(result.transform == .identity)
        #expect(result.strokeWidth == shape.strokeWidth)
        #expect(result.antialiased == shape.antialiased)
        if case .line = kind {
            #expect(result.fill == shape.stroke)
            #expect(result.stroke == nil)
        } else {
            #expect(result.fill == shape.fill)
            #expect(result.stroke == shape.stroke)
        }
        try compare(ShapeRenderer.path(of: shape), with: ShapeRenderer.path(of: result))
    }

    @Test func booleanContoursAndOpenCurvesKeepTheirEditingAttributes() throws {
        let outer = Subpath(anchors: [PathAnchor(CGPoint(x: 15, y: 15)), PathAnchor(CGPoint(x: 75, y: 15)),
            PathAnchor(CGPoint(x: 75, y: 65)), PathAnchor(CGPoint(x: 15, y: 65))],
            isClosed: true, operation: .combine)
        let hole = Subpath(anchors: [PathAnchor(CGPoint(x: 25, y: 25)), PathAnchor(CGPoint(x: 55, y: 25)),
            PathAnchor(CGPoint(x: 55, y: 55)), PathAnchor(CGPoint(x: 25, y: 55))],
            isClosed: true, operation: .subtract, fillRule: .evenOdd)
        let curve = Subpath(anchors: [
            PathAnchor(CGPoint(x: 10, y: 12), out: CGPoint(x: 15, y: 0)),
            PathAnchor(CGPoint(x: 28, y: 29), in: CGPoint(x: 20, y: 29), out: CGPoint(x: 40, y: 29), kind: .smooth),
            PathAnchor(CGPoint(x: 52, y: 12), in: CGPoint(x: 47, y: 55))
        ], isClosed: false, operation: .exclude)
        let before = [outer, hole, curve]
        let outline = try #require(CubicOutline(subpaths: before))
        let result = try commit(ShapeContent(kind: .cubicPath(outline), rect: box.cgRect))
        guard case .cubicPath(let actual) = result.kind else { Issue.record("Expected a cubic outline"); return }
        #expect(actual.subpaths.count == before.count)
        for (source, projected) in zip(before, actual.subpaths) {
            #expect(projected.operation == source.operation)
            #expect(projected.fillRule == source.fillRule)
            #expect(projected.isClosed == source.isClosed)
            try compare(VectorPath(name: "Source", subpaths: [source]).cgPath,
                        with: VectorPath(name: "Projected", subpaths: [projected]).cgPath)
        }
        let smooth = project(curve.anchors[1].point)
        #expect(actual.subpaths.last?.anchors.contains {
            $0.kind == .smooth && $0.point.distance(to: smooth) < 1e-8
        } == true)
    }

    @Test func projectiveHorizonAndInitialFillRefuseWithoutChangingTheLayer() throws {
        let curve = Subpath(anchors: [
            PathAnchor(CGPoint(x: 15, y: 20), out: CGPoint(x: 15, y: -100)),
            PathAnchor(CGPoint(x: 50, y: 30), in: CGPoint(x: 46, y: 50))
        ], isClosed: true)
        let outline = try #require(CubicOutline(subpaths: [curve]))
        var shape = ShapeContent(kind: .cubicPath(outline), rect: box.cgRect)
        for initialFill in [false, true] {
            shape.initialPathFillBounds = initialFill ? box.cgRect : nil
            let (ctx, transform) = try fixture(shape)
            let before = try #require(ctx.document.activeLayer?.raster)
            #expect(!transform.apply(box.cgRect.corners.map(project), in: ctx, interpolation: .bilinear))
            let reason = try #require(ctx.messages.last)
            #expect(reason.contains(initialFill ? "initial fill" : "horizon"))
            guard case .shape(let after, let cache) = ctx.document.activeLayer?.content else {
                Issue.record("The original shape should still be present")
                return
            }
            #expect(after == shape)
            #expect(cache.surface.maxVersion == before.surface.maxVersion)
            #expect(ctx.commits.isEmpty)
        }
    }

    @Test func committedCacheMatchesSupersampledProjection() throws {
        let source = ShapeContent(kind: .ellipse, rect: CGRect(x: 22, y: 24, width: 48, height: 32), fill: .white)
        let (ctx, transform) = try fixture(source)
        try #require(transform.apply(box.cgRect.corners.map(project), in: ctx, interpolation: .bilinear))
        let cache = try #require(ctx.document.activeLayer?.raster)

        let factor = 24, side = 72
        let reference = try #require(CGContext(data: nil, width: side * factor, height: side * factor,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        reference.translateBy(x: 0, y: Double(side * factor))
        reference.scaleBy(x: Double(factor), y: -Double(factor))
        reference.setShouldAntialias(false)
        reference.setFillColor(gray: 0, alpha: 1)
        reference.fill(CGRect(x: 0, y: 0, width: side, height: side))
        reference.setFillColor(gray: 1, alpha: 1)
        let dense = try #require(denseContours(ShapeRenderer.path(of: source), map: project).first)
        let polygon = CGMutablePath()
        polygon.addLines(between: dense.map { CGPoint(x: $0.x, y: $0.y) })
        polygon.closeSubpath()
        reference.addPath(polygon)
        reference.fillPath()
        let bytes = try #require(reference.data).assumingMemoryBound(to: UInt8.self)
        var totalError = 0.0
        var edgeCount = 0
        for y in 0..<side {
            for x in 0..<side {
                var covered = 0
                for row in y * factor..<(y + 1) * factor {
                    for col in x * factor..<(x + 1) * factor {
                        covered += bytes[row * reference.bytesPerRow + col] > 0 ? 1 : 0
                    }
                }
                let expected = Double(covered) / Double(factor * factor)
                let actual = Double(cache.pixel(atDocument: IntPoint(x: x, y: y)).w)
                let error = abs(actual - expected)
                if (expected > 0 && expected < 1) || (actual > 0 && actual < 1) {
                    edgeCount += 1
                }
                totalError += error
                #expect(error <= 0.14)
            }
        }
        #expect(edgeCount > 40)
        #expect(totalError / max(1, Double(edgeCount)) < 0.045)
    }

    @Test func projectedOutlineBeyondNativeCoordinatesIsRefused() throws {
        let outline = try #require(CubicOutline(subpaths: [Subpath(anchors: [
            PathAnchor(CGPoint(x: 900_000_000, y: -30)), PathAnchor(CGPoint(x: 900_000_010, y: -35))
        ])]))
        let shape = ShapeContent(kind: .cubicPath(outline), rect: box.cgRect)
        let (ctx, transform) = try fixture(shape)
        #expect(!transform.apply(box.cgRect.corners.map(project), in: ctx, interpolation: .bilinear))
        #expect(ctx.messages.last?.contains("supported shape limits") == true)
        #expect(ctx.document.activeLayer?.raster?.surface.isEmpty == true)
    }

    private func fixture(_ shape: ShapeContent) throws -> (SelectionTestContext, FreeTransform) {
        let layer = Layer(name: "Outline", content: .shape(shape, rendered: RasterContent()))
        let doc = Document(size: box.size, layers: [layer])
        let ctx = SelectionTestContext(doc)
        let layers = try TransformLayers(doc, target: .interactive)
        return (ctx, FreeTransform(base: doc, layers: layers, source: box, lifted: nil,
                                   regions: [box], preparePreview: false))
    }

    private func commit(_ shape: ShapeContent) throws -> ShapeContent {
        let (ctx, transform) = try fixture(shape)
        try #require(transform.apply(box.cgRect.corners.map(project), in: ctx, interpolation: .bilinear))
        return try #require({
            if case .shape(let actual, _) = ctx.document.activeLayer?.content { return actual }
            return nil as ShapeContent?
        }())
    }

    // Independent Double reference. The transform gets only the four destination corners.
    private func project(_ point: CGPoint) -> CGPoint {
        let x = Double(point.x), y = Double(point.y)
        let weight = 1 + 0.012 * y
        return CGPoint(x: (x + 5) / weight, y: (y + 3) / weight)
    }

    private func compare(_ source: CGPath, with actual: CGPath) throws {
        let expected = denseContours(source, map: project)
        let result = denseContours(actual, map: { $0 })
        try #require(expected.count == result.count)
        for (a, b) in zip(expected, result) {
            #expect(deviation(a, from: b) <= 0.0205)
            #expect(deviation(b, from: a) <= 0.0205)
        }
    }

    private func deviation(_ points: [SIMD2<Double>], from line: [SIMD2<Double>]) -> Double {
        let segments = zip(line, line.dropFirst()).compactMap { start, end -> (SIMD2<Double>, SIMD2<Double>, Double)? in
            let direction = end - start
            let square = direction.x * direction.x + direction.y * direction.y
            return square == 0 ? nil : (start, direction, 1 / square)
        }
        var worst = 0.0
        for point in points {
            var best = Double.infinity
            for (start, direction, inverseLengthSquared) in segments {
                let offset = point - start
                let t = (offset.x * direction.x + offset.y * direction.y) * inverseLengthSquared
                let d = offset - direction * min(1, max(0, t))
                best = min(best, d.x * d.x + d.y * d.y)
            }
            worst = max(worst, best)
        }
        return worst.squareRoot()
    }

    private func denseContours(_ path: CGPath, map: @escaping (CGPoint) -> CGPoint) -> [[SIMD2<Double>]] {
        var contours: [[SIMD2<Double>]] = []
        var points: [SIMD2<Double>] = []
        var start = CGPoint.zero, current = CGPoint.zero
        func add(_ point: CGPoint) {
            let projected = map(point)
            points.append(SIMD2(Double(projected.x), Double(projected.y)))
        }
        func flush() {
            if !points.isEmpty { contours.append(points) }
            points.removeAll(keepingCapacity: true)
        }
        path.applyWithBlock { element in
            let p = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint:
                flush()
                start = p[0]
                current = start
                add(start)
            case .addLineToPoint:
                add(p[0])
                current = p[0]
            case .addQuadCurveToPoint, .addCurveToPoint:
                let cubic = element.pointee.type == .addCurveToPoint
                let end = p[cubic ? 2 : 1]
                for step in 1...128 {
                    let t = Double(step) / 128, u = 1 - t
                    let sample = cubic
                        ? current * (u * u * u) + p[0] * (3 * u * u * t) + p[1] * (3 * u * t * t) + end * (t * t * t)
                        : current * (u * u) + p[0] * (2 * u * t) + end * (t * t)
                    add(sample)
                }
                current = end
            case .closeSubpath:
                if current != start { add(start) }
                flush()
            @unknown default: break
            }
        }
        flush()
        return contours
    }
}
