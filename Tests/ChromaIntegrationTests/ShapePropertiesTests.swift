import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// The position and size of a shape in Properties: what the fields read, where typing puts the drawn outline, and
/// what each edit leaves alone. The real panel is hosted offscreen and used through its accessibility elements.
@MainActor
@Suite(.serialized) struct ShapePropertiesTests {
    // MARK: Every kind, mode and depth

    enum Kind: String, CaseIterable {
        case rectangle, rounded, ellipse, triangle, pentagon, star, path

        var shape: ShapeContent {
            let rect = CGRect(x: 20, y: 30, width: 60, height: 40)
            let kind: ShapeKind = switch self {
            case .rectangle: .rectangle(cornerRadius: 0)
            case .rounded: .rectangle(cornerRadius: 8)
            case .ellipse: .ellipse
            case .triangle: .polygon(sides: 3, starInset: 0)
            case .pentagon: .polygon(sides: 5, starInset: 0)
            case .star: .polygon(sides: 5, starInset: 0.5)
            case .path: .path([CGPoint(x: 20, y: 30), CGPoint(x: 80, y: 45), CGPoint(x: 35, y: 70)], closed: true)
            }
            return ShapeContent(kind: kind, rect: rect, fill: .black)
        }
    }

    @Test(arguments: Kind.allCases) func typedNumbersPlaceTheDrawnOutline(_ kind: Kind) throws {
        let p = try Panel(kind.shape)
        defer { p.close() }
        p.prefs.canvasAspectLocked = false
        let start = p.outline
        #expect(p.reads("Shape X", start.minX))
        #expect(p.reads("Shape Y", start.minY))
        #expect(p.reads("Shape width", start.width))
        #expect(p.reads("Shape height", start.height))

        #expect(p.type("100", into: "Shape X"))
        #expect(p.reads("Shape X", 100))
        #expect(p.outline.isClose(to: CGRect(x: 100, y: start.minY, width: start.width, height: start.height)), "\(p.outline)")
        #expect(p.type("-12", into: "Shape Y"))
        #expect(p.outline.isClose(to: CGRect(x: 100, y: -12, width: start.width, height: start.height)), "\(p.outline)")
        #expect(p.type("90", into: "Shape width"))
        #expect(p.outline.isClose(to: CGRect(x: 100, y: -12, width: 90, height: start.height)), "\(p.outline)")
        #expect(p.type("24", into: "Shape height"))
        #expect(p.outline.isClose(to: CGRect(x: 100, y: -12, width: 90, height: 24)), "\(p.outline)")
        #expect(p.steps == ["Edit Shape", "Edit Shape", "Edit Shape", "Edit Shape"])
        // The pixels are those of the shape, and what makes it that shape is untouched.
        #expect(p.ink == p.freshInk)
        switch (kind.shape.kind, p.shape.kind) {
        case (.path(let a, _), .path(let b, let closed)): #expect(a.count == b.count && closed)
        case (let a, let b): #expect(a == b)
        }
        #expect(p.shape.transform == .identity)

        let edited = p.shape
        for _ in 0..<4 { p.session.undo() }
        #expect(p.shape == kind.shape)
        #expect(p.ink == p.freshInk)
        #expect(p.reads("Shape X", start.minX))
        #expect(p.reads("Shape width", start.width))
        for _ in 0..<4 { p.session.redo() }
        #expect(p.shape == edited)
        #expect(p.reads("Shape X", 100))
        #expect(p.reads("Shape height", 24))
    }

