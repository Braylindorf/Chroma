import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

/// The tool palette's contract: slot order, flyout order, shortcuts, permanent raw values, and that a tool
/// whose engine isn't written yet can't be chosen or touch a document through any route.
@MainActor
@Suite struct ToolCatalogTests {
    /// The palette, slot by slot, first tool = the slot's default.
    private static let palette: [[ToolID]] = [
        [.move, .artboard],
        [.rectangularMarquee, .ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee],
        [.selectionBrush, .lasso, .polygonalLasso, .magneticLasso],
        [.objectSelection, .quickSelection, .magicWand],
        [.crop, .perspectiveCrop, .slice, .sliceSelect],
        [.eyedropper, .colorSampler, .ruler],
        [.spotHealing, .remove, .healingBrush, .patch, .contentAwareMove, .redEye],
        [.brush, .pencil, .colorReplacement, .mixerBrush],
        [.cloneStamp, .patternStamp],
        [.eraser, .backgroundEraser, .magicEraser],
        [.gradient, .paintBucket],
        [.blur, .sharpen, .smudge],
        [.dodge, .burn, .sponge],
        [.pen, .freeformPen, .curvaturePen, .addAnchorPoint, .deleteAnchorPoint, .convertPoint],
        [.pathSelection, .directSelection],
        [.text],
        [.rectangle, .ellipse, .polygon, .line],
        [.hand, .rotateView],
        [.zoom],
    ]

    private static let shortcuts: [Character] = ["v", "m", "l", "w", "c", "i", "j", "b", "s", "e", "g", "r", "o", "p", "a", "t", "u", "h", "z"]

    @Test func paletteMatchesTheOwnersOrder() {
        let slots = ToolPalette.clusters.joined().map(\.tools)
        #expect(slots == Self.palette)
        #expect(ToolPalette.clusters.joined().map(\.shortcut) == Self.shortcuts)
        // Every slot appears once, and every tool sits in exactly one slot.
        #expect(Set(ToolPalette.clusters.joined()).count == ToolID.Group.allCases.count)
        #expect(ToolPalette.clusters.joined().count == ToolID.Group.allCases.count)
        let placed = Self.palette.joined()
        #expect(placed.count == ToolID.allCases.count)
        #expect(Set(placed) == Set(ToolID.allCases))
        for group in ToolID.Group.allCases {
            for tool in group.tools { #expect(tool.group == group, "\(tool.rawValue)") }
        }
        #expect(Set(Self.shortcuts).count == Self.shortcuts.count, "each slot has its own key")
    }

    @Test func handShortcutCyclesThroughRotateView() {
        let (app, session) = Self.session()
        #expect(session.selectTool(forShortcut: "h", cycle: false))
        #expect(app.activeToolID == .hand)
        #expect(session.selectTool(forShortcut: "h", cycle: true))
        #expect(app.activeToolID.rawValue == "rotateView")
        #expect(app.activeToolID.displayName == "Rotate View")
        #expect(session.selectTool(forShortcut: "h", cycle: true))
        #expect(app.activeToolID == .hand)
        #expect(session.selectTool(forShortcut: "r", cycle: false))
        #expect(app.activeToolID.group == .retouch)
    }

    /// Raw values are stored in preferences and files: the tools that existed keep their names.
    @Test func existingRawValuesArePermanent() {
        let frozen = ["move", "rectangularMarquee", "ellipticalMarquee", "lasso", "polygonalLasso", "magicWand",
                      "quickSelection", "crop", "eyedropper", "spotHealing", "cloneStamp", "brush", "pencil", "eraser",
                      "gradient", "paintBucket", "blur", "sharpen", "smudge", "dodge", "burn", "sponge", "text",
                      "rectangle", "ellipse", "polygon", "line", "hand", "zoom"]
        for raw in frozen { #expect(ToolID(rawValue: raw) != nil, "\(raw)") }
    }

    @Test func unbuiltToolsAreRefusedEverywhere() {
        let modes: [(ColorMode, BitDepth)] = [(.rgb, .eight), (.rgb, .sixteen), (.rgb, .thirtyTwo), (.cmyk, .eight)]
        for tool in ToolID.unbuilt {
            for (mode, depth) in modes {
                let reason = tool.unavailableReason(mode: mode, depth: depth)
                #expect(reason == "\(tool.displayName) isn't built yet.", "\(tool.rawValue) \(mode)")
            }
            #expect(ToolFactory.make(tool) is PlaceholderTool, "\(tool.rawValue)")
        }
        // Every built tool has a real engine behind it.
        for tool in ToolID.built { #expect(!(ToolFactory.make(tool) is PlaceholderTool), "\(tool.rawValue)") }
    }

    @Test func choosingAnUnbuiltToolChangesNothing() {
        let (app, session) = Self.session()
        session.setActiveTool(.brush)
        let before = session.document
        let steps = session.history.entries.count
        for tool in ToolID.unbuilt {
            let revision = session.statusMessageRevision
            session.setActiveTool(tool)
            #expect(app.activeToolID == .brush, "\(tool.rawValue) became active")
            #expect(session.statusMessageRevision > revision, "\(tool.rawValue) was refused silently")
            #expect(session.statusMessage == "\(tool.displayName) isn't built yet.")
            // The placeholder engine itself must not edit either, should anything reach it.
            let placeholder = ToolFactory.make(tool)
            let e = ToolEvent(location: CGPoint(x: 20, y: 20))
            placeholder.mouseDown(e, session)
            placeholder.mouseDragged(ToolEvent(location: CGPoint(x: 40, y: 30)), session)
            placeholder.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 30)), session)
            #expect(!placeholder.hasPendingState)
        }
        #expect(session.history.entries.count == steps)
        #expect(session.document.layers.map(\.id) == before.layers.map(\.id))
        #expect(session.document.selection == nil)
    }

