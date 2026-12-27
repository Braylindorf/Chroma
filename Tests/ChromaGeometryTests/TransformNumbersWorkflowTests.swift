import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import SwiftUI
import Testing

/// The open Free Transform as numbers, through the real options bar, session and canvas events. Every expected corner is
/// worked out here from the definition: scale, then skew, then turn, about the reference point.
@MainActor
@Suite(.serialized) struct TransformNumbersWorkflowTests {
    enum Subject: String, CaseIterable { case pixels, masked, group, several, text, shape, selection }

    private let size = IntSize(width: 260, height: 220)
    private nonisolated static let anchors = ["Top left", "Top", "Top right", "Left", "Center", "Right", "Bottom left", "Bottom", "Bottom right"]

    // MARK: The numbers

    @Test(arguments: Subject.allCases)
    func everyNumberPutsTheCornersWhereItSays(_ subject: Subject) throws {
        let scene = try Scene(subject, size: size)
        defer { scene.close() }
        let source = try #require(scene.quad), box = try #require(Box(source))
        // Scale, skew and turn of what was entered so far, and how far the middle moved.
        var entered = Numbers(x: box.center.x, y: box.center.y)
        func check(_ label: String, _ text: String, _ change: (inout Numbers) -> Void) throws {
            try #require(scene.type(text, into: label))
            change(&entered)
            let quad = try #require(scene.quad)
            expectEqual(quad, entered.corners(of: box, reference: .zero), "\(subject.rawValue) \(label) \(text)")
            #expect(scene.session.history.entries.count == 1)
        }
        try check("X", "133.25") { $0.x = 133.25 }
        try check("Y", "101.5") { $0.y = 101.5 }
        // Linked, as a corner handle keeps proportions.
        try check("W", "150") { $0.width = 1.5; $0.height = 1.5 }
        #expect(scene.value("H") == "150%")
        try check("H", "75") { $0.width = 0.75; $0.height = 0.75 }
        try #require(scene.bar.press("Link width and height"))
        try check("W", "-120") { $0.width = -1.2 }
        try check("H", "90") { $0.height = 0.9 }
        try check("Angle", "33.5") { $0.angle = 33.5 }
        try check("H skew", "12.25") { $0.horizontalSkew = 12.25 }
        try check("V skew", "-7") { $0.verticalSkew = -7 }
        // Nothing else moved.
        let shown = ["X": "133.25px", "Y": "101.5px", "W": "-120%", "H": "90%", "Angle": "33.5°", "H skew": "12.25°", "V skew": "-7°"]
        for (label, value) in shown { #expect(scene.value(label) == value, "\(subject.rawValue) \(label)") }
        // Typing what a field shows, or only visiting it, changes nothing.
        let quad = try #require(scene.quad)
        let sample = scene.session.transformPreview?.revision
        for label in shown.keys {
            try #require(scene.type(scene.value(label)?.filter { "-.0123456789".contains($0) }, into: label))
            try #require(scene.type(nil, into: label))
        }
        #expect(scene.quad == quad && scene.session.transformPreview?.revision == sample)
        // One step, and the layers are still what they were.
        let before = scene.session.document
        scene.session.activeTool.commitPending(scene.session)
        let after = scene.session.document
        #expect(scene.session.history.entries.map(\.name) == ["Open", "Free Transform"])
        #expect(after.allLayers.map(\.kind) == before.allLayers.map(\.kind))
        if case .shape(let shape, _) = after.activeLayer?.content {
            let corners = CGRect(x: 40, y: 50, width: 48, height: 36).corners.map { $0.applying(shape.transform) }
            expectEqual(corners, quad, "shape")
        }
        scene.session.undo()
        #expect(changedLayers(scene.session.document, before).isEmpty)
        scene.session.redo()
        #expect(changedLayers(scene.session.document, after).isEmpty)
    }

    /// What is applied is what the same corners give, at each depth, with the linked mask.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba16f, .rgba32f], [false, true])
    func committedPixelsAreTheOnesOfThoseCorners(_ format: PixelFormat, _ selected: Bool) throws {
        let scene = try Scene(selected ? .selection : .masked, size: size, format: format)
        defer { scene.close() }
        let layer = try #require(scene.session.document.activeLayer), raster = try #require(layer.raster)
        let box = try #require(scene.quad.flatMap(Box.init))
        try #require(scene.type("160", into: "W"))
        try #require(scene.type("-25", into: "Angle"))
        let numbers = Numbers(x: box.center.x, y: box.center.y, width: 1.6, height: 1.6, angle: -25)
        let corners = numbers.corners(of: box, reference: .zero)
        let drawn = scene.session
        drawn.activeTool.commitPending(drawn)
        let result = try #require(drawn.document.activeLayer)
        if selected {
            // The middle of the selection stays, and its edge went out to the new corner.
            let middle = IntPoint(x: Int(box.center.x), y: Int(box.center.y))
            #expect((result.raster?.pixel(atDocument: middle).w ?? 0) > 0.9)
            #expect(drawn.document.selection?.bounds == IntRect(enclosing: boundingRect(corners)))
        } else {
            var expected = drawn.history.entries[0].document
            expected.updateLayer(layer.id) { target in
                target.withPixels {
                    $0 = ImageOps.transform(raster, sourceRect: IntRect(enclosing: box.rect), to: corners, interpolation: .bicubic)
                }
            }
            _ = expected.constrainEdits(since: drawn.history.entries[0].document)
            let reference = try #require(expected.layer(layer.id)?.raster)
            #expect(sameTiles(try #require(result.raster), reference))
            #expect(result.mask?.wordBuffer != layer.mask?.wordBuffer)
        }
        #expect(drawn.history.entries.count == 2)
    }

    // MARK: Quarter turns and flips

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], [("90", LayerTurn.clockwise90), ("-90", .counterClockwise90), ("180", .half), ("270", .counterClockwise90)])
    func aTypedQuarterTurnIsTheRotateCommand(_ format: PixelFormat, _ turn: (String, LayerTurn)) throws {
        for height in [36, 37] {
            let scene = try Scene(.masked, size: size, format: format, height: height)
            defer { scene.close() }
            let command = scene.another()
            try #require(scene.type(turn.0, into: "Angle"))
            scene.session.activeTool.commitPending(scene.session)
            command.turnActiveLayer(turn.1)
            let typed = try #require(scene.session.document.activeLayer), turned = try #require(command.document.activeLayer)
            #expect(sameTiles(try #require(typed.raster), try #require(turned.raster)), "\(turn.0) at \(height)")
            #expect(typed.mask?.wordBuffer == turned.mask?.wordBuffer && typed.mask?.origin == turned.mask?.origin)
        }
    }

    /// There and back is where it began, with no step.
    @Test func turningBackLeavesNoStep() throws {
        let scene = try Scene(.pixels, size: size, height: 37)
        defer { scene.close() }
        for angle in ["90", "180", "-90", "0"] { try #require(scene.type(angle, into: "Angle")) }
        #expect(scene.value("Angle") == "0°")
        scene.session.activeTool.commitPending(scene.session)
        #expect(scene.session.history.entries.count == 1)
    }

    @Test func aNegativeWidthMirrorsTheExactPixels() throws {
        let scene = try Scene(.pixels, size: size)
        defer { scene.close() }
        let before = try #require(scene.session.document.activeLayer?.raster), box = try #require(scene.quad.flatMap(Box.init)?.rect)
        try #require(scene.type("-100", into: "W"))
        #expect(scene.value("H") == "100%", "the flip stays on the side it was typed for")
        scene.session.activeTool.commitPending(scene.session)
        let after = try #require(scene.session.document.activeLayer?.raster)
        for p in [IntPoint(x: 0, y: 0), IntPoint(x: 5, y: 9), IntPoint(x: 30, y: 20)] {
            let from = IntPoint(x: Int(box.minX) + p.x, y: Int(box.minY) + p.y)
            let to = IntPoint(x: Int(box.maxX) - 1 - p.x, y: from.y)
            #expect(after.pixel(atDocument: to) == before.pixel(atDocument: from))
        }
    }

    // MARK: The reference point

    @Test(arguments: anchors + ["dragged"])
    func turningByHandAndByNumberAgreeAtEachPoint(_ name: String) throws {
        let scene = try Scene(.pixels, size: size), hand = try Scene(.pixels, size: size)
        defer { scene.close(); hand.close() }
        let box = try #require(scene.quad.flatMap(Box.init))
        let dragged = CGPoint(x: 103.5, y: 41.25)
        var offset = CGPoint.zero
        for s in [scene, hand] {
            if name == "dragged" {
                s.drag(from: box.center, to: dragged, modifiers: [.option, .control])
                offset = CGPoint(x: (dragged.x - box.center.x) / box.rect.width, y: (dragged.y - box.center.y) / box.rect.height)
            } else {
                try #require(s.bar.press("\(name) reference point"))
                let i = try #require(Self.anchors.firstIndex(of: name))
                offset = CGPoint(x: Double(i % 3 - 1) / 2, y: Double(i / 3 - 1) / 2)
            }
            #expect(s.session.document.layers.map(\.id) == s.session.committedDocument.layers.map(\.id))
        }
        let point = CGPoint(x: box.center.x + offset.x * box.rect.width, y: box.center.y + offset.y * box.rect.height)
        #expect(try #require(scene.reference).distance(to: point) < 1e-9)
        #expect(scene.bar.wait { scene.value("X").flatMap { Double($0.dropLast(2)) } == (point.x * 100).rounded() / 100 })
        // Nothing moved and nothing is undone by it.
        #expect(scene.quad == box.rect.corners && scene.session.history.entries.count == 1)
        for (label, text) in [("Angle", "40"), ("W", "130")] { try #require(scene.type(text, into: label)) }
        let numbers = Numbers(x: point.x, y: point.y, width: 1.3, height: 1.3, angle: 40)
        expectEqual(try #require(scene.quad), numbers.corners(of: box, reference: offset), name)
        #expect(try #require(scene.reference).distance(to: point) < 1e-9, "\(name) stays put")

        // By hand: the same turn from outside the box, then an Option scale that keeps the point where it is.
        let radius = 150.0, start = CGPoint(x: point.x + radius, y: point.y), turn = 40 * Double.pi / 180
        hand.session.beginLayerTransform(.rotate)
        hand.drag(from: start, to: CGPoint(x: point.x + radius * cos(turn), y: point.y + radius * sin(turn)))
        let turned = Numbers(x: point.x, y: point.y, angle: 40)
        expectEqual(try #require(hand.quad), turned.corners(of: box, reference: offset), name)
        #expect(hand.value("Angle") == "40°")
        hand.session.beginLayerTransform(.scale)
        let corner = offset == CGPoint(x: 0.5, y: 0.5) ? 0 : 2
        let at = try #require(hand.quad)[corner]
        hand.drag(from: at, to: point + (at - point) * 1.3, modifiers: [.option, .control])
        expectEqual(try #require(hand.quad), try #require(scene.quad), "\(name) scaled by hand", within: 1e-6)
        #expect(hand.value("W") == "130%" && hand.value("H") == "130%")
    }

    /// The point sits in the middle, where a press has always moved the box.
    @Test func aPressInTheMiddleStillMovesTheBox() throws {
        let scene = try Scene(.pixels, size: size)
        defer { scene.close() }
        let box = try #require(scene.quad.flatMap(Box.init))
        scene.drag(from: box.center, to: box.center + CGPoint(x: 9, y: 4), modifiers: .control)
        #expect(scene.quad == box.rect.offsetBy(dx: 9, dy: 4).corners)
        #expect(scene.reference == box.center + CGPoint(x: 9, y: 4))
        // Moved off the middle, it is taken by a plain drag, settles on a corner, and leaves that corner its handle.
        scene.drag(from: box.center + CGPoint(x: 9, y: 4), to: box.center + CGPoint(x: 20, y: 4), modifiers: .option)
        scene.drag(from: box.center + CGPoint(x: 20, y: 4), to: CGPoint(x: box.rect.maxX + 7, y: box.rect.maxY + 3))
        #expect(scene.reference == CGPoint(x: box.rect.maxX + 9, y: box.rect.maxY + 4))
        #expect(scene.quad == box.rect.offsetBy(dx: 9, dy: 4).corners)
        scene.drag(from: CGPoint(x: box.rect.maxX + 9, y: box.rect.maxY + 4), to: CGPoint(x: box.rect.maxX + 19, y: box.rect.maxY + 14),
                   modifiers: [.shift, .control])
        #expect(scene.quad?[2] == CGPoint(x: box.rect.maxX + 19, y: box.rect.maxY + 14))
        #expect(scene.session.history.entries.count == 1)
    }

    /// Only the point moved: leaving the box changes nothing and adds no step.
    @Test func movingThePointAloneIsNoEdit() throws {
        let scene = try Scene(.pixels, size: size)
        defer { scene.close() }
        let before = scene.session.document
        try #require(scene.bar.press("Bottom right reference point"))
        #expect(scene.session.transformPreview == nil)
        scene.session.activeTool.commitPending(scene.session)
        #expect(scene.session.history.entries.count == 1 && changedLayers(scene.session.document, before).isEmpty)
        // The next box starts from the middle again.
        scene.session.beginLayerTransform()
        #expect(scene.bar.wait { scene.value("X") == "64px" })
    }

    // MARK: Distorted boxes

    @Test func numbersKeepADistortion() throws {
        let scene = try Scene(.pixels, size: size)
        defer { scene.close() }
        let box = try #require(scene.quad.flatMap(Box.init))
        scene.session.beginLayerTransform(.distort)
        scene.drag(from: box.rect.corners[2], to: box.rect.corners[2] + CGPoint(x: 22, y: 13), modifiers: .control)
        let distorted = try #require(scene.quad), middle = distorted.reduce(CGPoint.zero, +) * 0.25
        for (label, text) in [("Angle", "30")] {
            let angle = try #require(scene.value(label)).dropLast()
            #expect(angle == "0")
            try #require(scene.type(text, into: label))
        }
        let turn = CGAffineTransform(rotationAngle: 30 * .pi / 180)
        expectEqual(try #require(scene.quad), distorted.map { middle + ($0 - middle).applying(turn) }, "a distorted box turns whole")
        // Twice its size, whatever the size is now.
        let width = try #require(scene.value("W").flatMap { Double($0.dropLast()) })
        try #require(scene.type(String(width * 2), into: "W"))
        let scale = (width * 2) / Self.exactWidth(distorted, box)
        expectEqual(try #require(scene.quad), distorted.map { middle + ($0 - middle).applying(turn) * scale }, "and grows whole", within: 1e-6)
        scene.session.activeTool.commitPending(scene.session)
        #expect(scene.session.history.entries.count == 2)
    }

    private static func exactWidth(_ quad: [CGPoint], _ box: Box) -> Double {
        ((quad[1].x - quad[0].x) + (quad[2].x - quad[3].x)) / 2 / box.rect.width * 100
    }

    // MARK: Refusals

    @Test(arguments: [("W", "0"), ("H", "0"), ("W", "0.04"), ("W", "900000"), ("H skew", "90"), ("V skew", "-90"), ("H skew", "89.99")])
    func aRefusedNumberChangesNothingAndSaysWhy(_ label: String, _ text: String) throws {
        let scene = try Scene(.masked, size: size)
        defer { scene.close() }
        try #require(scene.type("20", into: "Angle"))
        let quad = scene.quad, shown = scene.value(label), messages = scene.session.statusMessageRevision
        try #require(scene.type(text, into: label))
        #expect(scene.quad == quad)
        #expect(scene.session.statusMessageRevision > messages && scene.session.statusMessage?.isEmpty == false)
        #expect(scene.bar.wait { scene.fieldText(label) == shown.map { String($0.prefix { "-.0123456789".contains($0) }) } })
        #expect(scene.value(label) == shown)
        #expect(scene.session.isFreeTransforming && scene.session.history.entries.count == 1)
    }

    @Test func wordsChangeNothing() throws {
        let scene = try Scene(.pixels, size: size)
        defer { scene.close() }
        try #require(scene.type("wide", into: "W"))
        #expect(scene.fieldText("W") == "100" && scene.session.transformPreview == nil)
    }

    // MARK: Unfinished numbers and commands in the middle

    private enum Ending: CaseIterable { case tool, layer, command, checkbox, undo, escape, drag, turn }

    /// A number still in its field goes to the box it was typed for, once, whatever ends the typing.
    @Test(arguments: 0..<8) func anUnfinishedNumberStaysWithItsBox(_ index: Int) throws {
        let ending = Ending.allCases[index]
        let scene = try Scene(.several, size: size, activeOnly: true)
        defer { scene.close() }
        let s = scene.session, box = try #require(scene.quad.flatMap(Box.init))
        let other = try #require(s.document.layers.first { $0.id != s.document.activeLayerID })
        let active = try #require(s.document.activeLayerID)
        try #require(scene.bar.type("200", into: "W", leaving: false))
        #expect(scene.session.transformPreview == nil, "nothing is applied while typing")
        let doubled = Numbers(x: box.center.x, y: box.center.y, width: 2, height: 2).corners(of: box, reference: .zero)
        switch ending {
        case .tool: s.setActiveTool(.brush)
        case .layer: s.selectLayer(other.id)
        case .command: s.setOpacity(active, 0.5, commit: true)
        case .checkbox: s.endPendingToolEdits()
        case .undo: s.undo()
        case .escape: s.activeTool.cancelPending(s)
        case .drag:
            // The number first, then the drag from what it gave.
            scene.drag(from: box.center, to: box.center + CGPoint(x: 10, y: 6), modifiers: .control)
            expectEqual(try #require(scene.quad), doubled.map { $0 + CGPoint(x: 10, y: 6) }, "drag")
        case .turn:
            s.turnActiveLayer(.half)
            expectEqual(try #require(scene.quad), [doubled[2], doubled[3], doubled[0], doubled[1]], "turn")
        }
        let reached = scene.quad
        for _ in 0..<5 { scene.bar.settle() }
        scene.bar.window.makeFirstResponder(nil)
        for _ in 0..<5 { scene.bar.settle() }
        let raster = try #require(s.document.layer(active)?.raster?.contentBounds())
        switch ending {
        case .tool, .layer, .command, .checkbox:
            #expect(raster == IntRect(enclosing: boundingRect(doubled)))
            #expect(s.history.entries.map(\.name).contains("Free Transform"))
        case .undo, .escape:
            #expect(raster == IntRect(enclosing: box.rect) && s.history.entries.count == 1)
        case .drag, .turn:
            #expect(scene.quad == reached && scene.value("W") == "200%", "the field entered it a second time")
        }
        #expect(s.document.layer(other.id)?.raster?.offset == other.raster?.offset)
        if ending == .layer {
            // A box opened on the other layer starts clean.
            s.beginLayerTransform()
            #expect(scene.bar.wait { scene.value("W") == "100%" && scene.fieldText("W") == "100" })
            #expect(s.transformPreview == nil)
        }
    }

    @Test func returnEntersTheNumberAndEscapeOnlyPutsItBack() throws {
        let scene = try Scene(.pixels, size: size)
        defer { scene.close() }
        try #require(scene.bar.type("80", into: "Angle", leaving: false))
        scene.bar.key(.escape)
        #expect(scene.bar.wait { scene.fieldText("Angle") == "0" })
        #expect(scene.session.isFreeTransforming && scene.session.transformPreview == nil)
        scene.bar.window.makeFirstResponder(nil)
        scene.bar.settle()
        #expect(scene.session.transformPreview == nil)
        try #require(scene.bar.type("80", into: "Angle", leaving: false))
        scene.bar.key(.return)
        #expect(scene.bar.wait { scene.value("Angle") == "80°" })
        #expect(scene.session.isFreeTransforming && scene.session.transformPreview != nil)
        #expect(scene.session.history.entries.count == 1)
        // Then Escape on the canvas leaves the layer as it was.
        #expect(scene.session.activeTool.keyDown(.escape, modifiers: [], scene.session))
        #expect(!scene.session.isFreeTransforming && scene.session.history.entries.count == 1)
    }

    @Test func aFieldLeftAfterADragKeepsTheDrag() throws {
        let scene = try Scene(.pixels, size: size)
        defer { scene.close() }
        let box = try #require(scene.quad.flatMap(Box.init))
        try #require(scene.bar.type(nil, into: "W", leaving: false))
        scene.drag(from: box.rect.corners[2], to: box.rect.corners[2] + CGPoint(x: 24, y: 18), modifiers: .control)
        scene.bar.window.makeFirstResponder(nil)
        #expect(scene.bar.wait { scene.value("W") == "150%" && scene.fieldText("W") == "150" })
        #expect(scene.quad?[2] == box.rect.corners[2] + CGPoint(x: 24, y: 18))
    }

    @Test func transformAgainRepeatsTypedNumbers() throws {
        let scene = try Scene(.several, size: size, activeOnly: true)
        defer { scene.close() }
        let s = scene.session, other = try #require(s.document.layers.first { $0.id != s.document.activeLayerID })
        let box = try #require(scene.quad.flatMap(Box.init))
        try #require(scene.bar.press("Top left reference point"))
        for (label, text) in [("W", "50"), ("X", "60"), ("Angle", "20")] { try #require(scene.type(text, into: label)) }
        let applied = try #require(scene.quad)
        s.activeTool.commitPending(s)
        let first = try #require(s.document.activeLayer?.raster?.planeBounds())
        #expect(first.cgRect.insetBy(dx: -1, dy: -1).contains(boundingRect(applied)))
        s.selectLayer(other.id)
        // The same scale and turn of the other layer, whose middle goes as far.
        let content = try #require(other.raster?.contentBounds())
        let target = try #require(Box(content.cgRect.corners))
        let middle = applied.reduce(CGPoint.zero, +) * 0.25 - box.center + target.center
        let expected = Numbers(x: middle.x, y: middle.y, width: 0.5, height: 0.5, angle: 20).corners(of: target, reference: .zero)
        s.transformAgain()
        #expect(s.history.current.name == "Transform Again")
        let repeated = try #require(s.document.activeLayer?.raster?.planeBounds()).cgRect
        #expect(repeated.insetBy(dx: -1, dy: -1).contains(boundingRect(expected)))
        #expect(boundingRect(expected).insetBy(dx: -2, dy: -2).contains(repeated))
    }

    // MARK: The controls

    @Test(arguments: [ColorScheme.light, .dark]) func everyControlSaysWhatItDoes(_ scheme: ColorScheme) throws {
        let scene = try Scene(.pixels, size: size, scheme: scheme)
        defer { scene.close() }
        let names = ["X", "Y", "W", "H", "Angle", "H skew", "V skew", "Link width and height"] + Self.anchors.map { "\($0) reference point" }
        for name in names {
            let found = scene.bar.elements.filter { $0.label == name && $0.role != .staticText }
            #expect(found.count == 1, "\(name)")
            #expect(found.first?.isEnabled == true && found.first?.help.isEmpty == false, "\(name)")
        }
        scene.session.activeTool.cancelPending(scene.session)
        #expect(scene.bar.wait { scene.bar.field("Angle") == nil && scene.bar.button("Center reference point") == nil })
    }

    @Test func theNumbersScrollWithANarrowBar() throws {
        let scene = try Scene(.pixels, size: size, width: 700)
        defer { scene.close() }
        #expect(scene.bar.host.fittingSize.width <= 700)
        try #require(scene.type("25", into: "V skew"))
        #expect(scene.value("V skew") == "25°")
    }

    // MARK: Support

    /// The corners of an upright box.
    struct Box {
        let rect: CGRect
        var center: CGPoint { CGPoint(x: rect.midX, y: rect.midY) }
        init?(_ quad: [CGPoint]) {
            let r = boundingRect(quad)
            guard quad == [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY),
                           CGPoint(x: r.minX, y: r.maxY)] else { return nil }
            rect = r
        }
    }

    /// The definition, spelled out with one matrix per number.
    struct Numbers {
        var x: Double, y: Double
        var width = 1.0, height = 1.0, angle = 0.0, horizontalSkew = 0.0, verticalSkew = 0.0

        func corners(of box: Box, reference: CGPoint) -> [CGPoint] {
            let r = { (degrees: Double) in degrees * Double.pi / 180 }
            let scale = CGAffineTransform(a: width, b: 0, c: 0, d: height, tx: 0, ty: 0)
            let skew = CGAffineTransform(a: 1, b: tan(r(verticalSkew)), c: tan(r(horizontalSkew)), d: 1, tx: 0, ty: 0)
            let turn = CGAffineTransform(a: cos(r(angle)), b: sin(r(angle)), c: -sin(r(angle)), d: cos(r(angle)), tx: 0, ty: 0)
            let origin = CGPoint(x: box.center.x + reference.x * box.rect.width, y: box.center.y + reference.y * box.rect.height)
            return box.rect.corners.map {
                let p = CGPoint(x: $0.x - origin.x, y: $0.y - origin.y).applying(scale.concatenating(skew).concatenating(turn))
                return CGPoint(x: p.x + x, y: p.y + y)
            }
        }
    }

    private func expectEqual(_ a: [CGPoint], _ b: [CGPoint], _ what: String, within: Double = 1e-8) {
        #expect(a.count == b.count && zip(a, b).allSatisfy { $0.distance(to: $1) < within }, "\(what): \(a) is not \(b)")
    }

    private func changedLayers(_ a: ChromaCore.Document, _ b: ChromaCore.Document) -> [LayerID] {
        a.allLayers.filter { layer in
            guard let other = b.layer(layer.id), layer.mask?.origin == other.mask?.origin,
                  layer.mask?.wordBuffer == other.mask?.wordBuffer else { return true }
            guard let x = layer.raster, let y = other.raster else { return layer.raster != nil || other.raster != nil }
            return !sameTiles(x, y)
        }.map(\.id)
    }

    private func sameTiles(_ a: RasterContent, _ b: RasterContent) -> Bool {
        a.offset == b.offset && a.surface.format == b.surface.format && a.surface.tiles.keys == b.surface.tiles.keys
            && a.surface.tiles.allSatisfy { coordinate, tile in
                b.surface.tiles[coordinate].map { other in
                    tile.withUnsafeBytes { x in other.withUnsafeBytes { x.elementsEqual($0) } }
                } ?? false
            }
    }

    /// A document with one box open, and the real options bar over it.
    @MainActor final class Scene {
        let session: EditorSession
        let bar: HostedPanel
        private let opening: ChromaCore.Document

        init(_ subject: Subject, size: IntSize, format: PixelFormat = .rgba8, height: Int = 36, activeOnly: Bool = false,
             width: CGFloat = 2400, scheme: ColorScheme = .light) throws {
            _ = NSApplication.shared
            let rect = IntRect(x: 40, y: 50, width: 48, height: height), space = ColorProfile.sRGB.cgColorSpace
            func pixels(_ rect: IntRect, _ name: String) -> Layer {
                var buf = PixelBuffer(width: rect.width, height: rect.height)
                for y in 0..<rect.height {
                    for x in 0..<rect.width {
                        buf.setPixel(x, y, SIMD4(Float(x) / 60, Float(y) / 60, 0.25, 1))
                    }
                }
                return Layer.pixels(name, buffer: buf, at: rect.origin, format: format)
            }
            let second = pixels(IntRect(x: 150, y: 120, width: 30, height: 22), "Second")
            var layers: [Layer]
            switch subject {
            case .pixels, .selection: layers = [pixels(rect, "Pixels")]
            case .masked:
                var layer = pixels(rect, "Pixels")
                var mask = LayerMask(size: .zero, origin: rect.origin)
                mask.setWordBuffer(GrayMask16(size: IntSize(width: 2, height: 3), data: [3, 47, 42_984, 16, 39, 7]))
                layer.mask = mask
                layers = [layer]
            case .group: layers = [Layer.group("Group", children: [pixels(rect, "Pixels"), second])]
            case .several: layers = [pixels(rect, "Pixels"), second]
            case .text:
                let text = TextContent(string: "Rotate", fontSize: 24, origin: CGPoint(x: 70, y: 90))
                layers = [Layer(name: "Type", content: .text(text, rendered: TextRenderer.render(text, colorSpace: space)))]
            case .shape:
                let shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: rect.cgRect, fill: .black)
                layers = [Layer(name: "Shape", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: space)))]
            }
            var doc = Document(size: size, pixelFormat: format, layers: layers)
            doc.setActiveLayer(layers[0].id)
            if subject == .several, !activeOnly { doc.selectedLayerIDs = Set(layers.map(\.id)) }
            if subject == .selection { doc.selection = Selection(rect: IntRect(x: 48, y: 56, width: 24, height: 20), canvas: size) }
            opening = doc
            session = Self.session(doc)
            session.beginLayerTransform()
            let view = OptionsBar().environment(session).environment(session.app).environment(\.colorScheme, scheme)
            bar = HostedPanel(view, size: CGSize(width: width, height: OptionMetrics.barHeight), hasKeyboard: true)
            bar.window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        }

        func close() { bar.close() }

        /// The same document in a window of its own, with no box open.
        func another() -> EditorSession { Self.session(opening) }

        private static func session(_ doc: ChromaCore.Document) -> EditorSession {
            let app = AppModel()
            app.openWindow = nil
            app.activeToolID = .move
            app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("transform-numbers")), files: [])
            let session = EditorSession(document: doc, name: "Transform Numbers", app: app)
            session.viewport = Viewport(zoom: 1)
            return session
        }

        /// The corners of the open box, from what the canvas is given.
        var quad: [CGPoint]? {
            if let sample = session.transformPreview { return sample.quad }
            return session.activeTool.overlay(session).lazy.compactMap { item -> [CGPoint]? in
                guard case .handles(let points) = item, points.count == 9 else { return nil }
                return [points[0], points[2], points[4], points[6]]
            }.first
        }

        /// Where the canvas draws the reference point.
        var reference: CGPoint? {
            present()
            return session.activeTool.overlay(session).lazy.compactMap { item -> CGPoint? in
                if case .crosshair(let p) = item { p } else { nil }
            }.first
        }

        func value(_ label: String) -> String? { bar.field(label)?.value }
        func fieldText(_ label: String) -> String? {
            ((bar.field(label)?.node as? NSCell)?.controlView as? NSTextField)?.stringValue
        }
        func type(_ text: String?, into label: String) -> Bool {
            guard bar.wait(until: { bar.field(label) != nil }) else { return false }
            return bar.type(text, into: label)
        }

        /// What the canvas reports once it has drawn the box: the handles are where they are seen.
        func present() {
            if let sample = session.transformPreview { _ = SelectionTools.didPresentTransform(sample, in: session) }
        }

        func drag(from: CGPoint, to: CGPoint, modifiers: ToolModifiers = []) {
            present()
            let tool = session.activeTool
            tool.mouseDown(ToolEvent(location: from, modifiers: modifiers), session)
            tool.mouseDragged(ToolEvent(location: to, modifiers: modifiers), session)
            tool.mouseUp(ToolEvent(location: to, modifiers: modifiers), session)
            bar.settle()
        }
    }
}
