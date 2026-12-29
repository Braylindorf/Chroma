import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import SwiftUI
import Testing

/// Renders the default dock (with History expanded) for the complex probe poster after a few edits, in light
/// and dark, to PNGs for a visual before/after check. Opt-in: `CHROMA_PANEL_SNAPSHOTS=<dir> swift test --filter PanelSnapshots`.
@MainActor
@Suite struct PanelSnapshots {
    @Test func dockLightAndDark() throws {
        guard let dir = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS"] else { return }
        let label = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS_LABEL"] ?? "dock"
        _ = NSApplication.shared
        let layout = WorkspaceLayout.shared
        let history = layout.groups.first { $0.panels.contains(PanelKind.history.rawValue) }
        if let h = history, h.collapsed { layout.toggleCollapsed(h.id) }
        defer { if let h = history, h.collapsed, !(layout.groups.first { $0.id == h.id }?.collapsed ?? true) { layout.toggleCollapsed(h.id) } }

        let doc = ProbeDocuments.poster()
        let app = AppModel()
        let session = EditorSession(document: doc, name: "Snapshots", app: app)
        let pixels = doc.allLayers.filter { $0.kind == .pixels }.map(\.id)
        try #require(pixels.count > 4)
        session.selectLayer(pixels[2])
        session.document.updateLayer(pixels[2]) { l in
            l.withPixels { r in
                var px = PixelBuffer(width: 400, height: 300)
                px.fill(RGBA(r: 0.9, g: 0.2, b: 0.3))
                r.write(px, atDocument: IntPoint(x: 900, y: 900))
            }
        }
        session.commit("Brush")
        session.setVisibility(pixels[3], false)
        session.setOpacity(pixels[2], 0.6, commit: true)

        let host = NSHostingView(rootView: PanelDock().environment(session).environment(app).frame(width: 300, height: 1100))
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 300, height: 1100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            drain(2.5)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(label)-\(name).png")
            try rep.representation(using: .png, properties: [:])?.write(to: url)
        }
    }

    private func drain(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: min(end, Date().addingTimeInterval(0.01))) }
    }
}

/// The Properties panel alone in each kind of state (document, group, pixel layer with its mask as the paint
/// target, adjustment, text, shape), light and dark. Opt-in:
/// `CHROMA_PANEL_SNAPSHOTS=<dir> swift test --filter PropertiesSnapshots`.
@MainActor
@Suite struct PropertiesSnapshots {
    @Test func propertiesStates() throws {
        guard let dir = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS"] else { return }
        let label = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS_LABEL"] ?? "props"
        _ = NSApplication.shared
        let doc = ProbeDocuments.poster()
        let app = AppModel()
        let session = EditorSession(document: doc, name: "Snapshots", app: app)
        let host = NSHostingView(rootView: PropertiesPanel().environment(session).environment(app).frame(width: 300, height: 960))
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 300, height: 960), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        let all = doc.allLayers
        let pixel = try #require(all.first { $0.kind == .pixels && $0.name.hasPrefix("Paint 2") }?.id)
        let group = try #require(all.first { $0.isGroup }?.id)
        let curves = try #require(all.first { if case .adjustment(.curves) = $0.content { true } else { false } }?.id)
        let levels = try #require(all.first { if case .adjustment(.levels) = $0.content { true } else { false } }?.id)
        let text = try #require(all.first { $0.kind == .text }?.id)
        let shape = try #require(all.first { $0.kind == .shape }?.id)
        session.addMask(pixel, .revealAll)
        let states: [(String, () -> Void)] = [
            ("document", { session.modifyWithoutHistory { $0.activeLayerID = nil; $0.selectedLayerIDs = [] } }),
            ("group", { session.selectLayer(group) }),
            ("pixel-mask", { session.selectLayer(pixel); session.paintTarget = .mask }),
            ("levels", { session.selectLayer(levels) }),
            ("curves", { session.selectLayer(curves) }),
            ("curves-clipped", { session.toggleClippingMask(curves) }),
            ("text", { session.selectLayer(text) }),
            ("shape", { session.selectLayer(shape) }),
            ("shape-locked", { session.setLocks(shape, .position) }),
        ]
        for (name, setUp) in states {
            setUp()
            for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance)
                drain(1.5)
                host.layoutSubtreeIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(label)-\(name)-\(mode).png"))
            }
        }
    }

    private func drain(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: min(end, Date().addingTimeInterval(0.01))) }
    }
}

