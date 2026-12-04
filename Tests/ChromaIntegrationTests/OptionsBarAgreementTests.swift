import AppKit
import ChromaCore
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// The options bar, the number keys and the bracket keys agree with what each tool uses. The bar is hosted
/// offscreen and read through its accessibility elements, so these tests see the controls a person would.
@MainActor
@Suite(.serialized) struct OptionsBarAgreementTests {
    // MARK: Number keys

    private enum Digits {
        /// Digits change this control, named as the bar names it.
        case control(String, WritableKeyPath<ToolOptions, Double>)
        /// A painting tool without a strength control.
        case ignored
        case layerOpacity
    }

    private static func digits(_ tool: ToolID) -> Digits {
        switch tool {
        case .brush: .control("Opacity", \.paint.brush.opacity)
        case .pencil: .control("Opacity", \.paint.pencil.opacity)
        case .eraser: .control("Opacity", \.paint.eraser.opacity)
        case .cloneStamp: .control("Opacity", \.paint.cloneStamp.opacity)
        case .patternStamp: .control("Opacity", \.paint.patternStamp.opacity)
        case .healingBrush: .control("Opacity", \.paint.healingBrush.opacity)
        case .magicEraser: .control("Opacity", \.paint.magicEraserOpacity)
        case .gradient: .control("Opacity", \.paint.gradientOpacity)
        case .paintBucket: .control("Opacity", \.paint.fillOpacity)
        case .spotHealing: .control("Flow", \.paint.healing.flow)
        case .mixerBrush: .control("Flow", \.paint.mixerBrush.brush.flow)
        case .sponge: .control("Flow", \.paint.toningExposure)
        case .dodge, .burn: .control("Exposure", \.paint.toningExposure)
        case .blur, .sharpen, .smudge: .control("Strength", \.paint.retouchStrength)
        case .colorReplacement, .backgroundEraser: .ignored
        case .move, .artboard, .rectangularMarquee, .ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee,
             .selectionBrush, .lasso, .polygonalLasso, .magneticLasso, .objectSelection, .quickSelection, .magicWand,
             .crop, .perspectiveCrop, .slice, .sliceSelect, .eyedropper, .colorSampler, .ruler,
             .remove, .patch, .contentAwareMove, .redEye,
             .pen, .freeformPen, .curvaturePen, .addAnchorPoint, .deleteAnchorPoint, .convertPoint,
             .pathSelection, .directSelection, .text, .rectangle, .ellipse, .polygon, .line, .hand, .zoom, .rotateView: .layerOpacity
        }
    }

    /// What a digit changes, what it leaves alone and what it says, for every tool.
    @Test(arguments: ToolID.allCases)
    func digitsChangeTheStrengthTheBarShows(_ tool: ToolID) throws {
        let (app, session) = Self.session(tool)
        let options = session.options
        let opacity = session.document.activeLayer?.opacity
        let steps = session.history.entries.count
        let revision = session.statusMessageRevision
        var expected = options

        session.setQuickOpacity(0.37)

        switch Self.digits(tool) {
        case .control(let name, let value):
            expected[keyPath: value] = 0.37
            #expect(session.options[keyPath: value] == 0.37, "\(tool.rawValue) keeps its \(name)")
            #expect(session.statusMessage == "\(name) 37%")
            #expect(session.document.activeLayer?.opacity == opacity)
            #expect(session.history.entries.count == steps)
            // The field the message names is on the bar and shows the new value.
            let bar = Bar(session)
            defer { bar.close() }
            #expect(bar.value(name) == "37%", "\(tool.rawValue) shows \(bar.labels)")
        case .ignored:
            #expect(session.statusMessageRevision == revision, "\(tool.rawValue) says \(session.statusMessage ?? "")")
            #expect(session.document.activeLayer?.opacity == opacity)
            #expect(session.history.entries.count == steps)
        case .layerOpacity:
            #expect(session.document.activeLayer?.opacity == 0.37)
            #expect(session.history.entries.count == steps + 1)
            #expect(session.statusMessage == "Opacity 37%")
        }
        // A Bool, because a failure would otherwise print every option.
        let changedNothingElse = session.options == expected
        #expect(changedNothingElse, "\(tool.rawValue) changed a setting its bar doesn't show")
        #expect(app.activeToolID == tool)
    }

