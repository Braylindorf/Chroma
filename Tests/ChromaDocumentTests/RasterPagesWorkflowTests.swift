import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import ImageIO
import simd
import Testing
import UniformTypeIdentifiers

@MainActor
@Suite(.serialized) struct RasterPagesWorkflowTests {
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func hostedPickerOpensFirstWithReturnAndCancelsWithEscape(appearance: NSAppearance.Name) throws {
        _ = NSApplication.shared
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try writeTIFF(in: folder, name: "pictures")
        let inventory = try #require(try RasterPages.inspect(url))

        var choices: [RasterPageChoice?] = []
        let state = RasterPagesDialogState { choices.append($0) }
        let panel = HostedPanel(RasterPagesDialog(inventory: inventory, state: state),
                                size: CGSize(width: 480, height: 380), hasKeyboard: true)
        defer { panel.close() }
        panel.window.appearance = NSAppearance(named: appearance)
        for label in ["Open Selected", "Open All as Layers", "Cancel"] {
            let button = try #require(panel.button(label))
            #expect(button.isEnabled && !button.help.isEmpty)
        }
        #expect(panel.elements.contains { $0.label == "Page 1" && $0.value == "24 × 18 pixels" })
        #expect(panel.elements.contains { $0.label == "Page 2" && $0.value == "32 × 12 pixels" })
        panel.key(.return)
        #expect(choices == [.selected(0)])

        let cancel = RasterPagesDialogState { choices.append($0) }
        let cancelPanel = HostedPanel(RasterPagesDialog(inventory: inventory, state: cancel),
                                      size: CGSize(width: 480, height: 380), hasKeyboard: true)
        defer { cancelPanel.close() }
        cancelPanel.key(.escape)
        #expect(choices == [.selected(0), nil])
    }