    @Test func cubicOutlineShowsBoundsAndStyleAndCanBeResized() throws {
        _ = NSApplication.shared
        let subpath = Subpath(anchors: [
            PathAnchor(CGPoint(x: 20, y: 30), out: CGPoint(x: 40, y: 20)),
            PathAnchor(CGPoint(x: 80, y: 30), in: CGPoint(x: 60, y: 20)),
            PathAnchor(CGPoint(x: 80, y: 70)), PathAnchor(CGPoint(x: 20, y: 70))
        ], isClosed: true)
        let outline = try #require(CubicOutline(subpaths: [subpath]))
        let shape = ShapeContent(kind: .cubicPath(outline), rect: .zero, fill: .white, stroke: .black, strokeWidth: 3)
        let p = try Panel(shape)
        defer { p.close() }
        p.prefs.canvasAspectLocked = false
        #expect(p.reads("Shape X", 20))
        #expect(p.reads("Shape width", 60))
        #expect(p.panel.field("Stroke width") != nil)
        #expect(p.panel.field("Corner radius") == nil)
        #expect(p.type("90", into: "Shape width"))
        #expect(p.reads("Shape width", 90))
        #expect(p.shape.kind == shape.kind)
        #expect(p.ink == p.freshInk)
        p.session.undo()
        #expect(p.shape == shape)
    }

    nonisolated static let modes: [(ColorMode, BitDepth)] = [(.rgb, .eight), (.rgb, .sixteen), (.rgb, .thirtyTwo),
                                                 (.grayscale, .eight), (.grayscale, .sixteen), (.lab, .eight), (.lab, .sixteen)]