    /// Shift-digits set a brush's Flow where the bar shows it, and otherwise do what plain digits do.
    @Test(arguments: ToolID.allCases)
    func shiftDigitsChangeOnlyAVisibleFlow(_ tool: ToolID) {
        let (_, session) = Self.session(tool)
        let (_, plain) = Self.session(tool)
        let bar = Bar(session)
        defer { bar.close() }
        let showsFlow = bar.labels.contains("Flow")
        session.setQuickOpacity(0.37, flow: true)
        if showsFlow {
            #expect(bar.value("Flow", settlingOn: "37%") == "37%", "\(tool.rawValue)")
            #expect(session.statusMessage == "Flow 37%")
            #expect(session.document.activeLayer?.opacity == 1)
        } else {
            plain.setQuickOpacity(0.37)
            let same = session.options == plain.options
            #expect(same, "\(tool.rawValue) changed a setting its bar doesn't show")
            #expect(session.statusMessage == plain.statusMessage)
            #expect(session.document.activeLayer?.opacity == plain.document.activeLayer?.opacity)
        }
    }

    /// The table above matches the bars: a tool whose digits change no control shows no strength control.
    @Test func toolsWithoutAStrengthControlShowNone() {
        for tool in ToolID.allCases {
            if case .control = Self.digits(tool) { continue }
            let (_, session) = Self.session(tool)
            let bar = Bar(session)
            defer { bar.close() }
            #expect(!bar.labels.isEmpty, "\(tool.rawValue)")
            #expect(Set(bar.labels).isDisjoint(with: ["Opacity", "Flow", "Strength", "Exposure"]), "\(tool.rawValue) shows \(bar.labels)")
        }
    }

    // MARK: Line

    @Test func lineShowsOnlyWhatALineUses() {
        let (_, session) = Self.session(.line)
        for (fill, stroke) in [(true, false), (false, false), (true, true), (false, true)] {
            session.options.vector.fillEnabled = fill
            session.options.vector.strokeEnabled = stroke
            session.options.vector.strokeAlignment = .outside
            let bar = Bar(session)
            defer { bar.close() }
            #expect(bar.labels.contains("Weight"))
            #expect(bar.labels.contains("Stroke"))
            #expect(!bar.labels.contains("Fill"), "a line has no fill to turn on: \(bar.labels)")
            #expect(!bar.labels.contains("Width"), "Weight sets a line's width: \(bar.labels)")
            #expect(!bar.values.contains("Outside"), "a line's stroke has no alignment: \(bar.values)")
            // One color is in use: the stroke color with Stroke on, the other one with it off, whatever the Fill
            // switch of the other shapes says.
            #expect(bar.isEnabled("Stroke color") == stroke)
            #expect(bar.isEnabled("Line color") == !stroke, "Fill \(fill), Stroke \(stroke): \(bar.labels)")
        }
    }

