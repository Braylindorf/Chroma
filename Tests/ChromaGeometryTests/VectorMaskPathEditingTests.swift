import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import simd
import SwiftUI
import Testing

/// A layer with a vector mask, chosen in the Paths panel and edited with the path tools. What the canvas shows is compared
/// with the outline drawn here.
@MainActor
struct VectorMaskBench {
    static let size = IntSize(width: 160, height: 140)
    nonisolated static let locked = "Unlock pixels and transparency to edit its vector mask."
    let f: PenShapeFixture
    let id: LayerID
    var s: EditorSession { f.session }

    static func square(_ x: CGFloat, _ y: CGFloat, _ side: CGFloat = 40) -> Subpath {
        Subpath(anchors: [(x, y), (x + side, y), (x + side, y + side), (x, y + side)].map { PathAnchor(CGPoint(x: $0.0, y: $0.1)) }, isClosed: true)
    }

    static func curve() -> Subpath {
        Subpath(anchors: [
            PathAnchor(CGPoint(x: 13.1, y: 17.3), in: CGPoint(x: 11.7, y: 30.9), out: CGPoint(x: 22.3, y: 11.1)),
            PathAnchor(CGPoint(x: 50.7, y: 16.9)),
            PathAnchor(CGPoint(x: 51.3, y: 60.1)),
            PathAnchor(CGPoint(x: 14.9, y: 58.7))
        ], isClosed: true)
    }

    /// `layer` gets the mask. Nothing else in the document draws.
    init(_ subpaths: [Subpath] = [curve()], mode: VectorMaskFixture.Mode = .init(mode: .rgb, depth: .eight), layer: Layer? = nil,
         placed: (VectorMask) -> VectorMask? = { $0 }, configure: (inout ChromaCore.Document, LayerID) -> Void = { _, _ in }) throws {
        var document: ChromaCore.Document
        var paint = layer ?? .pixels("Paint", buffer: PixelBuffer(width: Self.size.width, height: Self.size.height, fill: .black), at: .zero)
        if let ink = mode.ink {
            var raster = CMYKRaster(format: ink)
            raster.fill(IntRect(size: Self.size), with: .black(ink))
            if layer == nil { paint = Layer(name: "Paint", content: .inks(raster)) }
            document = .init(size: Self.size, inkFormat: ink, profile: try .generic())
            document.layers = [Layer(name: "Other", content: .inks(CMYKRaster(format: ink))), paint]
        } else {
            document = .init(size: Self.size, layers: [.pixels("Other"), paint])
            if mode.mode != .rgb || mode.depth != .eight { document.convertColorMode(to: mode.mode, depth: mode.depth) }
        }
        id = paint.id
        let stored = VectorMask(path: VectorPath(name: "Clip", subpaths: subpaths)).flatMap(placed)
        let mask = try #require(stored)
        document.updateLayer(id) { $0.vectorMask = mask }
        document.setActiveLayer(id)
        configure(&document, id)
        f = try PenShapeFixture(document)
    }

    var mask: VectorMask? { s.document.layer(id)?.vectorMask }
    var outline: [Subpath] { s.document.activePath?.subpaths ?? [] }
    var rowID: UUID? { s.pathRows.rows.first { $0.name.hasSuffix(" vector mask") }?.id }
    var isChosen: Bool { rowID != nil && s.document.activePath?.id == rowID }

    /// Chooses the mask's row and then a tool.
    func choose(_ tool: ToolID = .directSelection, _ location: SourceLocation = #_sourceLocation) throws {
        s.selectPath(try #require(rowID, "the Paths panel lists no vector mask", sourceLocation: location))
        try #require(isChosen, "the vector mask's row can't be selected", sourceLocation: location)
        s.setActiveTool(tool)
    }

    // MARK: Pixels

    static func area(_ subpaths: [Subpath]) -> CGPath {
        let path = CGMutablePath()
        for contour in subpaths where contour.anchors.count > 1 {
            path.move(to: contour.anchors[0].point)
            for (a, b) in zip(contour.anchors, contour.anchors.dropFirst()) { path.addCurve(to: b.point, control1: a.outHandle, control2: b.inHandle) }
            if contour.isClosed, let last = contour.anchors.last {
                path.addCurve(to: contour.anchors[0].point, control1: last.outHandle, control2: contour.anchors[0].inHandle)
            }
            path.closeSubpath()
        }
        return path
    }

    static func coverage(_ area: CGPath) -> [Float] {
        var bytes = [UInt8](repeating: 0, count: size.area)
        bytes.withUnsafeMutableBytes { memory in
            let ctx = CGContext(data: memory.baseAddress, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: size.width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            ctx.translateBy(x: 0, y: CGFloat(size.height))
            ctx.scaleBy(x: 1, y: -1)
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.addPath(area)
            ctx.fillPath()
        }
        return bytes.map { Float($0) / 255 }
    }

    func shown() throws -> [Float] {
        let preview = try s.compositor.displayPreview(s.document, maxDimension: max(Self.size.width, Self.size.height)).pixels
        try #require(preview.size == Self.size)
        return (0..<Self.size.area).map { preview.pixel($0 % Self.size.width, $0 / Self.size.width).w }
    }

    /// The canvas shows the layer inside `area` and nothing else.
    func check(_ area: CGPath, _ when: String = "", tolerance: Float = 2.01 / 255, _ location: SourceLocation = #_sourceLocation) throws {
        let canvas = try shown(), expected = Self.coverage(area)
        let worst = zip(canvas, expected).map { abs($0 - $1) }.max() ?? 0
        #expect(worst <= tolerance, "\(when): off by \(worst)", sourceLocation: location)
        #expect(expected.contains(1), "\(when): the expected area is empty", sourceLocation: location)
    }
    func check(_ subpaths: [Subpath], _ when: String = "", tolerance: Float = 2.01 / 255, _ location: SourceLocation = #_sourceLocation) throws {
        try check(Self.area(subpaths), when, tolerance: tolerance, location)
    }

    func checkSettled(_ when: String = "", _ location: SourceLocation = #_sourceLocation) {
        f.checkSettled(when, sourceLocation: location)
        #expect(mask == s.committedDocument.layer(id)?.vectorMask && mask == s.history.current.document.layer(id)?.vectorMask,
                "\(when): the mask isn't the history state's", sourceLocation: location)
    }
}

@MainActor @Suite(.serialized) struct VectorMaskPathEditingTests {
    private typealias B = VectorMaskBench
    private func near(_ a: CGPoint?, _ b: CGPoint, _ limit: CGFloat = 1e-6) -> Bool { a.map { hypot($0.x - b.x, $0.y - b.y) < limit } ?? false }