    @Test(arguments: ["psd", "chroma"])
    func importedPagesNeverSaveOverTheirContainer(ext: String) async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try writeTIFF(in: folder, name: "pictures")
        let renamed = folder.appending(path: "pictures." + ext)
        try FileManager.default.moveItem(at: source, to: renamed)
        let inventory = try #require(try RasterPages.inspect(renamed))
        let app = appModel()
        for choice in [RasterPageChoice.selected(0), .layers] {
            let session = try await app.open(inventory, choice: choice)
            #expect(session.fileURL == renamed)
            #expect(!session.canSaveInPlace)
        }
    }

    @Test func allPagesOpenInAFlatUndoHistoryWithOnlyTheFirstVisible() async throws {
        _ = NSApplication.shared
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try writeTIFF(in: folder, name: "pictures")
        let inventory = try #require(try RasterPages.inspect(url))
        let session = try await appModel().open(inventory, choice: .layers)
        #expect(session.fileURL == url)
        #expect(session.document.size == IntSize(width: 32, height: 18))
        #expect(session.document.layers.map(\.name) == ["Page 2", "Page 1"])
        #expect(session.document.layers.map(\.isVisible) == [false, true])
        #expect(session.document.layers.allSatisfy { $0.locks.isEmpty })
        #expect(session.document.activeLayerID == session.document.layers.last?.id)
        #expect(!session.history.canUndo && !session.history.canRedo)
    }

    /// The first page decides, and the others convert.
    @Test func pagesWithAnotherProfileConvertToTheFirst() async throws {
        _ = NSApplication.shared
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("mixed.tiff")
        let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 2, nil))
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3)), srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let color = CGColor(colorSpace: p3, components: [0.6, 0.3, 0.2, 1])
        for (space, bits) in [(srgb, 8), (p3, 16)] {
            let context = try #require(CGContext(data: nil, width: 6, height: 4, bitsPerComponent: bits, bytesPerRow: 0, space: space,
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                                                    | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0)))
            context.setFillColor(try #require(color))
            context.fill(CGRect(x: 0, y: 0, width: 6, height: 4))
            CGImageDestinationAddImage(writer, try #require(context.makeImage()), nil)
        }
        try #require(CGImageDestinationFinalize(writer))
        let session = try await appModel().open(try #require(try RasterPages.inspect(url)), choice: .layers)
        #expect(session.document.bitDepth == .eight)
        let rasters = session.document.layers.compactMap(\.raster)
        #expect(rasters.map(\.surface.format) == [.rgba8, .rgba8])
        let colors = rasters.map { $0.pixel(atDocument: IntPoint(x: 2, y: 2)) }
        let difference = simd_abs(colors[0] - colors[1]).max()
        #expect(difference < 1.5 / 255, "\(colors)")
        #expect(colors[1].x > 0.61)
    }

    @Test func reopeningAPictureOffersOtherPagesAndTheLayerStack() async throws {
        _ = NSApplication.shared
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try writeTIFF(in: folder, name: "pictures")
        let app = appModel()
        let choices: [RasterPageChoice?] = [.selected(0), nil, .selected(1), .layers]
        var prompts = 0
        for choice in choices {
            DocumentActions.open([url], app: app) { _, reply in
                prompts += 1
                reply(choice)
            }
            try #require(await eventually { !app.isOpeningFile })
        }
        #expect(prompts == choices.count)
        #expect(app.sessions.map(\.document.size) == [
            IntSize(width: 24, height: 18), IntSize(width: 32, height: 12), IntSize(width: 32, height: 18)
        ])
        #expect(app.sessions.last?.document.layers.map(\.name) == ["Page 2", "Page 1"])
    }

    @Test func openingMultipleFilesWaitsForEachDecision() async throws {
        _ = NSApplication.shared
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try writeTIFF(in: folder, name: "first")
        let second = try writeTIFF(in: folder, name: "second")
        let app = appModel()
        var replies: [(RasterPageChoice?) -> Void] = []
        var prompted: [URL] = []
        DocumentActions.open([first, second], app: app) { inventory, reply in
            prompted.append(inventory.url)
            replies.append(reply)
        }
        #expect(await eventually { prompted == [first] })
        #expect(app.sessions.isEmpty)
        let cancelFirst = try #require(replies.first)
        cancelFirst(nil)
        #expect(await eventually { prompted == [first, second] })
        #expect(app.sessions.isEmpty)
        let selectSecond = try #require(replies.last)
        selectSecond(.selected(1))
        #expect(await eventually { app.sessions.count == 1 && !app.isOpeningFile })
        #expect(app.sessions.first?.fileURL == second)
        #expect(app.sessions.first?.document.size == IntSize(width: 32, height: 12))
    }

    @Test func standalonePresentWithoutKeyWindowStaysAliveAndUnblocksQueue() async throws {
        _ = NSApplication.shared
        // Hiding the windows would also hide the questions that tests in other suites wait for.
        try #require(await eventually { NSApp.keyWindow == nil })
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try writeTIFF(in: folder, name: "standalone-first")
        let second = try writeTIFF(in: folder, name: "standalone-second")
        let inventory = try #require(try RasterPages.inspect(first))

        var choices: [RasterPageChoice?] = []
        RasterPagesDialog.present(inventory) { choices.append($0) }
        await Task.yield()
        let panel = try #require(NSApp.windows.first { $0.title == "Open Pages" && $0.isVisible })
        #expect(choices.isEmpty)
        panel.close()
        #expect(choices == [nil])

        let app = appModel()
        DocumentActions.open([first, second], app: app)
        #expect(await eventually { NSApp.windows.contains { $0.title == "Open Pages" && $0.isVisible } })
        let firstPanel = try #require(NSApp.windows.first { $0.title == "Open Pages" && $0.isVisible })
        firstPanel.close()
        #expect(await eventually { NSApp.windows.contains { $0.title == "Open Pages" && $0.isVisible } })
        let secondPanel = try #require(NSApp.windows.first { $0.title == "Open Pages" && $0.isVisible })
        secondPanel.close()
        #expect(await eventually { !app.isOpeningFile })
    }

    private func appModel() -> AppModel {
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("raster-pages")), files: [])
        return app
    }

    private func scratchFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func writeTIFF(in folder: URL, name: String) throws -> URL {
        let url = folder.appendingPathComponent(name + ".tiff")
        let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 2, nil))
        for (width, height, color) in [(24, 18, RGBA.white), (32, 12, RGBA.black)] {
            let pixels = PixelBuffer(width: width, height: height, fill: color)
            let image = try #require(pixels.makeCGImage(colorSpace: ColorProfile.sRGB.cgColorSpace))
            CGImageDestinationAddImage(writer, image, nil)
        }
        try #require(CGImageDestinationFinalize(writer))
        return url
    }
}