    /// The colors the bar offers are the ones a drawn line takes.
    @Test func lineTakesTheColorTheBarOffers() throws {
        let red = RGBA(r: 1, g: 0, b: 0), blue = RGBA(r: 0, g: 0, b: 1)
        for (fill, stroke) in [(true, false), (false, false), (true, true), (false, true)] {
            let (_, session) = Self.session(.line)
            session.options.vector.fillEnabled = fill
            session.options.vector.fillColor = red
            session.options.vector.strokeEnabled = stroke
            session.options.vector.strokeColor = blue
            session.options.vector.strokeWidth = 11
            session.options.vector.lineWeight = 6
            let tool = session.activeTool
            tool.mouseDown(ToolEvent(location: CGPoint(x: 8, y: 8)), session)
            tool.mouseDragged(ToolEvent(location: CGPoint(x: 40, y: 8)), session)
            tool.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 8)), session)
            guard case .shape(let shape, _)? = session.document.activeLayer?.content else {
                Issue.record("no line was drawn"); continue
            }
            #expect(shape.fill == nil)
            #expect(shape.stroke == (stroke ? blue : red))
            #expect(shape.strokeWidth == 6)
        }
    }

    @Test func closedShapesKeepFillAndStrokeControls() {
        for tool in [ToolID.rectangle, .ellipse, .polygon] {
            let (_, session) = Self.session(tool)
            session.options.vector.strokeEnabled = true
            session.options.vector.strokeAlignment = .outside
            let bar = Bar(session)
            defer { bar.close() }
            for label in ["Fill", "Fill color", "Stroke", "Stroke color", "Width"] {
                #expect(bar.isEnabled(label) == true, "\(tool.rawValue) \(label): \(bar.labels)")
            }
            #expect(bar.values.contains("Outside"), "\(tool.rawValue): \(bar.values)")
            #expect(!bar.labels.contains("Line color"))
        }
    }

    /// Arrowheads are the Line tool's own.
    @Test func lineArrowsAreSetBeforeDrawing() throws {
        for (label, arrow, kind) in [("Arrow at start", \VectorOptions.arrowStart, ShapeKind.line(arrowStart: true, arrowEnd: false)),
                                     ("Arrow at end", \.arrowEnd, .line(arrowStart: false, arrowEnd: true))] {
            let (_, session) = Self.session(.line)
            let bar = Bar(session)
            defer { bar.close() }
            #expect(bar.isEnabled(label) == true, "\(bar.labels)")
            #expect(bar.help(label)?.isEmpty == false)
            #expect(bar.press(label))
            #expect(session.options.vector[keyPath: arrow])
            #expect(try Self.draw(session).kind == kind)
            #expect(bar.press(label))
            #expect(try Self.draw(session).kind == .line(arrowStart: false, arrowEnd: false))
        }
        for tool in [ToolID.rectangle, .ellipse, .polygon] {
            let (_, session) = Self.session(tool)
            let bar = Bar(session)
            defer { bar.close() }
            #expect(Set(bar.labels).isDisjoint(with: ["Arrow at start", "Arrow at end"]), "\(tool.rawValue): \(bar.labels)")
        }
    }

    @Test(arguments: [ToolID.rectangle, .ellipse, .polygon, .line]) func smoothEdgesAreSetBeforeDrawing(_ tool: ToolID) throws {
        let (_, session) = Self.session(tool)
        let bar = Bar(session)
        defer { bar.close() }
        #expect(bar.isEnabled("Smooth edges") == true, "\(tool.rawValue): \(bar.labels)")
        #expect(bar.help("Smooth edges")?.isEmpty == false)
        #expect(try Self.draw(session).antialiased)
        #expect(bar.press("Smooth edges"))
        #expect(!session.options.vector.shapeAntialiased)
        #expect(try !Self.draw(session).antialiased)
        // Hard edges: every pixel is fully covered or empty.
        let raster = try #require(session.document.activeLayer?.raster)
        let bounds = try #require(raster.contentBounds())
        let soft = (bounds.minY..<bounds.maxY).contains { y in
            (bounds.minX..<bounds.maxX).contains { x in ![0, 1].contains(raster.pixel(atDocument: IntPoint(x: x, y: y)).w) }
        }
        #expect(!soft)
        // The bar keeps its height.
        #expect(Bar.contentHeight(session) == OptionMetrics.barHeight)
    }

    /// A shape dragged with the session's tool.
    private static func draw(_ session: EditorSession) throws -> ShapeContent {
        let tool = session.activeTool
        tool.mouseDown(ToolEvent(location: CGPoint(x: 8, y: 8)), session)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 43, y: 31)), session)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 43, y: 31)), session)
        guard case .shape(let shape, _)? = session.document.activeLayer?.content else {
            throw NoShape()
        }
        return shape
    }
    private struct NoShape: Error {}

    // MARK: Eraser

    /// Pencil and Block erase with a hard edge, so their bar has no Hardness and Shift-bracket leaves it alone.
    @Test(arguments: EraserMode.allCases)
    func eraserHardnessFollowsItsMode(_ mode: EraserMode) {
        let (_, session) = Self.session(.eraser)
        session.options.paint.eraserMode = mode
        session.options.paint.eraser.hardness = 0.5
        let bar = Bar(session)
        defer { bar.close() }
        #expect(bar.labels.contains("Hardness") == (mode == .brush), "\(mode.rawValue): \(bar.labels)")
        for label in ["Mode", "Size", "Opacity", "Flow", "Smoothing"] {
            #expect(bar.labels.contains(label), "\(mode.rawValue) lost \(label): \(bar.labels)")
        }
        session.stepBrushHardness(up: true)
        #expect(session.options.paint.eraser.hardness == (mode == .brush ? 0.75 : 0.5))
        session.stepBrushHardness(up: false)
        #expect(session.options.paint.eraser.hardness == 0.5)
    }

    /// Shift-bracket changes only a hardness the active tool's bar shows.
    @Test func bracketsNeverChangeAHiddenHardness() {
        for tool in ToolID.allCases {
            let (_, session) = Self.session(tool)
            let before = session.options
            session.stepBrushHardness(up: false)
            let bar = Bar(session)
            defer { bar.close() }
            let changed = session.options != before
            #expect(changed == bar.labels.contains("Hardness"), "\(tool.rawValue): \(bar.labels)")
        }
    }

    // MARK: Quick Selection

    /// The Size field, the bracket keys and the brush itself stop at the same diameter.
    @Test func quickSelectionSizeStopsAtTheToolsLimit() {
        let limit = 2048.0
        let (_, session) = Self.session(.quickSelection)
        func cursorDiameter() -> Double? {
            guard case .brush(let diameter) = session.activeTool.cursor(session) else { return nil }
            return Double(diameter)
        }
        session.options.selection.quickSelectionDiameter = 1990
        #expect(cursorDiameter() == 1990)
        session.stepBrushSize(up: true)
        #expect(session.options.selection.quickSelectionDiameter == limit)
        session.stepBrushSize(up: true)
        #expect(session.options.selection.quickSelectionDiameter == limit)
        #expect(cursorDiameter() == limit)

        // The field accepts sizes up to the limit and brings a larger one down to it.
        let bar = Bar(session)
        defer { bar.close() }
        #expect(bar.type("2000", into: "Size"))
        #expect(session.options.selection.quickSelectionDiameter == 2000)
        #expect(bar.type("5000", into: "Size"))
        #expect(session.options.selection.quickSelectionDiameter == limit)

        // From the limit, one bracket press is visible at once.
        session.options.selection.quickSelectionDiameter = limit
        session.stepBrushSize(up: false)
        #expect(session.options.selection.quickSelectionDiameter == 1798)
        #expect(cursorDiameter() == 1798)
        session.options.selection.quickSelectionDiameter = 1
        session.stepBrushSize(up: false)
        #expect(session.options.selection.quickSelectionDiameter == 1)
    }

    /// The other brushes keep their own limit.
    @Test func otherBrushSizesStillReach5000() {
        for (tool, size) in [(ToolID.brush, \ToolOptions.paint.brush.diameter), (.remove, \.contentAware.removeDiameter),
                             (.selectionBrush, \.selection.selectionBrushDiameter)] {
            let (_, session) = Self.session(tool)
            session.options[keyPath: size] = 4900
            session.stepBrushSize(up: true)
            #expect(session.options[keyPath: size] == 5000, "\(tool.rawValue)")
        }
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func rotateViewAngleAndReset(scheme: ColorScheme) throws {
        let (_, session) = Self.session(try #require(ToolID(rawValue: "rotateView")))
        session.viewport = Viewport(zoom: 2.5, center: CGPoint(x: 19, y: 12))
        let initial = session.viewport
        let bar = Bar(session, scheme: scheme)
        defer { bar.close() }
        let history = session.history.entries.count
        #expect(bar.value("Angle", settlingOn: "0.0°") == "0.0°")
        #expect(bar.isEnabled("Angle") == true)
        #expect(bar.isEnabled("Reset Rotation") == false)
        #expect(bar.help("Reset Rotation") == "The view is already level.")

        try #require(bar.type("-45.5", into: "Angle"))
        #expect(abs(session.viewport.rotation * 180 / .pi + 45.5) < 1e-9)
        #expect(bar.value("Angle", settlingOn: "-45.5°") == "-45.5°")
        #expect(bar.isEnabled("Reset Rotation", settlingOn: true) == true)
        try #require(bar.type("270", into: "Angle"))
        #expect(bar.value("Angle", settlingOn: "180.0°") == "180.0°")
        try #require(bar.type("-270", into: "Angle"))
        #expect(bar.value("Angle", settlingOn: "-180.0°") == "-180.0°")
        try #require(bar.press("Reset Rotation"))
        #expect(session.viewport == initial)
        #expect(bar.value("Angle", settlingOn: "0.0°") == "0.0°")
        #expect(bar.isEnabled("Reset Rotation", settlingOn: false) == false)
        #expect(session.history.entries.count == history)
        #expect(!session.isDirty)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func freeformPenMagneticControlsMatchTheLasso(_ scheme: ColorScheme) throws {
        let (_, session) = Self.session(.freeformPen)
        let bar = Bar(session, scheme: scheme)
        defer { bar.close() }
        let fields = ["Width", "Contrast", "Frequency"]
        #expect(Set(bar.labels).isDisjoint(with: fields))
        #expect(bar.help("Magnetic")?.isEmpty == false)
        try #require(bar.isEnabled("Magnetic") == true)
        try #require(bar.press("Magnetic"))
        #expect(bar.isEnabled("Curve Fit") == true)
        let lassoOptions = session.options.selection
        for (label, value, expected) in [("Width", "12", "12px"), ("Contrast", "22", "22%"), ("Frequency", "89", "89")] {
            #expect(bar.help(label)?.isEmpty == false)
            try #require(bar.type(value, into: label))
            #expect(bar.value(label, settlingOn: expected) == expected)
        }
        #expect(session.options.selection == lassoOptions)
        session.options.vector.strokeEnabled = true
        session.setPenOutput(.shape)
        #expect(bar.isEnabled("Stroke width", settlingOn: true) == true)
        #expect(bar.isEnabled("Width") == true)
        try #require(bar.press("Magnetic"))
        #expect(Set(bar.labels).isDisjoint(with: ["Contrast", "Frequency", "Stroke width"]))
        #expect(bar.isEnabled("Width") == true)
        try #require(bar.press("Path"))
        #expect(Set(bar.labels).isDisjoint(with: fields))
    }

    // MARK: Support

    private static func session(_ tool: ToolID) -> (AppModel, EditorSession) {
        let app = AppModel()
        app.openWindow = nil
        var d = Document(size: IntSize(width: 64, height: 48), background: .white)
        d.layers.append(Layer.pixels("Paint"))
        d.setActiveLayer(d.layers[1].id)
        let session = EditorSession(document: d, name: "Options", app: app)
        session.setActiveTool(tool)
        return (app, session)
    }
}

/// An options bar in an offscreen window, read and operated through accessibility. SwiftUI builds its accessibility
/// elements only once an assistive app asks for them, which `assistive` stands in for while the bar is open.
@MainActor
final class Bar {
    let window: NSWindow
    private let host: NSView

    init(_ session: EditorSession, scheme: ColorScheme? = nil) {
        _ = NSApplication.shared
        let size = CGSize(width: 2400, height: OptionMetrics.barHeight)
        host = NSHostingView(rootView: OptionsBar().environment(session).environment(session.app)
            .frame(width: size.width, height: size.height))
        window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -4000, y: 0), size: size), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if let scheme { window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua) }
        window.contentView = host
        window.orderFrontRegardless()
        AssistiveClient.begin(self)
        for _ in 0..<50 where labels.isEmpty { settle() }
    }

    /// The popover this bar has open. It closes with the bar.
    private init(popover: NSWindow, content: NSView) {
        window = popover
        host = content
        for _ in 0..<50 where labels.isEmpty { settle() }
    }

    /// Presses a button that opens a popover.
    func openPopover(_ label: String) -> Bar? {
        // The views a popover hangs from join the window with the bar's fields, after its accessibility elements.
        let fields = elements.compactMap { ($0 as? NSCell)?.controlView }
        for _ in 0..<50 where fields.contains(where: { $0.window == nil }) { settle() }
        guard press(label) else { return nil }
        for _ in 0..<50 where window.childWindows?.isEmpty != false { settle() }
        guard let panel = window.childWindows?.first, let content = panel.contentView else { return nil }
        return Bar(popover: panel, content: content)
    }

    func close() {
        AssistiveClient.end(self)
        window.close()
    }

    /// The height the bar asks for when nothing sets it, at the width of a small window.
    static func contentHeight(_ session: EditorSession) -> CGFloat {
        let free = NSHostingView(rootView: OptionsBar().environment(session).environment(session.app).frame(width: 600))
        return free.fittingSize.height
    }

    private func settle() {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        host.layoutSubtreeIfNeeded()
    }

    private var elements: [NSObject] {
        var found: [NSObject] = [], seen: Set<ObjectIdentifier> = []
        func visit(_ element: Any) {
            guard let element = element as? NSObject, seen.insert(ObjectIdentifier(element)).inserted else { return }
            found.append(element)
            (Self.attribute(element, "accessibilityChildren") as? [Any])?.forEach(visit)
        }
        visit(host)
        return found
    }

    private static func attribute(_ element: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
    }

    private static func label(_ element: NSObject) -> String? {
        for name in ["accessibilityLabel", "accessibilityTitle"] {
            if let text = attribute(element, name) as? String, !text.isEmpty { return text }
        }
        return nil
    }

    private func element(_ label: String) -> NSObject? { elements.first { Self.label($0) == label } }

    var labels: [String] { elements.compactMap(Self.label) }
    var values: [String] { elements.compactMap { Self.attribute($0, "accessibilityValue") as? String } }
    /// What a control's value reads as: its text, or the description of its number.
    func value(_ label: String) -> String? {
        element(label).flatMap { element in
            ["accessibilityValue", "accessibilityValueDescription"].lazy.compactMap { Self.attribute(element, $0) as? String }.first
        }
    }
    func value(_ label: String, settlingOn expected: String) -> String? {
        for _ in 0..<50 where value(label) != expected { settle() }
        return value(label)
    }
    /// Nil when no control has this label.
    func isEnabled(_ label: String) -> Bool? { element(label)?.value(forKey: "accessibilityEnabled") as? Bool }

    func isEnabled(_ label: String, settlingOn expected: Bool) -> Bool? {
        for _ in 0..<50 where isEnabled(label) != expected { settle() }
        return isEnabled(label)
    }
    func help(_ label: String) -> String? { element(label).flatMap { Self.attribute($0, "accessibilityHelp") as? String } }
    /// The buttons among `labels` shown as chosen.
    func selected(_ labels: [String]) -> [String] {
        labels.filter { element($0)?.value(forKey: "accessibilitySelected") as? Bool == true }
    }

    /// Presses a button, as an assistive app does. False when there is no such button.
    func press(_ label: String) -> Bool {
        guard let button = element(label), button.responds(to: NSSelectorFromString("accessibilityPerformPress")),
              button.value(forKey: "accessibilityPerformPress") as? Bool == true else { return false }
        settle()
        return true
    }

    /// Types into a numeric field and leaves it, as clicking elsewhere does. False when there is no such field.
    func type(_ text: String, into label: String) -> Bool {
        guard let field = (element(label) as? NSCell)?.controlView as? NSTextField else { return false }
        // The field joins the window in a later display pass than the one that builds its accessibility element.
        for _ in 0..<50 where field.window == nil { settle() }
        guard window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else { return false }
        settle()
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        settle()
        window.makeFirstResponder(nil)
        settle()
        return true
    }
}
