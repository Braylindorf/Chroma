import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import SwiftUI
import Testing

/// File ▸ New as a person uses it: the gallery and its search, the live canvas, the settings and what Create makes.
@MainActor
@Suite(.serialized) struct NewDocumentDialogTests {
    private func open(_ app: AppModel, _ name: String) -> HostedPanel {
        let defaults = TestDefaults.make(name)
        defaults.set("web", forKey: "chroma.newDocument.category")
        app.openWindow = nil
        let panel = HostedPanel(NewDocumentDialog(available: NewDocumentDialog.size).environment(app).defaultAppStorage(defaults),
                                size: NewDocumentDialog.size, hasKeyboard: true)
        #expect(panel.wait { panel.button("Create")?.isEnabled == true })
        return panel
    }

    private func create(_ panel: HostedPanel, _ app: AppModel) throws -> ChromaCore.Document {
        #expect(panel.press("Create"))
        return try #require(app.sessions.last?.document)
    }

    // MARK: The live canvas

    /// Where Full HD's bottom right corner is on the resting canvas.
    private static let corner: CGPoint = {
        let stage = CGSize(width: 739, height: 340), scale = 224.0 / 1080 * 0.84
        return CGPoint(x: stage.width / 2 + 960 * scale, y: 68 + 112 + 540 * scale)
    }()

    @Test func draggingTheCanvasResizesTheDocument() throws {
        let app = AppModel(), panel = open(app, "drag")
        defer { panel.close() }
        panel.drag(from: Self.corner, to: CGPoint(x: Self.corner.x + 20, y: Self.corner.y + 10))
        #expect(panel.wait { panel.field("Width").map(panel.value) == "2140 px" })
        #expect(panel.field("Height").map(panel.value) == "1200 px")
        #expect(try create(panel, app).size == IntSize(width: 2140, height: 1200))
    }

    /// A field keeps the keyboard while a template is clicked. Its old text used to come back on the way out.
    @Test func aTemplateOrADragReplacesANumberStillBeingTyped() throws {
        let app = AppModel(), panel = open(app, "typing")
        defer { panel.close() }
        #expect(panel.type("500", into: "Width", leaving: false))
        let laptop = try #require(panel.elements.first { $0.role == .button && $0.label.hasPrefix("Laptop") })
        panel.click(laptop.label, count: 1)
        #expect(panel.wait { panel.field("Width").map(panel.value) == "1366 px" })
        panel.window.makeFirstResponder(nil)
        panel.settle()
        #expect(try create(panel, app).size == IntSize(width: 1366, height: 768))
    }

    @Test func draggingLandsOnRoundNumbersInTheDocumentsUnit() {
        let room = CGSize(width: 1e6, height: 1e6)
        let right = CanvasEdge(x: 1, y: 0), left = CanvasEdge(x: -1, y: 0), corner = CanvasEdge(x: 1, y: 1)
        let pixels = CanvasResize(start: CGSize(width: 1920, height: 1080), scale: 0.25, unit: .pixels, resolution: 72)
        #expect(pixels.step == 10)
        // The canvas is centered, so a point of dragging changes both sides. Either side grows it outward.
        #expect(pixels.size(dragging: right, by: CGSize(width: 10, height: 99), limit: room, keepsProportions: false) == CGSize(width: 2000, height: 1080))
        #expect(pixels.size(dragging: left, by: CGSize(width: -10, height: 0), limit: room, keepsProportions: false) == CGSize(width: 2000, height: 1080))
        let letter = CanvasResize(start: CGSize(width: 2550, height: 3300), scale: 0.06, unit: .inches, resolution: 300)
        #expect(letter.step == 0.25)
        let wider = letter.size(dragging: right, by: CGSize(width: 8, height: 0), limit: room, keepsProportions: false)
        #expect(abs(wider.width - 9.5 * 300) < 0.001 && wider.height == 3300)
        // ⇧ keeps 16:9 exactly, led by the axis that moved further.
        let kept = pixels.size(dragging: corner, by: CGSize(width: 40, height: 1), limit: room, keepsProportions: true)
        #expect(kept.width == 2240 && abs(kept.height - 1260) < 0.001)
        // Never past the stage, and never down to nothing.
        #expect(pixels.size(dragging: right, by: CGSize(width: 900, height: 0), limit: CGSize(width: 2400, height: 1080), keepsProportions: false).width == 2400)
        #expect(pixels.size(dragging: corner, by: CGSize(width: -900, height: -900), limit: room, keepsProportions: false) == CGSize(width: 10, height: 10))
    }

    // MARK: The gallery

    @Test func searchLooksInEveryCategoryAndLeavesOneCardSelected() throws {
        let app = AppModel(), panel = open(app, "search")
        defer { panel.close() }
        #expect(panel.type("1080p", into: "Search templates"))
        #expect(panel.wait { panel.elements.contains { $0.role == .button && $0.label.hasPrefix("Vertical 1080p") } })
        // Web's Full HD and Film & Video's Full HD 1080p have the same settings.
        #expect(panel.type("1920 × 1080", into: "Search templates"))
        func selected() -> [String] {
            panel.elements.filter { $0.role == .button && $0.label.hasPrefix("Full HD") && ($0.node as AnyObject).isAccessibilitySelected?() == true }.map(\.label)
        }
        #expect(panel.wait { selected().count == 1 })
        let video = try #require(panel.elements.first { $0.label.hasPrefix("Full HD 1080p") })
        panel.click(video.label, count: 1)
        #expect(panel.wait { selected() == [video.label] })
        #expect(panel.type("nothing here", into: "Search templates"))
        #expect(panel.wait { panel.shows("No matches for “nothing here”") })
        #expect(panel.press("Print"))
        #expect(panel.wait { panel.elements.contains { $0.label.hasPrefix("Letter,") } })
    }

    // MARK: Settings

    @Test func swatchesAndOrientationReachTheDocument() throws {
        let app = AppModel(), panel = open(app, "settings")
        defer { panel.close() }
        #expect(panel.press("Portrait"))
        #expect(panel.press("Transparent"))
        #expect(try create(panel, app).size == IntSize(width: 1080, height: 1920))
        #expect(app.sessions.last?.openingFill == nil, "an opaque background has a fill")
    }

    @Test func menusHaveANameAndAValue() {
        let app = AppModel(), panel = open(app, "names")
        defer { panel.close() }
        for (name, value) in [("Units", "Pixels"), ("Resolution unit", "Pixels/Inch"), ("Color mode", "RGB Color"), ("Bit depth", "8-bit"),
                              ("Pixel aspect ratio", "Square Pixels"), ("Color profile", "sRGB IEC61966-2.1")] {
            let control = panel.elements.first { $0.label == name }
            #expect(control?.value == value, "\(name): \(String(describing: control))")
        }
    }

    @Test func theSheetFitsTheWindowItOpensOn() {
        #expect(NewDocumentDialog.size(in: nil) == NewDocumentDialog.size)
        #expect(NewDocumentDialog.size(in: CGSize(width: 2560, height: 1400)) == NewDocumentDialog.size)
        #expect(NewDocumentDialog.size(in: CGSize(width: 1000, height: 640)) == CGSize(width: 1000, height: 640))
        #expect(NewDocumentDialog.size(in: CGSize(width: 200, height: 200)) == NewDocumentDialog.minSize)
    }
}
