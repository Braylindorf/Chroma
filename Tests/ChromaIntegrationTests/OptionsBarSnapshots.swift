import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import SwiftUI
import Testing

/// The options bars for Move (idle and transforming), Artboard, the marquees, Lasso, Selection Brush, Line, the pens drawing paths and shapes and the Eraser's modes, and the Select and Mask dialog,
/// in light and dark. Dialog previews computed in `.task` don't run in this offscreen host; check those in the app. Opt-in: `CHROMA_PANEL_SNAPSHOTS=<dir> swift test --filter OptionsBarSnapshots`.
@MainActor
@Suite(.serialized) struct OptionsBarSnapshots {
    private func capture<V: View>(_ view: V, _ s: EditorSession, size: CGSize, dir: String, name: String, settle: Double = 0.8) throws {
        let host = NSHostingView(rootView: view.environment(s).environment(s.app).frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: size.width, height: size.height), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            let end = Date().addingTimeInterval(settle)
            while Date() < end { RunLoop.main.run(mode: .default, before: min(end, Date().addingTimeInterval(0.01))) }
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("options-\(name)-\(mode).png"))
        }
    }

    @Test func toolBarsAndSelectAndMask() throws {
        guard let dir = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS"] else { return }
        _ = NSApplication.shared
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let app = AppModel()
        app.openWindow = nil
        let s = app.createDocument(NewDocumentSpec(size: IntSize(width: 600, height: 400), background: .white))
        s.perform("Layers") { d in
            let a = Layer.pixels("A", buffer: PixelBuffer(width: 80, height: 60, fill: .black), at: IntPoint(x: 40, y: 40), format: d.pixelFormat)
            let b = Layer.pixels("B", buffer: PixelBuffer(width: 50, height: 90, fill: .black), at: IntPoint(x: 300, y: 200), format: d.pixelFormat)
            d.insert(a, above: d.activeLayerID)
            d.insert(b, above: a.id)
            d.setActiveLayer(b.id)
        }
        let bar = CGSize(width: 1400, height: OptionMetrics.barHeight)
        for tool in [ToolID.move, .artboard, .rectangularMarquee, .ellipticalMarquee, .lasso, .selectionBrush] {
            app.activeToolID = tool
            try capture(OptionsBar(), s, size: bar, dir: dir, name: tool.rawValue)
        }
        for stroke in [false, true] {
            app.activeToolID = .line
            app.toolOptions.vector.strokeEnabled = stroke
            try capture(OptionsBar(), s, size: bar, dir: dir, name: stroke ? "line-stroke" : "line")
        }
        app.toolOptions.vector.strokeEnabled = false
        for tool in [ToolID.pen, .freeformPen, .curvaturePen] {
            let paths = app.toolOptions.vector
            app.activeToolID = tool
            try capture(OptionsBar(), s, size: bar, dir: dir, name: tool.rawValue)
            app.toolOptions.vector = try paths.drawingPenShapes()
            try capture(OptionsBar(), s, size: bar, dir: dir, name: "\(tool.rawValue)-shape")
            app.toolOptions.vector = paths
        }
        for mode in EraserMode.allCases {
            app.activeToolID = .eraser
            app.toolOptions.paint.eraserMode = mode
            try capture(OptionsBar(), s, size: bar, dir: dir, name: "eraser-\(mode.rawValue)")
        }
        let popover = CGSize(width: 330, height: 300)
        for (name, tool, mode) in [("brush", ToolID.brush, EraserMode.brush), ("pencil", .pencil, .brush), ("block", .eraser, .block)] {
            app.activeToolID = tool
            app.toolOptions.paint.eraserMode = mode
            app.toolOptions.paint.pencil.diameter = 13
            let tip = try #require(EditorSession.brushKeyPath(for: tool))
            s.options[keyPath: tip].angle = -35
            s.options[keyPath: tip].roundness = 0.45
            s.options[keyPath: tip].spacing = name == "brush" ? 0.6 : 0.15
            s.options[keyPath: tip].hardness = 0.5
            try capture(OptionsBar(), s, size: bar, dir: dir, name: "tip-bar-\(name)")
            try capture(BrushTipOptions(kp: tip, showsHardness: tool == .brush).background(Theme.surface), s, size: popover, dir: dir,
                        name: "tip-\(name)")
        }
        app.activeToolID = .move
        SelectionTools.beginFreeTransform(s)
        try capture(OptionsBar(), s, size: bar, dir: dir, name: "move-transforming")
        s.endPendingToolEdits()

        s.setSelection(Selection(rect: IntRect(x: 100, y: 80, width: 300, height: 200), canvas: s.document.size), name: "Marquee")
        try capture(DialogHost(request: .selectAndMask), s, size: CGSize(width: 1012, height: 720), dir: dir, name: "select-and-mask")
    }
}
