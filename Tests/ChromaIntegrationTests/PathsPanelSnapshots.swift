import AppKit
import ChromaCore
@testable import ChromaUI
import Foundation
import SwiftUI
import Testing

/// The Paths panel (saved paths, the italic Work Path and vector mask, an active row, the empty state), the dock with its tab
/// beside Layers, and the four path dialogs, in light and dark. Opt-in:
/// `CHROMA_PANEL_SNAPSHOTS=<dir> swift test --filter PathsPanelSnapshots`.
@MainActor
@Suite(.serialized) struct PathsPanelSnapshots {
    private func session(withPaths: Bool) -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        let s = app.createDocument(NewDocumentSpec(size: IntSize(width: 600, height: 400), background: .white))
        guard withPaths else { return s }
        func shape(_ name: String, _ points: [CGPoint], smooth: Bool = false) -> VectorPath {
            let anchors = points.enumerated().map { i, p in
                smooth ? PathAnchor(p, in: CGPoint(x: p.x - 60, y: p.y + (i.isMultiple(of: 2) ? 40 : -40)),
                                    out: CGPoint(x: p.x + 60, y: p.y + (i.isMultiple(of: 2) ? -40 : 40)), kind: .smooth)
                    : PathAnchor(p)
            }
            return VectorPath(name: name, subpaths: [Subpath(anchors: anchors, isClosed: true)])
        }
        let logo = shape("Logo outline", [CGPoint(x: 300, y: 40), CGPoint(x: 520, y: 200), CGPoint(x: 300, y: 360), CGPoint(x: 80, y: 200)])
        let blob = shape("Path 1", [CGPoint(x: 150, y: 120), CGPoint(x: 420, y: 100), CGPoint(x: 460, y: 300), CGPoint(x: 180, y: 320)], smooth: true)
        var work = shape("Work Path", [CGPoint(x: 60, y: 60), CGPoint(x: 260, y: 60), CGPoint(x: 260, y: 180)])
        work.subpaths.append(Subpath(anchors: [PathAnchor(CGPoint(x: 360, y: 260)), PathAnchor(CGPoint(x: 560, y: 360))]))
        s.perform("Pen") { d in
            d.paths = [logo, blob]
            d.workPath = work
            d.activePathID = blob.id
            if let layer = d.activeLayerID { d.updateLayer(layer) { $0.vectorMask = VectorMask(path: logo) } }
        }
        return s
    }

    private func capture<V: View>(_ view: V, _ s: EditorSession, size: CGSize, dir: String, name: String) throws {
        let host = NSHostingView(rootView: view.environment(s).environment(s.app).frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: size.width, height: size.height), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            let end = Date().addingTimeInterval(0.6)
            while Date() < end { RunLoop.main.run(mode: .default, before: min(end, Date().addingTimeInterval(0.01))) }
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("paths-\(name)-\(mode).png"))
        }
    }

    @Test func panelDockAndDialogs() throws {
        guard let dir = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS"] else { return }
        _ = NSApplication.shared
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let s = session(withPaths: true)
        try capture(PathsPanel(), s, size: CGSize(width: 322, height: 260), dir: dir, name: "panel")
        let masked = session(withPaths: true)
        masked.selectPath(masked.pathRows.rows.last?.id)
        try capture(PathsPanel(), masked, size: CGSize(width: 322, height: 260), dir: dir, name: "vector-mask")
        try capture(PathsPanel(), session(withPaths: false), size: CGSize(width: 322, height: 160), dir: dir, name: "empty")

        let layout = WorkspaceLayout.shared
        let saved = (layout.groups, layout.hiddenPanels, layout.dockWidth)
        defer { layout.groups = saved.0; layout.hiddenPanels = saved.1; layout.dockWidth = saved.2 }
        layout.reset()
        layout.show(.paths)
        try capture(PanelDock(), s, size: CGSize(width: 324, height: 900), dir: dir, name: "dock")

        s.setSelection(Selection(rect: IntRect(x: 10, y: 10, width: 100, height: 80), canvas: s.document.size), name: "Marquee")
        for kind in [PathDialogKind.makeSelection, .makeWorkPath, .fill, .stroke] {
            try capture(DialogHost(request: .path(kind)), s, size: CGSize(width: 380, height: 340), dir: dir, name: "dialog-\(kind.rawValue)")
        }
    }
}
