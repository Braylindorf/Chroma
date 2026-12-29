import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import SwiftUI
import Testing

@MainActor @Suite(.serialized) struct PSBPanelTests {
    @Test(arguments: [29_999, 30_000, 30_001], [false, true])
    func showsRequiredContainerBeforeSaving(length: Int, tall: Bool) throws {
        _ = NSApplication.shared
        let size = IntSize(width: tall ? 2 : length, height: tall ? length : 2)
        let document = Document(size: size, background: nil)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Poster.psd.psd"
        panel.message = "Save a copy."
        let picker = FormatPicker(panel: panel, selected: .psd, document: document)
        let popup = try #require(picker.view.subviews.compactMap { $0 as? NSPopUpButton }.first)
        let expected: SaveFormat = length > 30_000 ? .psb : .psd
        #expect(picker.selected == expected)
        #expect(panel.allowedContentTypes == [expected.type])
        #expect(panel.nameFieldStringValue == "Poster.psd." + expected.rawValue)
        #expect(popup.item(withTitle: SaveFormat.psd.title)?.isEnabled == (expected == .psd))
        #expect(popup.item(withTitle: SaveFormat.chroma.title)?.isEnabled == true)
        #expect(panel.message.contains("Save a copy."))
        #expect(panel.message.contains("30,000") == (expected == .psb))
        popup.selectItem(withTitle: SaveFormat.chroma.title)
        #expect(popup.sendAction(popup.action, to: popup.target))
        #expect(picker.selected == .chroma)
        #expect(panel.nameFieldStringValue == "Poster.psd.chroma")
        #expect(panel.allowedContentTypes == [SaveFormat.chroma.type])
    }

    @Test(arguments: [125, 126], [SaveFormat.chroma, .psd, .psb])
    func saveAsOffersOnlyWritableGroupDepths(depth: Int, initial: SaveFormat) throws {
        _ = NSApplication.shared
        var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 2, height: 2, fill: .white))
        for _ in 0..<depth { layer = .group("Group", children: [layer]) }
        let document = Document(size: .init(width: 2, height: 2), layers: [layer])
        let panel = NSSavePanel()
        panel.message = "Save a copy."
        panel.allowedContentTypes = [initial.type]
        let picker = FormatPicker(panel: panel, selected: initial, document: document)
        let popup = try #require(picker.view.subviews.compactMap { $0 as? NSPopUpButton }.first)
        let expected = initial == .chroma && depth > 125 ? SaveFormat.psb : initial
        #expect(picker.selected == expected)
        #expect(popup.titleOfSelectedItem == expected.title)
        #expect(panel.allowedContentTypes == [expected.type])
        #expect(popup.item(withTitle: SaveFormat.chroma.title)?.isEnabled == (depth <= 125))
        #expect(panel.message.contains("Save a copy."))
        #expect(panel.message.contains("125 nested groups") == (depth > 125))
    }

    @Test(arguments: [125, 126], [false, true])
    func nativeAlternativeDependsOnDepth(depth: Int, exporting: Bool) {
        _ = NSApplication.shared
        var layer = Layer.pixels("Leaf")
        for _ in 0..<depth { layer = .group("Group", children: [layer]) }
        let doc = Document(size: .init(width: 2, height: 2), layers: [layer])
        let app = AppModel(swatchDefaults: TestDefaults.make(#function))
        let session = EditorSession(document: doc, name: "Poster", app: app)
        for ext in ["psd", "psb"] {
            let url = URL(filePath: "/tmp/Poster." + ext)
            var asked = false
            PSDSaveWarning.approve(session, url: url, document: doc, exporting: exporting, confirm: { _, question, losses, decide in
                asked = true
                let alert = question.warning(losses: losses)
                let action = (exporting ? "Export " : "Save ") + ext.uppercased() + " Anyway"
                let native = depth == 125
                let expected = (native ? ["Save as Chroma Document…"] : []) + [action, "Cancel"]
                #expect(alert.buttons.map(\.title) == expected)
                #expect(alert.informativeText.contains("A Chroma document keeps them all.") == native)
                #expect(question.choice(for: .alertFirstButtonReturn) == (native ? .saveChroma : .savePSD))
                #expect(question.choice(for: .alertSecondButtonReturn) == (native ? .savePSD : .cancel))
                #expect(question.choice(for: .alertThirdButtonReturn) == .cancel)
                decide(.cancel)
            }) { _, _ in }
            #expect(asked)
        }
    }

    @Test func bitmapMergeWarningAlsoChecksNativeDepth() {
        _ = NSApplication.shared
        var layer = Layer.pixels("Paint")
        for _ in 0..<126 { layer = .group("Group", children: [layer]) }
        var doc = Document(size: .init(width: 2, height: 2), layers: [layer])
        doc.colorMode = .bitmap
        doc.bitDepth = .one
        let app = AppModel(swatchDefaults: TestDefaults.make(#function))
        let session = EditorSession(document: doc, name: "Bitmap", app: app)
        var asked = false
        PSDSaveWarning.approve(session, url: URL(filePath: "/tmp/Bitmap.psd"), document: doc, confirm: { _, question, losses, decide in
            asked = true
            #expect(losses == [.layers])
            #expect(!question.canSaveNative)
            decide(.cancel)
        }) { _, _ in }
        #expect(asked)
    }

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
        let warning = PSDSaveWarning(url: psb, exporting: false, canSaveNative: true).warning(losses: [.layerCount, .groupDepth])
        #expect(warning.informativeText.contains("8,000") && warning.informativeText.contains("10"))
        #expect(warning.informativeText.contains("keeps them all"))
        #expect(warning.buttons.map(\.title) == ["Save as Chroma Document…", "Save PSB Anyway", "Cancel"])
        guard let directory = ProcessInfo.processInfo.environment["CHROMA_PANEL_SNAPSHOTS"] else { return }
        let app = AppModel(swatchDefaults: TestDefaults.make(#function))
        let session = EditorSession(document: Document(size: .init(width: 800, height: 600)), name: "Poster", app: app)
        let picker = FormatPicker(panel: NSSavePanel(), selected: .psb, document: session.document)
        let psdWarning = PSDSaveWarning(url: url, exporting: false, canSaveNative: true).warning(losses: [.layerCount, .groupDepth])
        let exportPSD = PSDSaveWarning(url: url, exporting: true, canSaveNative: true).warning(losses: [.groupDepth])
        let exportPSB = PSDSaveWarning(url: psb, exporting: true, canSaveNative: false).warning(losses: [.groupDepth])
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
                                   (warning, "psb-warning"), (psdWarning, "psd-warning"),
                                   (exportPSD, "export-psd-warning"), (exportPSB, "export-psb-warning")] {
                alert.window.appearance = appearance
                alert.layout()
                try capture(try #require(alert.window.contentView), label)
            }
        }
    }
}