    enum Placement: CaseIterable {
        case plain, turned, perspective
        private static let affine = CGAffineTransform(translationX: 60, y: 10).rotated(by: .pi / 6).scaledBy(x: 1.2, y: 0.75)
        private static let matrix = simd_double3x3(rows: [SIMD3(1.1, 0.1, 5), SIMD3(0.05, 1.2, 3), SIMD3(0.002, 0.001, 1)])
        func place(_ mask: VectorMask) -> VectorMask? {
            switch self {
            case .plain: mask
            case .turned: mask.applying(Self.affine)
            case .perspective: mask.applying(Self.matrix)
            }
        }
        func map(_ p: CGPoint) -> CGPoint {
            switch self {
            case .plain: return p
            case .turned: return p.applying(Self.affine)
            case .perspective:
                let h = Self.matrix * SIMD3(p.x, p.y, 1)
                return CGPoint(x: h.x / h.z, y: h.y / h.z)
            }
        }
    }

    // MARK: Tools

    /// Anchors, handles and arrow keys, through a mask that was moved, turned or put in perspective with its layer.
    @Test(arguments: Placement.allCases) func directSelectionEditsTheOutline(placement: Placement) throws {
        let b = try B(placed: placement.place), f = b.f, s = b.s, first = b.mask, before = try b.shown()
        try b.choose()
        // Perspective curves are fitted, which may add anchors. The corners stay where they are.
        let corner = placement.map(CGPoint(x: 51.3, y: 60.1)), to = corner + CGPoint(x: 13, y: 9)
        let index = try #require(b.outline.first?.anchors.firstIndex { near($0.point, corner) })
        var expected = b.outline
        #expect(f.tool.overlay(s).contains { if case .pathGeometry(let path, _) = $0 { path.subpaths == expected } else { false } })
        // A fitted curve may stray from the one perspective draws by 0.02 pixels.
        try b.check(expected, "as it was", tolerance: placement == .perspective ? 14 / 255 : 2.01 / 255)
        f.dragged(corner, to)
        expected[0].anchors[index].translate(by: CGPoint(x: 13, y: 9))
        #expect(near(b.outline.first?.anchors[index].point, to) && b.outline.first?.anchors.count == expected[0].anchors.count)
        #expect(f.step == 1 && s.history.current.name == "Direct Selection")
        try b.check(expected, "anchor")

        let lead = placement.map(CGPoint(x: 13.1, y: 17.3))
        f.click(lead.x, lead.y)
        let start = try #require(b.outline.first?.anchors.firstIndex { near($0.point, lead) })
        let handle = expected[0].anchors[start].outHandle
        f.dragged(handle, handle + CGPoint(x: 5, y: -6))
        expected[0].anchors[start].setHandle(handle + CGPoint(x: 5, y: -6), incoming: false, independent: false)
        #expect(near(b.outline.first?.anchors[start].outHandle, handle + CGPoint(x: 5, y: -6)))
        #expect(f.key(.right) && f.key(.down, .shift))
        expected[0].anchors[start].translate(by: CGPoint(x: 1, y: 10))
        #expect(f.step == 4 && b.isChosen && b.mask?.isEnabled == true && b.mask?.isLinked == true && b.mask?.path.name == "Clip")
        try b.check(expected, "handle and keys")
        b.checkSettled()

        for step in 0..<4 {
            s.undo()
            #expect(b.isChosen, "undo \(step) keeps the mask selected")
        }
        #expect(b.mask == first && f.step == 0)
        #expect(try b.shown() == before)
        for _ in 0..<4 { s.redo() }
        #expect(b.isChosen)
        try b.check(expected, "redone")
        #expect(s.document.workPath == nil && s.document.paths.isEmpty && s.document.allLayers.count == 2)
    }

    @Test(arguments: Placement.allCases) func anchorToolsAddConvertAndDelete(placement: Placement) throws {
        let b = try B([B.square(20, 20)], placed: placement.place), f = b.f, s = b.s
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { placement.map(CGPoint(x: x, y: y)) }
        let top = (at(20, 20), at(60, 20)), middle = CGPoint(x: (top.0.x + top.1.x) / 2, y: (top.0.y + top.1.y) / 2)
        try b.choose(.addAnchorPoint)
        f.click(middle.x, middle.y)
        #expect(b.outline.first?.anchors.count == 5 && near(b.outline.first?.anchors[1].point, middle, 1e-3))
        s.setActiveTool(.directSelection)
        f.dragged(middle, middle + CGPoint(x: 0, y: 12))
        var expected = [Subpath(anchors: [at(20, 20), middle + CGPoint(x: 0, y: 12), at(60, 20), at(60, 60), at(20, 60)].map { PathAnchor($0) }, isClosed: true)]
        try b.check(expected, "added")
        s.setActiveTool(.convertPoint)
        f.dragged(at(60, 60), at(60, 60) + CGPoint(x: 10, y: 4))
        expected[0].anchors[3].setTangent(to: at(60, 60) + CGPoint(x: 10, y: 4))
        try b.check(expected, "converted")
        s.setActiveTool(.deleteAnchorPoint)
        f.click(middle.x, middle.y + 12)
        #expect(b.outline.first?.anchors.count == 4 && f.step == 4 && b.isChosen)
        // The Pen does all of it, in either of its modes.
        for shapes in [false, true] {
            s.setActiveTool(.pen)
            if shapes { s.options.vector = try s.options.vector.drawingPenShapes() }
            let step = f.step, before = b.mask, corner = at(20, 60)
            f.click(corner.x, corner.y)
            #expect(b.outline.first?.anchors.count == 3 && f.step == step + 1)
            s.undo()
            f.dragged(corner, corner + CGPoint(x: -4, y: 6), .command)
            #expect(b.outline.first?.anchors.contains { near($0.point, corner + CGPoint(x: -4, y: 6)) } == true)
            s.undo()
            #expect(b.mask == before && b.isChosen && s.document.allLayers.count == 2)
        }
        b.checkSettled()
    }

