import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import SwiftUI
import Testing

@MainActor
@Suite(.serialized) struct DockWorkspaceTests {
    private func makeSession(size: IntSize = IntSize(width: 64, height: 64), format: PixelFormat = .rgba8) -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        var doc = Document(size: size, background: .white)
        if format != doc.pixelFormat { doc.convertPixelFormat(to: format) }
        return EditorSession(document: doc, name: "PatternTest", app: app)
    }

    @Test(arguments: [PixelFormat.rgba8, PixelFormat.rgba16f])
    func patternFillAndUndoThroughEditorSession(format: PixelFormat) throws {
        let session = makeSession(format: format)
        let layerID = try #require(session.document.activeLayerID)
        session.setSelection(Selection(rect: IntRect(x: 8, y: 8, width: 16, height: 16), canvas: session.document.size), name: "Select")

        var buf = PixelBuffer(width: 2, height: 2)
        buf.setPixel(0, 0, RGBA(r: 1, g: 0, b: 0, a: 1).premultiplied)
        buf.setPixel(1, 0, RGBA(r: 0, g: 0, b: 1, a: 1).premultiplied)
        buf.setPixel(0, 1, RGBA(r: 0, g: 1, b: 0, a: 1).premultiplied)
        buf.setPixel(1, 1, RGBA(r: 0, g: 0, b: 0, a: 1).premultiplied)
        let pattern = ChromaCore.Pattern(name: "Tiny", buffer: buf)

        let historyBefore = session.history.entries.count
        session.fillSelection(with: pattern)
        #expect(session.history.entries.count == historyBefore + 1)
        #expect(session.history.undoName == "Fill with Pattern")

        let rasterAfter = try #require(session.document.layer(layerID)?.raster)
        #expect(rasterAfter.surface.format == format)
        // Inside selection: tiled red/blue
        #expect(abs(RGBA(premultiplied: rasterAfter.pixel(atDocument: IntPoint(x: 8, y: 8))).r - 1) < 0.02)
        #expect(abs(RGBA(premultiplied: rasterAfter.pixel(atDocument: IntPoint(x: 9, y: 8))).b - 1) < 0.02)
        // Outside selection: white background untouched
        let outside = RGBA(premultiplied: rasterAfter.pixel(atDocument: IntPoint(x: 2, y: 2)))
        #expect(abs(outside.r - 1) < 0.02 && abs(outside.g - 1) < 0.02 && abs(outside.b - 1) < 0.02)

        // Single undo restores the white pixels inside selection
        session.undo()
        let rasterUndone = try #require(session.document.layer(layerID)?.raster)
        let restored = RGBA(premultiplied: rasterUndone.pixel(atDocument: IntPoint(x: 8, y: 8)))
        #expect(abs(restored.r - 1) < 0.02 && abs(restored.g - 1) < 0.02 && abs(restored.b - 1) < 0.02)

        // Redo reapplies
        session.redo()
        let rasterRedone = try #require(session.document.layer(layerID)?.raster)
        #expect(abs(RGBA(premultiplied: rasterRedone.pixel(atDocument: IntPoint(x: 9, y: 8))).b - 1) < 0.02)
    }

    @Test func definePatternFromSelectionThroughEditorSession() throws {
        let session = makeSession()
        let defaults = TestDefaults.make("define.pattern")
        let store = PatternPresetStore(defaults: defaults)
        let initialCount = store.patterns.count

        // Paint a green square at (10, 12, 8×6) and select it
        session.setSelection(Selection(rect: IntRect(x: 10, y: 12, width: 8, height: 6), canvas: session.document.size), name: "Select")
        session.fillSelection(with: RGBA(r: 0, g: 1, b: 0, a: 1))

        let defined = try #require(session.definePattern(named: "Green Patch", into: store))
        #expect(defined.name == "Green Patch")
        #expect(defined.size == IntSize(width: 8, height: 6))
        #expect(abs(defined.color(atX: 3, y: 2).g - 1) < 0.02)
        #expect(abs(defined.color(atX: 3, y: 2).r - 0) < 0.02)
        #expect(store.patterns.count == initialCount + 1)
        #expect(store.selectedPattern?.id == defined.id)
    }

    @Test func gradientPresetStorePersistenceAndToolBinding() throws {
        let defaults = TestDefaults.make("gradient.presets")
        let app = AppModel()
        let store1 = GradientPresetStore(defaults: defaults)
        #expect(store1.presets.count == GradientEditor.presets.count)

        let custom = ColorGradient.twoColor(RGBA(r: 1, g: 0, b: 0.5), RGBA(r: 0, g: 0.8, b: 1), name: "Neon")
        let added = store1.add(custom)
        store1.apply(added, to: app)
        #expect(app.toolOptions.paint.gradientPreset == .custom)
        #expect(app.toolOptions.paint.customGradient == added.gradient)

        store1.rename(id: added.id, to: "Cyber Neon")
        let firstID = try #require(store1.presets.first?.id)
        store1.delete(id: firstID)

        // Reload from same UserDefaults
        let store2 = GradientPresetStore(defaults: defaults)
        #expect(store2.presets.contains(where: { $0.id == added.id && $0.gradient.name == "Cyber Neon" }))
        #expect(!store2.presets.contains(where: { $0.id == firstID }))

        store2.restoreDefaults()
        #expect(store2.presets.contains(where: { $0.id == firstID }))
    }

    @Test func patternPresetStorePersistence() throws {
        let defaults = TestDefaults.make("pattern.presets")
        let store1 = PatternPresetStore(defaults: defaults)
        #expect(store1.patterns.count == ChromaCore.Pattern.builtInPresets.count)

        let custom = ChromaCore.Pattern(name: "Custom Tile", buffer: PixelBuffer(width: 4, height: 4, fill: RGBA(r: 0.2, g: 0.4, b: 0.8)))
        store1.add(custom)
        store1.rename(id: custom.id, to: "Ocean Tile")
        let builtInID = try #require(ChromaCore.Pattern.builtInPresets.first?.id)
        store1.delete(id: builtInID)

        let store2 = PatternPresetStore(defaults: defaults)
        #expect(store2.selectedPattern?.id == custom.id)
        #expect(store2.patterns.contains(where: { $0.id == custom.id && $0.name == "Ocean Tile" }))
        #expect(!store2.patterns.contains(where: { $0.id == builtInID }))

        store2.restoreDefaults()
        #expect(store2.patterns.contains(where: { $0.id == builtInID }))
    }

    @Test func workspaceLayoutMigrationFromV1PreservesArrangementAndWidensDock() throws {
        let defaults = TestDefaults.make("workspace.layout.migration")

        // Construct a legacy v1 layout: old 9 panels (no gradients/patterns), custom order & collapsed flags, old 280 width
        let legacyGroups = [
            DockGroup(id: "color", panels: ["swatches", "color"], selected: "swatches", collapsed: false, weight: 0.85),
            DockGroup(id: "properties", panels: ["adjustments", "properties"], selected: "adjustments", collapsed: true, weight: 1.0),
            DockGroup(id: "layers", panels: ["layers"], selected: "layers", collapsed: false, weight: 1.7),
            DockGroup(id: "history", panels: ["info", "history", "navigator", "histogram"], selected: "info", collapsed: false, weight: 0.9),
        ]
        let legacyStored = WorkspaceLayout.Stored(groups: legacyGroups, hidden: ["histogram"], width: 280)
        defaults.set(try JSONEncoder().encode(legacyStored), forKey: WorkspaceLayout.legacyKeyV1)

        let migrated = WorkspaceLayout(defaults: defaults)
        // Width widened to new 15%-wider default (322)
        #expect(migrated.dockWidth == 322)
        #expect(WorkspaceLayout.minDockWidth == 253)
        #expect(WorkspaceLayout.maxDockWidth == 552)
        #expect(Theme.panelWidth == 322)

        // All panels present, gradients & patterns placed right after swatches
        let allPanels = Set(migrated.groups.flatMap(\.panels))
        #expect(allPanels == Set(PanelKind.allCases.map(\.rawValue)))
        let colorGroup = try #require(migrated.groups.first { $0.id == "color" })
        #expect(colorGroup.panels == ["swatches", "gradients", "patterns", "color"])
        #expect(colorGroup.selected == "swatches")

        // User's other arrangement, collapsed state, and hidden panels survived
        let propsGroup = try #require(migrated.groups.first { $0.id == "properties" })
        #expect(propsGroup.panels == ["adjustments", "properties"])
        #expect(propsGroup.collapsed == true)
        #expect(migrated.hiddenPanels == ["histogram"])

        // Once migrated to v2, narrowing the dock manually persists without re-widening
        migrated.dockWidth = 270
        let reloaded = WorkspaceLayout(defaults: defaults)
        #expect(reloaded.dockWidth == 270)
    }

    @Test func workspaceLayoutMigrationKeepsAlreadyWiderDock() throws {
        let defaults = TestDefaults.make("workspace.layout.wide")
        let legacyStored = WorkspaceLayout.Stored(groups: WorkspaceLayout.defaultGroups, hidden: [], width: 410)
        defaults.set(try JSONEncoder().encode(legacyStored), forKey: WorkspaceLayout.legacyKeyV1)

        let migrated = WorkspaceLayout(defaults: defaults)
        #expect(migrated.dockWidth == 410)
    }

    @Test func adjustmentsShortTitlesCoverEveryLayerSupportedKind() {
        let shown = AdjustmentKind.menuSections.flatMap { $0 }.filter(\.supportsLayer)
        #expect(!shown.isEmpty)
        for kind in shown {
            let caption = kind.shortTitle
            #expect(!caption.isEmpty, "missing caption for \(kind)")
            #expect(!caption.contains("\n"), "caption for \(kind) must be one line")
            #expect(caption.count <= 14, "caption '\(caption)' for \(kind) is too long for a compact tile")
        }
        // Every AdjustmentKind case (including non-layer ones) has a non-empty shortTitle
        for kind in AdjustmentKind.allCases {
            #expect(!kind.shortTitle.isEmpty)
        }
    }

    /// Opt-in visual verification: `CHROMA_DOCK_SNAPSHOTS=<dir> swift test --filter dockVisualSnapshots`.
    @Test func dockVisualSnapshots() throws {
        guard let dir = ProcessInfo.processInfo.environment["CHROMA_DOCK_SNAPSHOTS"] else { return }
        _ = NSApplication.shared
        let outDir = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let app = AppModel()
        app.openWindow = nil
        app.foregroundColor = RGBA(r: 0.18, g: 0.45, b: 0.85)
        app.backgroundColor = RGBA(r: 0.96, g: 0.86, b: 0.32)

        let doc = ProbeDocuments.poster()
        let session = EditorSession(document: doc, name: "Poster", app: app)
        session.showMessage("Ready")

        let layout = WorkspaceLayout.shared
        let savedGroups = layout.groups
        let savedHidden = layout.hiddenPanels
        let savedWidth = layout.dockWidth
        defer {
            layout.groups = savedGroups
            layout.hiddenPanels = savedHidden
            layout.dockWidth = savedWidth
        }

        func capture<V: View>(_ view: V, size: CGSize, name: String) throws {
            let host = NSHostingView(rootView: view.environment(session).environment(app).frame(width: size.width, height: size.height))
            let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: size.width, height: size.height),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.close() }
            for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance)
                let end = Date().addingTimeInterval(0.35)
                while Date() < end { RunLoop.main.run(mode: .default, before: min(end, Date().addingTimeInterval(0.01))) }
                host.layoutSubtreeIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: outDir.appendingPathComponent("\(name)-\(mode).png"))
            }
        }

        // 1. Default dock (322pt): Color + Adjustments + Layers
        layout.reset()
        layout.show(.color)
        layout.show(.adjustments)
        try capture(PanelDock(), size: CGSize(width: 324, height: 960), name: "dock-color-adjustments")

        // 2. Gradients + Adjustments
        layout.show(.gradients)
        layout.show(.adjustments)
        try capture(PanelDock(), size: CGSize(width: 324, height: 960), name: "dock-gradients")

        // 3. Patterns + Adjustments
        layout.show(.patterns)
        layout.show(.adjustments)
        try capture(PanelDock(), size: CGSize(width: 324, height: 960), name: "dock-patterns")

        // 4. Resized wide Color panel (440pt)
        layout.show(.color)
        layout.dockWidth = 440
        try capture(ColorPanel(), size: CGSize(width: 440, height: 220), name: "color-wide-tall")

        // 5. OptionsBar (Brush & Gradient) + StatusBar typography check
        app.activeToolID = .brush
        try capture(VStack(spacing: 0) { OptionsBar(); Divider(); StatusBar() }, size: CGSize(width: 960, height: 62), name: "bars-brush")

        app.activeToolID = .gradient
        app.toolOptions.paint.gradientPreset = .custom
        app.toolOptions.paint.customGradient = GradientEditor.presets[5] // Sunset
        try capture(VStack(spacing: 0) { OptionsBar(); Divider(); StatusBar() }, size: CGSize(width: 960, height: 62), name: "bars-gradient")
    }
}
