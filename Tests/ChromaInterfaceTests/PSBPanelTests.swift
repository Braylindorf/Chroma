import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import SwiftUI
import Testing

@MainActor @Suite(.serialized) struct PSBPanelTests {
    @Test func layeredFormatsAndWarnings() throws {
        _ = NSApplication.shared
        #expect(SaveFormat.allCases.map(\.title) == ["Chroma Document", "PSD Document", "PSB Document"])
        let formats = ExportFormat.allCases
        let index = try #require(formats.firstIndex(of: .psd))
        #expect(formats.dropFirst(index + 1).first == .psb)
        #expect(ExportFormat.psb.panelType == SaveFormat.psb.type)
        #expect(ExportFormat.psb.isLayered)
        let url = URL(filePath: "/tmp/Poster.psd")
        let save = PSBRetry.warning(url: url, limit: .bytes, exporting: false)
        let export = PSBRetry.warning(url: url, limit: .dimensions, exporting: true)
        #expect(save.buttons.map(\.title) == ["Save as PSB…", "Cancel"])
        #expect(export.buttons.map(\.title) == ["Export as PSB…", "Cancel"])
        let psb = url.deletingPathExtension().appendingPathExtension("psb")
        let warning = PSDSaveWarning.warning(url: psb, losses: [.layerCount, .groupDepth])
        #expect(warning.informativeText.contains("8,000") && warning.informativeText.contains("10"))
        #expect(!warning.informativeText.contains("keeps them all"))
        #expect(warning.buttons.map(\.title) == ["Save as Chroma Document…", "Save PSB Anyway", "Cancel"])
        guard let directory = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS"] else { return }
        let app = AppModel(swatchDefaults: TestDefaults.make(#function))
        let session = EditorSession(document: Document(size: .init(width: 800, height: 600)), name: "Poster", app: app)
        let picker = FormatPicker(panel: NSSavePanel(), selected: .psb)
        let psdWarning = PSDSaveWarning.warning(url: url, losses: [.layerCount, .groupDepth])
        for dark in [false, true] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            func capture(_ view: NSView, _ label: String) throws {
                let name = label + (dark ? "-dark.png" : "-light.png")
                view.appearance = appearance
                view.layoutSubtreeIfNeeded()
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                // AppKit leaves the window background transparent in cached views.
                let context = try #require(NSGraphicsContext(bitmapImageRep: image))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                view.effectiveAppearance.performAsCurrentDrawingAppearance {
                    NSColor.windowBackgroundColor.setFill()
                    NSRect(origin: .zero, size: image.size).fill(using: .destinationOver)
                }
                NSGraphicsContext.restoreGraphicsState()
                let data = try #require(image.representation(using: .png, properties: [:]))
                try data.write(to: URL(filePath: directory).appending(path: name))
            }
            func host(_ view: NSView, _ label: String) throws {
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.appearance = appearance
                window.contentView = view
                try capture(view, label)
            }
            try host(picker.view, "save-picker")
            for size in [DynamicTypeSize.large, .accessibility5] {
                let view = ExportDialog(initialFormat: .psb).environment(session)
                    .environment(\.colorScheme, dark ? .dark : .light).environment(\.dynamicTypeSize, size)
                try host(NSHostingView(rootView: view), size == .large ? "export" : "export-largest")
            }
            for (alert, label) in [(save, "save-limit"), (export, "export-limit"),
                                   (warning, "psb-warning"), (psdWarning, "psd-warning")] {
                alert.window.appearance = appearance
                alert.layout()
                try capture(try #require(alert.window.contentView), label)
            }
        }
    }
}