    @Test(arguments: modes) func everyModeAndDepthDrawsTheShapeWhereTheFieldsSay(_ mode: ColorMode, _ depth: BitDepth) throws {
        let p = try Panel(ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 20, y: 30, width: 60, height: 40)),
                          mode: mode, depth: depth)
        defer { p.close() }
        p.prefs.canvasAspectLocked = false
        let format = p.raster.surface.format
        let pixels = p.raster
        #expect(p.ink == IntRect(x: 20, y: 30, width: 60, height: 40))
        #expect(p.type("100", into: "Shape X"))
        #expect(p.ink == IntRect(x: 100, y: 30, width: 60, height: 40), "\(p.ink as Any)")
        #expect(p.type("33", into: "Shape height"))
        #expect(p.type("71", into: "Shape width"))
        #expect(p.ink == IntRect(x: 100, y: 30, width: 71, height: 33), "\(p.ink as Any)")
        #expect(p.raster.surface.format == format)
        #expect(p.session.document.colorMode == mode && p.session.document.bitDepth == depth)
        // Exactly full coverage up to the edge, and the color the shape had.
        let inside = p.raster.pixel(atDocument: IntPoint(x: 100, y: 62))
        #expect(inside == pixels.pixel(atDocument: IntPoint(x: 20, y: 30)))
        #expect(inside.w == 1)
        #expect(p.raster.pixel(atDocument: IntPoint(x: 99, y: 40)).w == 0)
        for _ in 0..<3 { p.session.undo() }
        #expect(p.ink == IntRect(x: 20, y: 30, width: 60, height: 40))
    }

    // MARK: Strokes

    /// The fields measure the outline. The stroke sits inside it, across it or outside it, and keeps its width.
    @Test(arguments: StrokeAlignment.allCases) func strokesKeepTheirWidthAroundTheOutline(_ alignment: StrokeAlignment) throws {
        var shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 20, y: 30, width: 60, height: 40),
                                 fill: nil, stroke: .black, strokeWidth: 6)
        shape.strokeAlignment = alignment
        let p = try Panel(shape)
        defer { p.close() }
        p.prefs.canvasAspectLocked = false
        let spread = alignment == .inside ? 0 : alignment == .center ? 3 : 6
        #expect(p.reads("Shape X", 20))
        #expect(p.reads("Shape width", 60))
        #expect(p.type("100", into: "Shape X"))
        #expect(p.type("80", into: "Shape width"))
        #expect(p.reads("Shape X", 100))
        #expect(p.reads("Shape width", 80))
        #expect(p.ink == IntRect(x: 100 - spread, y: 30 - spread, width: 80 + spread * 2, height: 40 + spread * 2), "\(p.ink as Any)")
        #expect(p.shape.strokeWidth == 6 && p.shape.strokeAlignment == alignment)
    }

    // MARK: Lines

    @Test(arguments: [CGSize(width: 50, height: 20), CGSize(width: -50, height: 20), CGSize(width: 50, height: -20), CGSize(width: -50, height: -20)])
    func linesKeepTheirDirection(_ run: CGSize) throws {
        let start = CGPoint(x: run.width < 0 ? 80 : 30, y: run.height < 0 ? 60 : 40)
        let p = try Panel(Self.line(from: start, run))
        defer { p.close() }
        p.prefs.canvasAspectLocked = false
        #expect(p.reads("Shape X", 30))
        #expect(p.reads("Shape Y", 40))
        #expect(p.reads("Shape width", 50))
        #expect(p.reads("Shape height", 20))
        #expect(p.type("100", into: "Shape X"))
        #expect(p.shape.rect.size == run)
        #expect(p.ends.0 == CGPoint(x: run.width < 0 ? 150 : 100, y: start.y))
        #expect(p.type("7", into: "Shape Y"))
        #expect(p.type("90", into: "Shape width"))
        #expect(p.type("35", into: "Shape height"))
        let left = 100.0, top = 7.0
        #expect(p.ends.0 == CGPoint(x: run.width < 0 ? left + 90 : left, y: run.height < 0 ? top + 35 : top))
        #expect(p.ends.1 == CGPoint(x: run.width < 0 ? left : left + 90, y: run.height < 0 ? top : top + 35))
        #expect(p.shape.strokeWidth == 4)
        #expect(p.shape.kind == .line(arrowStart: false, arrowEnd: true))
        #expect(p.reads("Shape width", 90))
        #expect(p.ink == p.freshInk)
    }

    /// A level line has no height. It can be given one, and it can't be shrunk to nothing.
    @Test func aLevelLineCanTiltButNotVanish() throws {
        let p = try Panel(Self.line(from: CGPoint(x: 80, y: 50), CGSize(width: -50, height: 0)))
        defer { p.close() }
        #expect(p.reads("Shape height", 0))
        #expect(p.type("0", into: "Shape width"))
        #expect(p.reads("Shape width", 1))
        #expect(p.ends.0 == CGPoint(x: 31, y: 50) && p.ends.1 == CGPoint(x: 30, y: 50))
        p.session.undo()
        // Linked, with no proportions to keep.
        #expect(p.prefs.canvasAspectLocked)
        #expect(p.type("20", into: "Shape height"))
        #expect(p.ends.0 == CGPoint(x: 80, y: 50) && p.ends.1 == CGPoint(x: 30, y: 70))
        #expect(p.type("100", into: "Shape width"))
        #expect(p.shape.rect.size == CGSize(width: -100, height: 40))
        p.prefs.canvasAspectLocked = false
        #expect(p.type("0", into: "Shape width"))
        #expect(p.ends.0 == CGPoint(x: 30, y: 50) && p.ends.1 == CGPoint(x: 30, y: 90))
    }

    /// An odd line runs through pixel centers. Looking at its fields doesn't move it, and the half shows.
    @Test func halfPixelsShowAndStay() throws {
        let p = try Panel(Self.line(from: CGPoint(x: 30.5, y: 50.5), CGSize(width: 50, height: 0)))
        defer { p.close() }
        #expect(p.reads("Shape X", 30.5))
        for field in ["Shape X", "Shape Y", "Shape width", "Shape height"] { #expect(p.type(nil, into: field)) }
        #expect(p.shape.rect == CGRect(x: 30.5, y: 50.5, width: 50, height: 0))
        #expect(p.steps.isEmpty)
    }

    // MARK: Shapes that were moved or transformed

    @Test(arguments: ["moved with an artboard", "scaled", "flipped", "turned a quarter", "turned", "slanted"])
    func aTransformedShapeReadsAndTakesItsVisibleBox(_ how: String) throws {
        for kind in [Kind.rounded, .pentagon, .ellipse] {
            var shape = kind.shape
            shape.stroke = .black
            shape.strokeWidth = 2
            shape.transform = switch how {
            case "moved with an artboard": CGAffineTransform(translationX: 13, y: -7)
            case "scaled": CGAffineTransform(a: 1.5, b: 0, c: 0, d: 0.8, tx: 4, ty: 9)
            case "flipped": CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 120, ty: 0)
            case "turned a quarter": CGAffineTransform(translationX: 110, y: 10).rotated(by: .pi / 2)
            case "turned": CGAffineTransform(translationX: 40, y: -10).rotated(by: 0.4)
            default: CGAffineTransform(a: 1, b: 0.2, c: 0.3, d: 1, tx: 0, ty: 0)
            }
            let p = try Panel(shape)
            defer { p.close() }
            p.prefs.canvasAspectLocked = false
            let start = p.outline
            #expect(p.reads("Shape X", start.minX))
            #expect(p.reads("Shape height", start.height))
            #expect(p.type("100", into: "Shape X"))
            #expect(p.type("25", into: "Shape Y"))
            #expect(p.outline.isClose(to: CGRect(x: 100, y: 25, width: start.width, height: start.height)), "\(how) \(kind): \(p.outline)")
            #expect(p.type("77", into: "Shape width"))
            #expect(p.outline.isClose(to: CGRect(x: 100, y: 25, width: 77, height: start.height)), "\(how) \(kind): \(p.outline)")
            #expect(p.type("51", into: "Shape height"))
            #expect(p.outline.isClose(to: CGRect(x: 100, y: 25, width: 77, height: 51)), "\(how) \(kind): \(p.outline)")
            #expect(p.reads("Shape X", 100) && p.reads("Shape Y", 25) && p.reads("Shape width", 77) && p.reads("Shape height", 51))
            #expect(p.ink == p.freshInk)
            for _ in 0..<4 { p.session.undo() }
            #expect(p.shape == shape)
        }
    }

    @Test func aTurnedLineTakesItsVisibleBox() throws {
        var line = Self.line(from: CGPoint(x: 80, y: 60), CGSize(width: -50, height: -20))
        line.transform = CGAffineTransform(translationX: 40, y: -10).rotated(by: 0.4)
        let p = try Panel(line)
        defer { p.close() }
        p.prefs.canvasAspectLocked = false
        #expect(p.type("100", into: "Shape X"))
        #expect(p.type("25", into: "Shape Y"))
        #expect(p.type("30", into: "Shape width"))
        #expect(p.type("12", into: "Shape height"))
        let a = p.ends.0.applying(p.shape.transform), b = p.ends.1.applying(p.shape.transform)
        #expect(CGRect(x: b.x, y: b.y, width: a.x - b.x, height: a.y - b.y).isClose(to: CGRect(x: 100, y: 25, width: 30, height: 12)), "\(a) \(b)")
    }

    // MARK: Link, limits and corners

    @Test func theLinkKeepsTheProportionsAsItDoesForTheCanvas() throws {
        let p = try Panel(Kind.rectangle.shape)
        defer { p.close() }
        #expect(p.prefs.canvasAspectLocked)
        #expect(p.type("120", into: "Shape width"))
        #expect(p.outline == CGRect(x: 20, y: 30, width: 120, height: 80))
        #expect(p.reads("Shape height", 80))
        #expect(p.type("20", into: "Shape height"))
        #expect(p.outline == CGRect(x: 20, y: 30, width: 30, height: 20))
        let link = try #require(p.panel.button("Link shape width and height"))
        #expect(p.panel.value(of: link) == "On")
        #expect(p.panel.press("Link shape width and height"))
        #expect(!p.prefs.canvasAspectLocked)
        #expect(p.panel.wait { p.panel.button("Link shape width and height").map(p.panel.value(of:)) == "Off" })
        #expect(p.type("50", into: "Shape width"))
        #expect(p.outline == CGRect(x: 20, y: 30, width: 50, height: 20))
    }

    /// Each digit shows at once. What it shows on the way leaves no mark on the proportions or the corners.
    @Test func typingDigitByDigitEndsWhereTheWholeNumberDoes() throws {
        var shape = ShapeContent(kind: .rectangle(cornerRadius: 10), rect: CGRect(x: 20, y: 30, width: 160, height: 20))
        shape.stroke = .black
        shape.strokeWidth = 2
        let p = try Panel(shape)
        defer { p.close() }
        var seen: [CGFloat] = []
        #expect(p.typeKeys("240", into: "Shape width") { seen.append(p.outline.width) })
        #expect(seen == [2, 24, 240], "each digit is drawn as it is typed")
        #expect(p.outline == CGRect(x: 20, y: 30, width: 240, height: 30))
        #expect(p.shape.kind == .rectangle(cornerRadius: 10))
        #expect(p.steps == ["Edit Shape"])
        p.session.undo()
        #expect(p.shape == shape)
        #expect(p.reads("Shape width", 160))
    }

    @Test func cornersStayValidWhenTheShapeGetsSmall() throws {
        let p = try Panel(ShapeContent(kind: .rectangle(cornerRadius: 15), rect: CGRect(x: 20, y: 30, width: 60, height: 40)))
        defer { p.close() }
        p.prefs.canvasAspectLocked = false
        #expect(p.type("20", into: "Shape height"))
        #expect(p.shape.kind == .rectangle(cornerRadius: 10))
        #expect(p.type("300", into: "Shape X"))
        #expect(p.shape.kind == .rectangle(cornerRadius: 10))
        #expect(p.type("0", into: "Shape width"))
        #expect(p.reads("Shape width", 1))
        #expect(p.outline == CGRect(x: 300, y: 30, width: 1, height: 20))
        #expect(p.shape.kind == .rectangle(cornerRadius: 0.5))
    }

    // MARK: Units

    @Test func theFieldsFollowTheRulerUnit() throws {
        let p = try Panel(Kind.rectangle.shape)
        defer { p.close() }
        p.prefs.canvasAspectLocked = false
        p.prefs.rulerUnit = .inches   // 72 ppi
        #expect(p.panel.wait { p.panel.field("Shape width").map(p.panel.value(of:)) == "0.833 in" })
        for field in ["Shape X", "Shape Y", "Shape width", "Shape height"] { #expect(p.type(nil, into: field)) }
        #expect(p.steps.isEmpty && p.shape == Kind.rectangle.shape)
        #expect(p.type("1.5", into: "Shape X"))
        #expect(p.outline == CGRect(x: 108, y: 30, width: 60, height: 40))
        p.prefs.rulerUnit = .percent   // of the 240 × 160 canvas
        #expect(p.panel.wait { p.panel.field("Shape X").map(p.panel.value(of:)) == "45 %" })
        #expect(p.type("50", into: "Shape height"))
        #expect(p.outline == CGRect(x: 108, y: 30, width: 60, height: 80))
    }

    // MARK: Steps

    @Test func anEditThatChangesNothingMakesNoStep() throws {
        let p = try Panel(Kind.pentagon.shape)
        defer { p.close() }
        for field in ["Shape X", "Shape Y", "Shape width", "Shape height"] {
            #expect(p.type(nil, into: field))
            let shown = try #require(p.panel.field(field)).value.replacingOccurrences(of: " px", with: "")
            #expect(p.type(shown, into: field))
        }
        #expect(p.steps.isEmpty && p.shape == Kind.pentagon.shape)
        // Away and back before leaving the field.
        let x = try #require(p.panel.field("Shape X")).value.replacingOccurrences(of: " px", with: "")
        #expect(p.typeEach(["100", x], into: "Shape X"))
        #expect(p.steps.isEmpty)
        #expect(p.reads("Shape X", p.outline.minX))
        // A later change from elsewhere shows.
        p.session.perform("Elsewhere") { d in
            let moved = ShapeContent(kind: .ellipse, rect: CGRect(x: 5, y: 6, width: 7, height: 8))
            let raster = ShapeRenderer.render(moved, colorSpace: d.colorSpace, format: d.pixelFormat)
            d.updateLayer(p.id) { $0.content = .shape(moved, rendered: raster) }
        }
        #expect(p.reads("Shape X", 5))
        #expect(p.reads("Shape height", 8))
    }

    // MARK: Locks

    private static func lockMessage(_ locks: LayerLocks) -> String {
        locks.contains(.pixels) ? "“Shape” is locked." : "“Shape” is locked. Unlock its position to move or resize it."
    }

    @Test(arguments: [LayerLocks.position, .all]) func aLockedShapeCantBePlaced(_ locks: LayerLocks) throws {
        let p = try Panel(Kind.rectangle.shape)
        defer { p.close() }
        let fields = ["Shape X", "Shape Y", "Shape width", "Shape height"]
        for field in fields { #expect(p.panel.field(field)?.isEnabled == true) }
        p.session.setLocks(p.id, locks)
        #expect(p.panel.wait { fields.allSatisfy { p.panel.field($0)?.isEnabled == false } })
        for field in fields {
            #expect(p.panel.field(field)?.help == Self.lockMessage(locks), "\(field)")
        }
        p.session.setLocks(p.id, [])
        #expect(p.panel.wait { fields.allSatisfy { p.panel.field($0)?.isEnabled == true } })
        #expect(p.type("100", into: "Shape X"))
        #expect(p.outline.minX == 100)
    }

    /// The engine refuses too, live and finished.
    @Test(arguments: [LayerLocks.position, .all]) func theEngineLeavesALockedShapeWhereItIs(_ locks: LayerLocks) throws {
        let p = try Panel(Kind.rectangle.shape, needsFields: false)
        defer { p.close() }
        p.session.setLocks(p.id, locks)
        let steps = p.steps
        var moved = p.shape
        moved.rect.origin.x = 100
        for name in [nil, "Edit Shape"] {
            p.session.updateShape(p.id, moved, commit: name)
            #expect(p.shape == Kind.rectangle.shape)
            #expect(p.ink == IntRect(x: 20, y: 30, width: 60, height: 40))
            #expect(p.session.statusMessage == Self.lockMessage(locks))
        }
        moved = p.shape
        moved.transform = CGAffineTransform(translationX: 5, y: 0)
        p.session.updateShape(p.id, moved, commit: "Edit Shape")
        #expect(p.shape == Kind.rectangle.shape)
        #expect(p.steps == steps)
        p.session.setLocks(p.id, [])
        p.session.updateShape(p.id, moved, commit: "Edit Shape")
        #expect(p.ink == IntRect(x: 25, y: 30, width: 60, height: 40))
    }

    @Test func aHiddenShapeCanStillBePlaced() throws {
        let p = try Panel(Kind.rectangle.shape)
        defer { p.close() }
        p.session.setVisibility(p.id, false)
        #expect(p.type("100", into: "Shape X"))
        #expect(p.outline.minX == 100)
        #expect(p.session.document.layer(p.id)?.isVisible == false)
    }

    // MARK: Masks

    @Test(arguments: [true, false]) func aLinkedMaskGoesWithTheShape(_ linked: Bool) throws {
        var mask = LayerMask(size: IntSize(width: 60, height: 40), fill: 0, origin: IntPoint(x: 20, y: 30))
        for y in 0..<40 { for x in 0..<30 { mask.buffer[x, y] = 255 } }
        mask.touch()
        mask.isLinked = linked
        let p = try Panel(Kind.rectangle.shape, mask: mask)
        defer { p.close() }
        p.prefs.canvasAspectLocked = false
        func revealed(_ x: Int) -> Bool { (p.session.document.layer(p.id)?.mask?.value(atDocument: IntPoint(x: x, y: 50)) ?? 0) > 127 }
        #expect(revealed(21) && revealed(48) && !revealed(51))
        // Digit by digit, so the mask is placed more than once.
        #expect(p.typeKeys("100", into: "Shape X"))
        #expect(p.session.document.layer(p.id)?.mask?.origin == (linked ? IntPoint(x: 100, y: 30) : mask.origin))
        #expect(linked ? revealed(101) && revealed(128) && !revealed(131) : revealed(21) && !revealed(51))
        #expect(p.typeKeys("120", into: "Shape width"))
        #expect(linked ? revealed(101) && revealed(157) && !revealed(163) : revealed(21) && !revealed(51))
        p.session.undo()
        p.session.undo()
        #expect(p.session.document.layer(p.id)?.mask?.origin == mask.origin)
        #expect(p.session.document.layer(p.id)?.mask?.buffer.data == mask.buffer.data)
    }

    // MARK: Pending edits

    /// Free Transform and a drag end first, as their own step, and the field then places the shape they left.
    @Test(arguments: ["transform", "drag"]) func aPendingEditSettlesBeforeAFieldEdit(_ pending: String) throws {
        let p = try Panel(Kind.rectangle.shape)
        defer { p.close() }
        p.prefs.canvasAspectLocked = false
        p.session.setActiveTool(.move)
        if pending == "transform" { SelectionTools.beginFreeTransform(p.session) }
        let tool = p.session.activeTool
        func event(_ x: Double, _ y: Double) -> ToolEvent { ToolEvent(location: CGPoint(x: x, y: y), modifiers: .control) }
        tool.mouseDown(event(50, 50), p.session)
        tool.mouseDragged(event(57, 72), p.session)
        if pending == "transform" { tool.mouseUp(event(57, 72), p.session) }
        #expect(tool.hasPendingState)
        #expect(p.steps.isEmpty)
        #expect(p.type("100", into: "Shape X"))
        #expect(!tool.hasPendingState)
        #expect(p.steps.count == 2 && p.steps.last == "Edit Shape", "\(p.steps)")
        #expect(p.outline.isClose(to: CGRect(x: 100, y: 52, width: 60, height: 40)), "\(p.outline)")
        #expect(p.ink == IntRect(x: 100, y: 52, width: 60, height: 40))
        #expect(p.reads("Shape X", 100) && p.reads("Shape Y", 52))
        p.session.undo()
        #expect(p.outline.isClose(to: CGRect(x: 27, y: 52, width: 60, height: 40)), "\(p.outline)")
        p.session.undo()
        #expect(p.shape == Kind.rectangle.shape)
    }

    /// The field still shows where the shape was. Typing where the transform has put it changes nothing more.
    @Test func typingWhatThePendingTransformDidMakesNoSecondStep() throws {
        let p = try Panel(Kind.rectangle.shape)
        defer { p.close() }
        p.session.setActiveTool(.move)
        SelectionTools.beginFreeTransform(p.session)
        let tool = p.session.activeTool
        for (phase, x) in [(tool.mouseDown, 50.0), (tool.mouseDragged, 57), (tool.mouseUp, 57)] {
            phase(ToolEvent(location: CGPoint(x: x, y: 50), modifiers: .control), p.session)
        }
        #expect(p.type("27", into: "Shape X"))
        #expect(p.steps == ["Free Transform"])
        #expect(p.outline.isClose(to: CGRect(x: 27, y: 30, width: 60, height: 40)), "\(p.outline)")
        #expect(p.reads("Shape X", 27))
        p.session.undo()
        #expect(p.shape == Kind.rectangle.shape)
        #expect(p.reads("Shape X", 20))
    }

    // MARK: Support

    private static func line(from start: CGPoint, _ run: CGSize) -> ShapeContent {
        ShapeContent(kind: .line(arrowStart: false, arrowEnd: true), rect: CGRect(origin: start, size: run), fill: nil, stroke: .black, strokeWidth: 4)
    }

    /// A document with one shape and the Properties panel showing it.
    @MainActor
    private final class Panel {
        let session: EditorSession
        let prefs = CanvasPreferences(defaults: TestDefaults.make("shapes"))
        let id: LayerID
        let panel: HostedPanel

        init(_ shape: ShapeContent, mode: ColorMode = .rgb, depth: BitDepth = .eight, mask: LayerMask? = nil, needsFields: Bool = true) throws {
            let app = AppModel()
            app.openWindow = nil
            var d = Document(size: IntSize(width: 240, height: 160), background: .white)
            if mode != .rgb || depth != .eight { d.convertColorMode(to: mode, depth: depth) }
            var layer = Layer(name: "Shape", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: d.colorSpace, format: d.pixelFormat)))
            layer.mask = mask
            id = layer.id
            d.layers.append(layer)
            d.setActiveLayer(id)
            session = EditorSession(document: d, name: "Shape", app: app)
            let controller = PropertiesController(session: session, app: app, prefs: prefs)
            panel = HostedPanel(Host(controller: controller), size: CGSize(width: 300, height: 900))
            _ = panel.wait { panel.field("Shape X") != nil || panel.elements.contains { $0.label == "Smooth edges" } }
            guard !needsFields || panel.field("Shape X") != nil else {
                panel.close()
                throw Missing(description: "Properties has no field called Shape X")
            }
        }

        private struct Missing: Error, CustomStringConvertible { let description: String }

        private struct Host: NSViewRepresentable {
            let controller: PropertiesController
            func makeNSView(context: Context) -> PropertiesPanelView { controller.makeView() }
            func updateNSView(_ view: PropertiesPanelView, context: Context) {}
        }

        func close() { panel.close() }

        var layer: Layer? { session.document.layer(id) }
        var shape: ShapeContent {
            if case .shape(let s, _)? = layer?.content { return s }
            return ShapeContent(kind: .ellipse, rect: .null)
        }
        var raster: RasterContent { layer?.raster ?? RasterContent() }
        /// The box of the outline as it is drawn.
        var outline: CGRect { ShapeRenderer.path(of: shape).boundingBoxOfPath }
        var ink: IntRect? { raster.contentBounds() }
        /// The ink of the same shape drawn from scratch.
        var freshInk: IntRect? {
            ShapeRenderer.render(shape, colorSpace: session.document.colorSpace, format: session.document.pixelFormat).contentBounds()
        }
        var ends: (CGPoint, CGPoint) {
            let r = shape.rect
            return (r.origin, CGPoint(x: r.origin.x + r.size.width, y: r.origin.y + r.size.height))
        }
        /// The steps since the document opened.
        var steps: [String] { session.history.entries.dropFirst().map(\.name) }

        func reads(_ field: String, _ pixels: Double) -> Bool {
            let text = NumberText.format(pixels, precision: 1) + " px"
            return panel.wait { panel.field(field).map(panel.value(of:)) == text }
        }

        func type(_ text: String?, into field: String) -> Bool { panel.type(text, into: field) }

        /// Types a number key by key and leaves the field.
        func typeKeys(_ text: String, into field: String, each: () -> Void = {}) -> Bool {
            typeEach(text.indices.map { String(text[...$0]) }, into: field, each: each)
        }

        /// Has a field hold each text in turn, then leaves it.
        func typeEach(_ texts: [String], into name: String, each: () -> Void = {}) -> Bool {
            guard let element = panel.field(name), let field = (element.node as? NSCell)?.controlView as? NSTextField,
                  panel.wait(until: { field.window != nil }), panel.window.makeFirstResponder(field),
                  let editor = field.currentEditor() as? NSTextView else { return false }
            panel.settle()
            for text in texts {
                editor.selectAll(nil)
                editor.insertText(text, replacementRange: editor.selectedRange())
                panel.settle()
                panel.settle()
                each()
            }
            panel.window.makeFirstResponder(nil)
            panel.settle()
            return true
        }
    }
}

private extension CGRect {
    func isClose(to other: CGRect) -> Bool {
        abs(minX - other.minX) < 1e-6 && abs(minY - other.minY) < 1e-6 && abs(width - other.width) < 1e-6 && abs(height - other.height) < 1e-6
    }
}