    @Test func pathSelectionMovesDuplicatesAndDeletesContours() throws {
        let b = try B([B.square(10, 10), B.square(70, 10)]), f = b.f, s = b.s
        try b.choose(.pathSelection)
        f.dragged(CGPoint(x: 30, y: 30), CGPoint(x: 33.5, y: 36))
        try b.check([B.square(13.5, 16), B.square(70, 10)], "moved")
        f.dragged(CGPoint(x: 33.5, y: 36), CGPoint(x: 33.5, y: 96), .option)
        try b.check([B.square(13.5, 16), B.square(70, 10), B.square(13.5, 76)], "duplicated")
        #expect(f.key(.delete))
        try b.check([B.square(13.5, 16), B.square(70, 10)], "deleted")
        #expect(f.step == 3 && s.history.current.name == "Delete Path Components" && b.isChosen)
        // With no contour left, the mask stays and reveals everything, as a new one does.
        f.click(33, 36)
        f.click(90, 30, .shift)
        #expect(f.key(.delete))
        #expect(b.mask != nil && b.isChosen && s.document.allLayers.count == 2)
        #expect(try b.shown().allSatisfy { $0 == 1 })
        s.undo()
        try b.check([B.square(13.5, 16), B.square(70, 10)], "undone")
        b.checkSettled()
    }

    /// In Path mode the pens add contours to the mask. In Shape mode a contour makes a layer, as it does beside any path.
    @Test func thePensDrawOnTheMask() throws {
        let b = try B([B.square(10, 10)]), f = b.f, s = b.s
        try b.choose(.pen)
        for p in [(80, 10), (120, 10), (120, 50)] { f.click(CGFloat(p.0), CGFloat(p.1)) }
        #expect(f.step == 3 && b.outline.map(\.anchors.count) == [4, 3])
        let triangle = Subpath(anchors: [(80, 10), (120, 10), (120, 50)].map { PathAnchor(CGPoint(x: $0.0, y: $0.1)) }, isClosed: true)
        try b.check([B.square(10, 10), triangle], "open contours close for the area")
        s.undo()
        f.click(120, 60)
        #expect(b.outline.map(\.anchors.count) == [4, 3], "drawing goes on after Undo")
        f.click(80, 10)
        #expect(b.outline.last?.isClosed == true && f.step == 4)
        var drawn = triangle
        drawn.anchors[2] = PathAnchor(CGPoint(x: 120, y: 60))
        try b.check([B.square(10, 10), drawn], "closed")

        s.setActiveTool(.curvaturePen)
        for p in [(20, 80), (50, 80), (50, 110)] { f.click(CGFloat(p.0), CGFloat(p.1)) }
        #expect(b.outline.count == 3)
        try b.check(b.outline, "curvature")
        s.setActiveTool(.freeformPen)
        f.down(90, 90)
        for p in [(130, 90), (130, 125), (90, 125), (90, 91)] { f.drag(CGFloat(p.0), CGFloat(p.1)) }
        f.up(90, 90)
        #expect(b.outline.count == 4 && b.isChosen && s.document.workPath == nil)
        try b.check(b.outline, "freeform")
        b.checkSettled()

        s.setActiveTool(.pen)
        s.options.vector = try s.options.vector.drawingPenShapes()
        let mask = b.mask
        f.click(140, 10)
        f.click(150, 10)
        #expect(s.document.allLayers.count == 3 && b.mask == mask && s.document.activeLayerID != b.id)
        #expect(b.rowID == nil && s.document.activePath == nil)
    }

    /// A magnetic trace, here of straight segments, joins the mask too, and one that is given up leaves it alone.
    @Test func theMagneticPenDrawsOnTheMask() throws {
        let b = try B([B.square(10, 10)]), f = b.f, s = b.s, mask = b.mask
        try b.choose(.freeformPen)
        s.options.path.magnetic = true
        func trace() { for p in [(80, 20), (140, 20), (140, 90)] { f.click(CGFloat(p.0), CGFloat(p.1), .option) } }
        trace()
        #expect(f.tool.hasPendingState && f.key(.escape) && b.mask == mask && f.step == 0)
        trace()
        #expect(f.key(.return))
        #expect(f.step == 1 && b.outline.count == 2 && b.outline.last?.isClosed == false && b.isChosen && s.document.workPath == nil)
        try b.check(b.outline)
        b.checkSettled()
    }

    /// The first contour of a mask that reveals everything.
    @Test func drawingOnAnEmptyMask() throws {
        let b = try B([]), f = b.f
        #expect(try b.shown().allSatisfy { $0 == 1 })
        try b.choose(.pen)
        for p in [(10, 10), (60, 10), (60, 60), (10, 60), (10, 10)] { f.click(CGFloat(p.0), CGFloat(p.1)) }
        try b.check([B.square(10, 10, 50)])
        #expect(f.step == 5 && b.s.document.workPath == nil)
        for _ in 0..<5 { b.s.undo() }
        #expect(b.isChosen)
        #expect(try b.shown().allSatisfy { $0 == 1 })
    }