/// Layer Style on Blending Options at its own size, for a pixel layer, an adjustment and an effect page, light and dark.
/// Opt-in: `CHROMA_PANEL_SNAPSHOTS=<dir> swift test --filter LayerStyleSnapshots`.
@MainActor
@Suite struct LayerStyleSnapshots {
    @Test func blendingOptions() throws {
        guard let dir = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS"] else { return }
        let size = IntSize(width: 64, height: 64), adjustment = Layer(name: "Invert", content: .adjustment(.invert))
        var masked = Layer.pixels("Masked", buffer: PixelBuffer(width: 64, height: 64, fill: .black))
        masked.mask = LayerMask(size: size)
        let defaults = TestDefaults.make("layer-style-snapshots"), app = AppModel(swatchDefaults: defaults)
        let session = EditorSession(document: Document(size: size, layers: [masked, adjustment]), name: "Snapshots", app: app, viewDefaults: defaults)
        for (name, id, page) in [("masked", masked.id, LayerStylePage.blending), ("adjustment", adjustment.id, .blending), ("effect", masked.id, .effect(.dropShadow))] {
            for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                session.openLayerStyle(id, page: page)
                let panel = HostedPanel(LayerStyleDialog(session: session, layerID: id).environment(session).environment(app).fixedSize(),
                                        size: CGSize(width: 760, height: 640))
                defer { panel.close(); session.activeDialog = nil }
                panel.window.appearance = NSAppearance(named: appearance)
                for _ in 0..<20 { panel.settle() }
                let rep = try #require(panel.host.bitmapImageRepForCachingDisplay(in: panel.host.bounds))
                panel.host.cacheDisplay(in: panel.host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("layer-style-\(name)-\(mode).png"))
            }
        }
    }
}

/// The canvas overlay's guides (solid and dotted) over the document grid, as the canvas layers them. Opt-in:
/// `CHROMA_PANEL_SNAPSHOTS=<dir> swift test --filter OverlaySnapshots`.
@MainActor
@Suite struct OverlaySnapshots {
    @Test func guidesAndGrid() throws {
        guard let dir = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS"] else { return }
        _ = NSApplication.shared
        let size = CGSize(width: 480, height: 320)
        for style in GuideLineStyle.allCases {
            let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: size.width, height: size.height), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSView(frame: CGRect(origin: .zero, size: size))
            window.contentView = host
            window.orderFrontRegardless()
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.white.cgColor
            let grid = GridOverlayView(frame: host.bounds)
            let overlay = CanvasOverlayView(frame: host.bounds)
            host.addSubview(grid)
            host.addSubview(overlay)
            let t = CGAffineTransform(translationX: 40, y: 20)
            grid.update(.init(transform: t, documentSize: IntSize(width: 400, height: 280), viewSize: size, zoom: 1,
                              resolution: 72, settings: GridSettings()))
            var c = CanvasOverlayView.Content()
            c.transform = t
            c.documentSize = IntSize(width: 400, height: 280)
            c.guides = [Guide(orientation: .vertical, position: 150), Guide(orientation: .horizontal, position: 90)]
            overlay.guideAppearance = GuideAppearance(style: style)
            overlay.setContent(c, force: true)
            let end = Date().addingTimeInterval(0.5)
            while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            overlay.displayIfNeeded()
            host.layer?.layoutIfNeeded()
            let scale: CGFloat = 2
            let ctx = try #require(CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.scaleBy(x: scale, y: scale)
            host.layer?.render(in: ctx)
            let image = try #require(ctx.makeImage())
            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("overlay-guides-\(style.rawValue).png"))
        }
    }

    @Test func gridGuidesSettings() throws {
        guard let dir = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS"] else { return }
        _ = NSApplication.shared
        let prefs = CanvasPreferences(defaults: TestDefaults.make("snapPrefs"))
        let host = NSHostingView(rootView: GridGuidesPreferencesView(prefs: prefs))
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 440, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            let end = Date().addingTimeInterval(1)
            while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("grid-guides-settings-\(mode).png"))
        }
    }
}