    @Test func shortcutsCycleOnlyUsableTools() {
        let (app, session) = Self.session()
        // Shift-L cycles every lasso variant.
        #expect(session.selectTool(forShortcut: "l", cycle: false))
        #expect(app.activeToolID == .selectionBrush)
        session.selectTool(forShortcut: "l", cycle: true)
        #expect(app.activeToolID == .lasso)
        session.selectTool(forShortcut: "l", cycle: true)
        #expect(app.activeToolID == .polygonalLasso)
        session.selectTool(forShortcut: "l", cycle: true)
        #expect(app.activeToolID == .magneticLasso)
        session.selectTool(forShortcut: "l", cycle: true)
        #expect(app.activeToolID == .selectionBrush)
        // Shift-M reaches both one-pixel marquees and wraps back to the default.
        session.selectTool(forShortcut: "m", cycle: false)
        #expect(app.activeToolID == .rectangularMarquee)
        for id: ToolID in [.ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee, .rectangularMarquee] {
            session.selectTool(forShortcut: "m", cycle: true)
            #expect(app.activeToolID == id)
        }
        // S and J cycle their built tools, skipping the remaining placeholders.
        session.selectTool(forShortcut: "s", cycle: false)
        #expect(app.activeToolID == .cloneStamp)
        for id: ToolID in [.spotHealing, .remove, .healingBrush, .patch, .contentAwareMove, .redEye, .spotHealing] {
            session.selectTool(forShortcut: "j", cycle: true)
            #expect(app.activeToolID == id)
        }
        // W lands on the first usable tool of the Object Selection slot and remembers the last choice.
        session.selectTool(forShortcut: "w", cycle: false)
        #expect(app.activeToolID == .objectSelection)
        session.selectTool(forShortcut: "w", cycle: true)
        #expect(app.activeToolID == .quickSelection)
        session.selectTool(forShortcut: "w", cycle: true)
        #expect(app.activeToolID == .magicWand)
        session.selectTool(forShortcut: "b", cycle: false)
        session.selectTool(forShortcut: "w", cycle: false)
        #expect(app.activeToolID == .magicWand)
        // P and A enter their default path tools and Shift cycles each slot.
        #expect(session.selectTool(forShortcut: "p", cycle: false))
        #expect(app.activeToolID == .pen)
        for id: ToolID in [.freeformPen, .curvaturePen, .addAnchorPoint, .deleteAnchorPoint, .convertPoint, .pen] {
            #expect(session.selectTool(forShortcut: "p", cycle: true))
            #expect(app.activeToolID == id)
        }
        #expect(session.selectTool(forShortcut: "a", cycle: false))
        #expect(app.activeToolID == .pathSelection)
        #expect(session.selectTool(forShortcut: "a", cycle: true))
        #expect(app.activeToolID == .directSelection)
        #expect(!session.selectTool(forShortcut: "q", cycle: false))
    }

    private static func session() -> (AppModel, EditorSession) {
        let app = AppModel()
        app.openWindow = nil
        var d = Document(size: IntSize(width: 64, height: 48), background: .white)
        d.layers.append(Layer.pixels("Paint"))
        d.setActiveLayer(d.layers[1].id)
        return (app, EditorSession(document: d, name: "Catalog", app: app))
    }
}