    @Test func contourOperationsAndMergeChangeTheMask() throws {
        let one = B.area([B.square(10, 10)]), two = B.area([B.square(30, 30)])
        let areas: [(PathOperation, CGPath)] = [(.combine, one.union(two)), (.subtract, one.subtracting(two)),
                                                (.intersect, one.intersection(two)), (.exclude, one.symmetricDifference(two))]
        for (operation, area) in areas {
            let b = try B([B.square(10, 10), B.square(30, 30)]), s = b.s
            try b.choose(.pathSelection)
            #expect(s.contourOperationReason == "Click a contour to select it first.")
            b.f.click(65, 65)
            #expect(s.contourOperationReason == nil)
            s.setContourOperation(operation)
            #expect(s.contourOperation == operation)
            try b.check(area, "\(operation)")
            #expect(s.mergeContoursReason == nil)
            s.mergeContours()
            #expect(s.history.current.name == "Merge Contours" && b.outline.allSatisfy { $0.operation == nil } && b.isChosen)
            try b.check(area, "\(operation) merged")
            #expect(s.mergeContoursReason == "The contours are already merged.")
            b.checkSettled()
            s.undo()
            try b.check(area, "\(operation) undone")
            #expect(b.isChosen)
        }
        // The first contour cut out of everything.
        let b = try B([B.square(10, 10)])
        try b.choose(.pathSelection)
        b.f.click(30, 30)
        b.s.setContourOperation(.subtract)
        let rest = CGPath(rect: CGRect(x: 0, y: 0, width: 160, height: 140), transform: nil).subtracting(one)
        try b.check(rest, "cut out")
        b.f.dragged(CGPoint(x: 30, y: 30), CGPoint(x: 50, y: 30))
        try b.check(CGPath(rect: CGRect(x: 0, y: 0, width: 160, height: 140), transform: nil).subtracting(B.area([B.square(30, 10)])), "moved")
        b.s.mergeContours()
        try b.check(CGPath(rect: CGRect(x: 0, y: 0, width: 160, height: 140), transform: nil).subtracting(B.area([B.square(30, 10)])), "merged")
    }

    // MARK: Modes and layers

    /// The mask is coverage, so it edits the same in every mode, and no sample of the layer changes.
    @Test(arguments: VectorMaskFixture.Mode.all) func everyMode(mode: VectorMaskFixture.Mode) throws {
        let b = try B([B.square(10, 10)], mode: mode), s = b.s, layer = try #require(s.document.layer(b.id))
        try b.choose()
        b.f.dragged(CGPoint(x: 50, y: 50), CGPoint(x: 90.5, y: 80.25))
        var expected = B.square(10, 10)
        expected.anchors[2] = PathAnchor(CGPoint(x: 90.5, y: 80.25))
        #expect(b.f.step == 1 && s.document.layer(b.id).map(LayerPrint.init) == LayerPrint(layer))
        #expect(s.document.layer(b.id)?.inkRaster?.revision == layer.inkRaster?.revision)
        // A bitmap shows coverage as black or white dots.
        if mode.mode == .bitmap { #expect(b.outline == [expected]) } else { try b.check([expected], "\(mode)") }
        b.checkSettled()
        s.undo()
        if mode.mode != .bitmap { try b.check([B.square(10, 10)], "undone") }
        #expect(b.isChosen)
    }

    /// The vector mask commands work on every kind of layer, and so do the tools.
    @Test func everyKindOfLayer() throws {
        let fill = Layer.pixels("Child", buffer: PixelBuffer(width: B.size.width, height: B.size.height, fill: .black), at: .zero)
        var board = Layer.group("Board", children: [fill])
        board.artboard = Artboard(rect: IntRect(size: B.size), background: .transparent)
        let text = TextContent(string: "Hello", fontName: "Helvetica", fontSize: 90, color: .black)
        let solid = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 0, y: 0, width: 160, height: 140), fill: .black)
        let drawn = ShapeRenderer.render(solid, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, format: .rgba8)
        let layers: [(Layer, Bool)] = [(.group("Group", children: [fill]), true), (board, true),
                                       (Layer(name: "Fill", content: .solidColor(.black)), true),
                                       (Layer(name: "Rectangle", content: .shape(solid, rendered: drawn)), true),
                                       (Layer(name: "Levels", content: .adjustment(.invert)), false),
                                       (Layer(name: "Text", content: .text(text, rendered: RasterContent(format: .rgba8))), false)]
        for (layer, fills) in layers {
            let b = try B([B.square(10, 10)], layer: layer)
            #expect(b.s.pathRows.rows.map(\.name) == ["\(layer.name) vector mask"])
            try b.choose()
            b.f.dragged(CGPoint(x: 50, y: 50), CGPoint(x: 90, y: 80))
            var expected = B.square(10, 10)
            expected.anchors[2] = PathAnchor(CGPoint(x: 90, y: 80))
            #expect(b.mask?.path.subpaths == [expected] && b.f.step == 1, "\(layer.name)")
            if fills { try b.check([expected], layer.name) }
            b.checkSettled(layer.name)
        }
    }

    enum State: CaseIterable { case disabled, unlinked, hidden, position, layerMask }

    /// What the vector mask commands allow, the tools do, and they leave the mask's own settings alone.
    @Test(arguments: State.allCases) func statesThatDoNotRefuse(state: State) throws {
        let b = try B([B.square(10, 10)], configure: { document, id in
            document.updateLayer(id) { layer in
                switch state {
                case .disabled: layer.vectorMask?.isEnabled = false
                case .unlinked: layer.vectorMask?.isLinked = false
                case .hidden: layer.isVisible = false
                case .position: layer.locks = [.position]
                case .layerMask: layer.mask = LayerMask(size: B.size, fill: 255)
                }
            }
        })
        let layer = try #require(b.s.document.layer(b.id)), shown = try b.shown()
        try b.choose()
        #expect(b.s.pathAvailability.delete == nil)
        b.f.dragged(CGPoint(x: 50, y: 50), CGPoint(x: 90, y: 80))
        var expected = B.square(10, 10)
        expected.anchors[2] = PathAnchor(CGPoint(x: 90, y: 80))
        #expect(b.mask?.path.subpaths == [expected] && b.f.step == 1)
        #expect(b.mask?.isEnabled == (state != .disabled) && b.mask?.isLinked == (state != .unlinked))
        #expect(b.s.document.layer(b.id).map(LayerPrint.init) == LayerPrint(layer))
        switch state {
        case .disabled, .hidden: #expect(try b.shown() == shown)
        default: try b.check([expected])
        }
        b.checkSettled()
    }

    /// The control, the command and the tool give the reason the vector mask commands give.
    @Test(arguments: [LayerLocks.pixels, .transparency]) func lockedLayersRefuse(locks: LayerLocks) throws {
        let b = try B([B.square(10, 10), B.square(30, 30)]), f = b.f, s = b.s
        try b.choose(.pathSelection)
        f.click(65, 65)
        s.setLocks(b.id, locks)
        let step = f.step, mask = b.mask, before = DocPrint(s.document)
        func refuses(_ what: String, _ action: () -> Void) {
            s.showMessage("")
            action()
            #expect(s.statusMessage == B.locked, "\(what): \(s.statusMessage ?? "")")
            #expect(b.mask == mask && f.step == step && !f.tool.hasPendingState && DocPrint(s.document) == before, "\(what)")
        }
        #expect(s.contourOperationReason == B.locked && s.mergeContoursReason == B.locked && s.pathAvailability.delete == B.locked)
        #expect(s.document.vectorMaskEditError(b.id) == B.locked)
        refuses("operation") { s.setContourOperation(.subtract) }
        refuses("the tool's operation") { PathTools.setOperation(.subtract, in: s) }
        refuses("merge") { s.mergeContours() }
        refuses("the tool's merge") { PathTools.mergeContours(in: s) }
        refuses("delete path") { s.deleteActivePath() }
        refuses("nudge") { f.key(.right) }
        refuses("delete contour") { f.key(.delete) }
        for tool in [ToolID.pathSelection, .directSelection, .deleteAnchorPoint, .convertPoint, .pen, .curvaturePen] {
            s.setActiveTool(tool)
            refuses(tool.rawValue) { f.dragged(CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 25)) }
        }
        s.setActiveTool(.freeformPen)
        refuses("freeform") { f.dragged(CGPoint(x: 100, y: 100), CGPoint(x: 120, y: 125)) }
        s.options.path.magnetic = true
        refuses("magnetic") { f.dragged(CGPoint(x: 100, y: 100), CGPoint(x: 120, y: 125)) }
        s.setLocks(b.id, [])
        s.setActiveTool(.directSelection)
        f.dragged(CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 25))
        #expect(b.mask != mask)
    }

    @Test func anOutlineAMaskCannotHoldIsRefused() throws {
        let b = try B(), mask = b.mask
        try b.choose()
        b.f.dragged(CGPoint(x: 51.3, y: 60.1), CGPoint(x: 2e9, y: 60))
        #expect(b.s.statusMessage == "The path is too complex or contains coordinates outside the supported range.")
        #expect(b.mask == mask && b.f.step == 0 && b.isChosen)
        b.checkSettled()
    }

    // MARK: Drags

    enum Interruption: CaseIterable { case undo, escape, newLayer, tool, otherLayer, otherPath, deleteLayer, deleteMask, disable, save }

    /// The canvas follows the drag before it ends. Whatever ends it early puts the mask back as it was.
    @Test(arguments: Interruption.allCases) func interruptedDragsRestoreTheMask(interruption: Interruption) async throws {
        let b = try B([B.square(10, 10)], configure: { document, _ in document.paths = [VectorPath(name: "Saved", subpaths: [B.square(100, 90, 20)])] })
        let f = b.f, s = b.s, first = b.mask
        s.perform("Marker") { $0.guides = [Guide(orientation: .vertical, position: 5)] }
        try b.choose()
        let tool = f.tool, step = f.step
        f.down(50, 50)
        f.drag(110, 100)
        try #require(tool.hasPendingState)
        var dragged = B.square(10, 10)
        dragged.anchors[2] = PathAnchor(CGPoint(x: 110, y: 100))
        #expect(await eventually { b.mask?.path.subpaths == [dragged] }, "the live document shows the drag")
        try b.check([dragged], "during the drag")
        #expect(s.committedDocument.layer(b.id)?.vectorMask == first && f.step == step)
        f.drag(100, 100)
        var steps = step
        switch interruption {
        case .undo: s.undo(); #expect(b.isChosen, "undo takes the drag, not the step before it")
        case .escape: #expect(f.key(.escape)); #expect(b.isChosen)
        case .newLayer: s.newLayer(); steps += 1; #expect(b.rowID == nil)
        case .tool: s.setActiveTool(.brush); #expect(b.isChosen)
        case .otherLayer: s.selectLayer(s.document.layers[0].id); #expect(b.rowID == nil && s.document.activePath == nil)
        case .otherPath: s.selectPath(s.document.paths[0].id); #expect(s.document.activePath?.name == "Saved")
        case .deleteLayer: s.deleteLayers([b.id]); steps += 1; #expect(s.document.layer(b.id) == nil && b.rowID == nil)
        case .deleteMask: s.deleteActivePath(); steps += 1; #expect(b.mask == nil && b.rowID == nil && s.history.current.name == "Delete Vector Mask")
        case .disable: s.toggleVectorMaskEnabled(b.id); steps += 1; #expect(b.mask?.isEnabled == false && b.isChosen)
        case .save: s.endPendingToolEdits()
        }
        tool.mouseUp(ToolEvent(location: CGPoint(x: 100, y: 100)), s)
        #expect(!tool.hasPendingState && f.step == steps)
        b.checkSettled("\(interruption)")
        try await Task.sleep(for: .milliseconds(60))
        b.checkSettled("\(interruption): a late preview must not land")
        if interruption == .deleteLayer || interruption == .deleteMask || interruption == .disable { s.undo() }
        #expect(b.mask == first)
        s.setVisibility(s.document.layers[0].id, false)
        try b.check([B.square(10, 10)], "\(interruption)")
    }

    /// A step that is recorded without ending the drag holds the mask on show, and folding a group records nothing. Either
    /// way the layer ends as the current step has it.
    @Test(arguments: [true, false]) func aDragEndedByAnotherChangeLeavesTheCurrentStep(commits: Bool) async throws {
        let b = try B([B.square(10, 10)]), f = b.f, s = b.s, first = b.mask
        s.newGroup()
        let group = try #require(s.document.activeLayerID)
        s.selectLayer(b.id)
        try b.choose()
        f.down(50, 50)
        f.drag(110, 100)
        #expect(await eventually { b.mask?.revision != first?.revision })
        let shown = b.mask
        if commits {
            s.document.updateLayer(b.id) { $0.opacity = 0.5 }
            s.commit("Elsewhere")
        } else { s.setGroupDisclosure(group, expanded: false) }
        f.up(100, 100)
        #expect(b.mask == (commits ? shown : first))
        #expect((s.history.current.name == "Elsewhere") == commits)
        b.checkSettled()
    }

    /// No pointer event builds the mask: with combined contours that takes a while and grows with the path.
    @Test func dragEventsLeaveTheMaskToTheWorker() async throws {
        var contours: [Subpath] = []
        for i in 0..<400 {
            var square = B.square(CGFloat(i % 20) * 7, CGFloat(i / 20) * 6, 9)
            square.operation = i % 2 == 0 ? .combine : .exclude
            contours.append(square)
        }
        let b = try B(contours), f = b.f, revision = b.mask?.revision
        try b.choose()
        f.down(142, 123)
        try #require(f.tool.hasPendingState)
        for i in 1...20 { f.drag(142 + CGFloat(i) / 2, 123) }
        #expect(b.mask?.revision == revision, "the events themselves change nothing")
        #expect(f.tool.overlay(b.s).contains { if case .pathGeometry(let path, _) = $0 { path.subpaths.last?.anchors[2].point.x == 152 } else { false } })
        #expect(await eventually { b.mask?.revision != revision })
        // The canvas follows a pointer that never rests, although each mask takes longer than an event.
        let shown = b.mask?.revision
        var x: CGFloat = 152
        #expect(await eventually(step: { x -= 0.01; f.drag(x, 123) }) { b.mask?.revision != shown })
        f.up(150, 123)
        #expect(f.step == 1 && b.mask?.path.subpaths.last?.anchors[2].point == CGPoint(x: 150, y: 123))
        b.checkSettled()
    }

    /// The canvas redraws what the mask covered and covers now. One that starts filled changes everything around it.
    @Test(arguments: [false, true]) func previewsRedrawWhatTheyChange(inverted: Bool) async throws {
        var square = B.square(10, 10)
        if inverted { square.operation = .subtract }
        let b = try B([square]), f = b.f, s = b.s
        try b.choose()
        var redrawn: [IntRect?] = []
        s.onInvalidate = { redrawn.append($0) }
        func covers(_ area: IntRect) -> Bool {
            redrawn.contains { $0 == nil } || (!inverted && redrawn.contains { $0.map { $0.union(area) == $0 } == true })
        }
        f.down(50, 50)
        f.drag(110, 100)
        #expect(await eventually { !redrawn.isEmpty })
        let changed = IntRect(x: 10, y: 10, width: 100, height: 90)
        #expect(covers(changed) && redrawn.contains { $0 == nil } == inverted, "\(redrawn)")
        redrawn = []
        #expect(f.key(.escape))
        #expect(covers(changed), "cancelled: \(redrawn)")
    }

    // MARK: Choosing the mask

    /// The row follows the active layer. Choosing a layer leaves its mask alone.
    @Test func theRowFollowsTheActiveLayer() throws {
        let b = try B(), s = b.s
        s.duplicateLayer(b.id)
        let copy = try #require(s.document.activeLayerID)
        #expect(s.pathRows.rows.map(\.name) == ["Paint copy vector mask"] && s.document.activePath == nil)
        try b.choose()
        #expect(s.document.activePath?.name == "Paint copy vector mask")
        s.renameLayer(copy, "Sky")
        #expect(b.isChosen && s.document.activePath?.name == "Sky vector mask" && s.pathRows.summary.activeName == "Sky vector mask")
        s.selectLayer(b.id)
        #expect(s.pathRows.rows.map(\.name) == ["Paint vector mask"] && s.document.activePath == nil, "both masks hold one path")
        s.selectLayer(copy)
        #expect(s.document.activePath == nil, "coming back doesn't choose it again")
        s.selectLayer(s.document.layers[0].id)
        #expect(s.pathRows.rows.isEmpty)
        // Painting and moving are the layer's either way.
        s.selectLayer(b.id)
        for chosen in [false, true] {
            if chosen { try b.choose(.move) } else { s.setActiveTool(.move) }
            let before = b.mask?.bounds
            b.f.dragged(CGPoint(x: 30, y: 30), CGPoint(x: 40, y: 35))
            #expect(b.mask?.bounds == before?.offset(by: IntPoint(x: 10, y: 5)) && b.isChosen == chosen)
        }
        #expect(near(s.document.activePath?.subpaths.first?.anchors[1].point, CGPoint(x: 70.7, y: 26.9)), "the outline moved with its layer")
        b.f.session.setActiveTool(.directSelection)
        b.f.dragged(CGPoint(x: 70.7, y: 26.9), CGPoint(x: 80, y: 30))
        s.setVisibility(copy, false)
        try b.check(b.outline, "edited where it moved to")
    }

    @Test func deletingAndAddingAMask() throws {
        let b = try B(), s = b.s, first = b.mask
        try b.choose()
        s.deleteActivePath()
        #expect(b.mask == nil && s.history.current.name == "Delete Vector Mask" && s.document.activePath == nil && s.pathRows.rows.isEmpty)
        s.undo()
        #expect(b.mask == first && b.isChosen)
        s.redo()
        #expect(b.mask == nil)
        s.addVectorMask(b.id)
        #expect(b.rowID != nil && !b.isChosen, "a new mask isn't chosen by itself")
        s.undo(); s.undo()
        s.selectPath(nil)
        #expect(s.document.activePath == nil)
        s.setActiveTool(.directSelection)
        b.f.dragged(CGPoint(x: 51.3, y: 60.1), CGPoint(x: 70, y: 80))
        #expect(b.mask == first && s.statusMessage == "Draw or select a path first.")
    }

    /// With nothing chosen the tools edit the shape, with the mask chosen they edit the mask, and Escape goes back.
    @Test func aCurvedShapeWithAMask() throws {
        let shape = ShapeContent(kind: .cubicPath(try #require(CubicOutline(subpaths: [B.square(10, 10, 100)]))), rect: .zero, fill: .black)
        let raster = ShapeRenderer.render(shape, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, format: .rgba8)
        let b = try B([B.square(30, 30)], layer: Layer(name: "Curve", content: .shape(shape, rendered: raster))), f = b.f, s = b.s
        let mask = b.mask
        s.setActiveTool(.directSelection)
        f.dragged(CGPoint(x: 110, y: 110), CGPoint(x: 120, y: 120))
        let drawn = f.outline
        #expect(drawn?.first?.anchors[2].point == CGPoint(x: 120, y: 120) && b.mask == mask)
        try b.choose()
        f.dragged(CGPoint(x: 70, y: 70), CGPoint(x: 90, y: 95))
        #expect(f.outline == drawn && b.mask?.path.subpaths.first?.anchors[2].point == CGPoint(x: 90, y: 95))
        s.undo()
        #expect(b.mask == mask && b.isChosen && f.outline == drawn, "Undo keeps the mask as what the tools edit")
        #expect(f.key(.escape))
        #expect(s.document.activePath == nil)
        f.dragged(CGPoint(x: 120, y: 120), CGPoint(x: 100, y: 100))
        #expect(f.outline?.first?.anchors[2].point == CGPoint(x: 100, y: 100) && b.mask == mask)
    }

    /// Undo after editing a mask made from a path doesn't go back to the path.
    @Test func undoKeepsTheMaskChosenBesideAPath() throws {
        let b = try B(), s = b.s
        s.deleteVectorMask(b.id)
        s.perform("Pen") { $0.editPath(VectorPath(name: "Work Path", subpaths: [B.square(10, 10)])) }
        s.addVectorMaskFromPath()
        #expect(s.document.activePath?.name == "Work Path" && s.pathRows.rows.map(\.name) == ["Work Path", "Paint vector mask"])
        try b.choose()
        b.f.dragged(CGPoint(x: 50, y: 50), CGPoint(x: 60, y: 60))
        #expect(s.document.workPath?.subpaths == [B.square(10, 10)] && b.outline != [B.square(10, 10)])
        s.undo()
        #expect(b.isChosen && b.outline == [B.square(10, 10)])
        s.redo()
        #expect(b.isChosen && b.outline != [B.square(10, 10)])
        // A click on another path with a selection tool chooses that one, as between two document paths.
        b.f.dragged(CGPoint(x: 120, y: 120), CGPoint(x: 121, y: 120))
        b.f.click(50, 50)
        #expect(s.document.activePath?.name == "Work Path")
    }

    // MARK: Path commands

    @Test func pathCommandsReadTheOutline() throws {
        // Turned in its layer, so the stored path is not the outline.
        let b = try B([B.square(20, 20)], placed: { $0.applying(CGAffineTransform(translationX: 30, y: 0)) }), s = b.s
        let shown = [B.square(50, 20)]
        try b.choose()
        s.loadActivePathAsSelection()
        let selection = try #require(s.document.selection)
        #expect(selection.mask[70, 40] == 255 && selection.mask[45, 40] == 0 && selection.mask[95, 40] == 0)
        #expect(b.isChosen)
        s.perform("Deselect") { $0.selection = nil }

        s.duplicateActivePath()
        #expect(s.document.paths.map(\.name) == ["Paint vector mask copy"] && s.document.activePath?.subpaths == shown)
        #expect(s.history.current.name == "Duplicate Path" && b.mask?.path.subpaths == [B.square(20, 20)])
        try b.choose()
        s.app.foregroundColor = RGBA(r: 1, g: 0, b: 0)
        s.fillActivePathWithForeground()
        #expect(s.history.current.name == "Fill Path", "\(s.statusMessage ?? "")")
        func red(_ x: Int, _ y: Int) -> Float? { s.document.layer(b.id)?.raster?.pixel(atDocument: IntPoint(x: x, y: y)).x }
        #expect(red(70, 40) == 1 && red(45, 40) == 0)
        s.undo()
        #expect(b.isChosen)
        s.strokeActivePath(with: .pencil)
        #expect(s.history.current.name.contains("Stroke") || s.history.current.name == "Pencil", "\(s.history.current.name)")
        #expect((red(50, 40) ?? 0) > 0 || (red(49, 40) ?? 0) > 0)
        s.undo()

        // Another layer can be masked with it, and a shape drawn from it.
        let other = s.document.layers[0].id
        s.addVectorMaskFromPath(other)
        #expect(s.document.layer(other)?.vectorMask?.path.subpaths == shown && b.isChosen)
        s.addVectorMaskFromPath()
        #expect(s.statusMessage == "The layer already has a vector mask.")
        s.makeShapeFromActivePath()
        #expect(b.f.outline == shown)
    }

    @Test func commandsThatDoNotApplySayWhy() throws {
        let b = try B([]), s = b.s, name = "The vector mask is named after its layer. Rename the layer instead."
        try b.choose()
        #expect(s.pathAvailability.makeSelection == "“Paint vector mask” has no anchor points.")
        let rename = try #require(PathsMenu.items(s, rename: { _ in }).first { $0.title == "Rename Path…" })
        #expect(rename.reason == name)
        let id = try #require(b.rowID), step = b.f.step
        s.renamePath(id, to: "Other")
        #expect(s.statusMessage == name && b.f.step == step)
        s.movePath(id, to: 0)
        #expect(b.f.step == step && b.isChosen)
    }

    // MARK: The panel

    private func click(_ list: PathsListController, row: Int, count: Int = 1) throws {
        let table = try #require(list.view?.table), window = try #require(table.window)
        let rect = table.rect(ofRow: row), p = table.convert(NSPoint(x: 120, y: rect.midY), to: nil)
        for n in 1...count {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: 1))
                if type == .leftMouseDown { table.mouseDown(with: event) } else { table.mouseUp(with: event) }
            }
        }
    }

    @Test func theListNamesAndSelectsTheMask() throws {
        _ = NSApplication.shared
        let b = try B(configure: { document, _ in
            document.paths = [VectorPath(name: "Saved", subpaths: [B.square(100, 90, 20)])]
            document.workPath = VectorPath(name: "Work Path", subpaths: [B.square(1, 1)])
        })
        let s = b.s, list = PathsListController(session: s), view = list.makeView()
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 300, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        defer { list.detach(); window.close() }
        let table = view.table
        #expect(TableAccessibility(table).rows.map(\.name) == ["Saved", "Work Path, unsaved", "Paint vector mask"])
        #expect(TableAccessibility(table).selectedCount == 0)
        try click(list, row: 2)
        #expect(TableAccessibility(table).selected == ["Paint vector mask"] && b.isChosen)
        let cell = try #require(table.view(atColumn: 0, row: 2, makeIfNecessary: true))
        #expect(cell.accessibilityCustomActions()?.map(\.name) == ["Select"])
        // It can't be renamed here, or dragged among the saved paths.
        try click(list, row: 2, count: 2)
        #expect(list.renaming == nil && s.statusMessage == "The vector mask is named after its layer. Rename the layer instead.")
        #expect(list.prepareDrag(try #require(b.rowID)) == nil)
        s.selectLayer(s.document.layers[0].id)
        #expect(TableAccessibility(table).rows.map(\.name) == ["Saved", "Work Path, unsaved"] && TableAccessibility(table).selectedCount == 0)
        s.selectLayer(b.id)
        #expect(TableAccessibility(table).rows.map(\.name).last == "Paint vector mask" && TableAccessibility(table).selectedCount == 0)
        try click(list, row: 0)
        #expect(TableAccessibility(table).selected == ["Saved"])
    }

    /// The footer and the options bar, as VoiceOver reads them.
    @Test func buttonsWorkOnTheMaskAndSayWhyNot() async throws {
        let b = try B([B.square(10, 10), B.square(30, 30)]), s = b.s
        try b.choose(.pathSelection)
        let paths = HostedPanel(PathsPanel().environment(s).environment(s.app), size: CGSize(width: 322, height: 240))
        let bar = HostedPanel(OptionsBar().environment(s).environment(s.app), size: CGSize(width: 1000, height: 40))
        defer { paths.close(); bar.close() }
        try #require(await eventually(step: { bar.settle() }) { bar.button("Merge contours")?.isEnabled == true })
        #expect(bar.press("Merge contours"))
        try b.check(B.area([B.square(10, 10)]).union(B.area([B.square(30, 30)])))
        s.setLocks(b.id, .pixels)
        try #require(await eventually(step: { paths.settle() }) { paths.button("Delete current path")?.isEnabled == false })
        #expect(paths.button("Delete current path")?.help.contains(B.locked) == true)
        try #require(await eventually(step: { bar.settle() }) { bar.button("Merge contours")?.help.contains(B.locked) == true })
        s.setLocks(b.id, [])
        try #require(await eventually(step: { paths.settle() }) { paths.button("Delete current path")?.isEnabled == true })
        #expect(paths.press("Load path as a selection") && s.document.selection != nil)
        #expect(paths.press("Delete current path") && b.mask == nil && s.history.current.name == "Delete Vector Mask")
    }

    /// Commits that leave the mask alone don't rebuild the panel.
    @Test func paintingDoesNotTouchThePanel() throws {
        let b = try B(placed: Placement.turned.place), s = b.s
        try b.choose(.brush)
        var heard = 0
        let token = s.pathRows.addListener { _ in heard += 1 }
        defer { s.pathRows.removeListener(token) }
        b.f.dragged(CGPoint(x: 30, y: 30), CGPoint(x: 60, y: 60))
        s.endPendingToolEdits()
        s.toggleVectorMaskLinked(b.id)
        s.setOpacity(b.id, 0.5, commit: true)
        #expect(b.f.step >= 3 && heard == 0 && b.isChosen)
    }

    // MARK: Files

    @Test(arguments: [VectorMaskFixture.Mode(mode: .rgb, depth: .eight), .init(mode: .rgb, depth: .sixteen), .init(mode: .cmyk, depth: .eight)])
    func anEditedMaskSurvivesSaving(mode: VectorMaskFixture.Mode) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vector-mask-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A saved path of the same name must not pass for the mask.
        let b = try B(mode: mode, placed: Placement.perspective.place) { document, _ in
            document.paths = [VectorPath(name: "Paint vector mask", subpaths: [B.square(1, 1)])]
        }
        b.s.selectPath(b.s.pathRows.rows.last?.id)
        b.s.setActiveTool(.directSelection)
        let corner = Placement.perspective.map(CGPoint(x: 51.3, y: 60.1))
        b.f.dragged(corner, corner + CGPoint(x: 10, y: 10))
        try #require(b.f.step == 1 && b.s.document.paths.first?.subpaths == [B.square(1, 1)])
        let native = folder.appendingPathComponent("mask.chroma")
        try DocumentIO.writeNative(b.s.document, to: native)
        let opened = try DocumentIO.read(from: native)
        #expect(opened.layer(b.id)?.vectorMask == b.mask && opened.paths == b.s.document.paths && opened.activePath == nil)
        guard mode.mode == .rgb else { return }
        let psd = folder.appendingPathComponent("mask.psd")
        try DocumentIO.writePSD(b.s.document, flattened: b.s.compositeImage(), to: psd)
        let other = try DocumentIO.read(from: psd)
        #expect(other.activePath == nil)
        let compositor = b.s.compositor
        let alpha = try compositor.displayPreview(other, maxDimension: 160).pixels
        let expected = B.coverage(B.area(b.outline))
        #expect((0..<B.size.area).allSatisfy { abs(alpha.pixel($0 % 160, $0 / 160).w - expected[$0]) <= 3 / 255 })
    }
}

private extension ChromaCore.Document {
    /// What the engine says when asked to change the mask.
    func vectorMaskEditError(_ id: LayerID) -> String? {
        var copy = self
        do { try copy.setVectorMask(VectorMask(path: VectorPath(name: "Other")), for: id); return nil }
        catch { return error.localizedDescription }
    }
}
