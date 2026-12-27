import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Testing

@MainActor
@Suite struct PixelCommandLockTests {
    enum Command: CaseIterable {
        case clear, deleteKey, cut, layerViaCut

        @MainActor func run(in session: EditorSession, pasteboard: NSPasteboard) {
            switch self {
            case .clear: session.clearSelectedPixels()
            case .deleteKey: #expect(session.deleteSelectedPixelsIfPossible())
            case .cut: session.cut(to: pasteboard)
            case .layerViaCut: session.layerVia(cut: true)
            }
        }

        @MainActor func reason(in session: EditorSession) -> String? {
            switch self {
            case .clear, .deleteKey: session.availability.clearPixels
            case .cut, .layerViaCut: session.availability.cutPixels
            }
        }
    }

    private let size = IntSize(width: 4, height: 4)
    private let point = IntPoint(x: 1, y: 1)
    private let outside = IntPoint(x: 2, y: 1)

    @Test(arguments: [Command.cut, .layerViaCut])
    func cutAfterQuickSelectionSubtractsTheLastPixels(_ command: Command) throws {
        _ = NSApplication.shared
        let size = IntSize(width: 600, height: 480)
        let layer = Layer.pixels("Source", buffer: PixelBuffer(width: size.width, height: size.height, fill: .white),
                                 format: .rgba8)
        var document = Document(size: size, layers: [layer])
        document.setActiveLayer(layer.id)
        document.selection = Selection(rect: IntRect(x: 50, y: 50, width: 10, height: 10), canvas: size)
        let session = makeSession(document)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("Before Cut", forType: .string)
        session.setActiveTool(.quickSelection)
        session.options.selection.quickSelectionSampleAllLayers = false
        let event = ToolEvent(location: CGPoint(x: 55, y: 55), modifiers: .option)
        session.activeTool.mouseDown(event, session)
        session.activeTool.mouseUp(event, session)
        // Stay on the main actor so the worker cannot publish before the command.
        try #require(session.activeTool.hasPendingState && session.availability.cutPixels == nil)
        command.run(in: session, pasteboard: pasteboard)

        #expect(!session.activeTool.hasPendingState && session.document.selection == nil)
        #expect(session.statusMessage == session.availability.needsSelection)
        #expect(session.history.entries.map(\.name) == ["Open", "Quick Selection"])
        #expect(session.document.layers.map(\.id) == [layer.id])
        #expect(session.document.layer(layer.id)?.raster?.surface.storageRevision == layer.raster?.surface.storageRevision)
        #expect(pasteboard.string(forType: .string) == "Before Cut")
        session.undo()
        #expect(session.document.selection?.revision == document.selection?.revision)
        session.redo()
        #expect(session.document.selection == nil)
    }

    @Test func aCutThatCannotCopyLeavesTheLayerAndUndoAlone() throws {
        _ = NSApplication.shared
        let layer = Layer.pixels("Source", buffer: PixelBuffer(width: 4, height: 4, fill: .white), format: .rgba8)
        var document = Document(size: size, layers: [layer])
        document.selection = Selection(size: size) // An empty copy area makes PixelOps.copy fail.
        let session = makeSession(document)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Previous", forType: .string)
        try #require(session.availability.cutPixels == nil)
        let entry = session.history.current.id
        session.cut(to: board)
        #expect(session.history.current.id == entry)
        #expect(session.document.layer(layer.id)?.raster?.surface.storageRevision == layer.raster?.surface.storageRevision)
        #expect(board.string(forType: .string) == "Previous")
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f], Command.allCases)
    func rgb(format: PixelFormat, command: Command) throws {
        _ = NSApplication.shared
        for locks: LayerLocks in [[], .transparency, .pixels] {
            var document = Document(size: size, pixelFormat: format)
            var layer = Layer.pixels("Source", buffer: PixelBuffer(width: size.width, height: size.height, fill: .white), format: format)
            layer.locks = locks
            document.insert(layer, above: document.activeLayerID)
            document.setActiveLayer(layer.id)
            document.selection = Selection(rect: IntRect(origin: point, size: .init(width: 1, height: 1)), canvas: size)
            let session = makeSession(document)
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            pasteboard.setString("Before Cut", forType: .string)

            #expect((command.reason(in: session) == nil) == locks.isEmpty, "Locks: \(locks)")
            command.run(in: session, pasteboard: pasteboard)
            let raster = try #require(session.document.layer(layer.id)?.raster)
            #expect(raster.pixel(atDocument: point).w == (locks.isEmpty ? 0 : 1), "Locks: \(locks)")
            #expect(raster.pixel(atDocument: outside).w == 1)
            #expect(session.history.entries.count == (locks.isEmpty ? 2 : 1))
            #expect((session.statusMessage == nil) == locks.isEmpty)
            #expect(session.document.layers.count == (command == .layerViaCut && locks.isEmpty ? 3 : 2))
            if command == .cut, locks.isEmpty {
                #expect(pasteboard.data(forType: .png) != nil)
                #expect(session.history.current.name == "Cut")
                session.undo()
                #expect(session.document.layer(layer.id)?.raster?.pixel(atDocument: point).w == 1)
            } else {
                #expect(pasteboard.string(forType: .string) == "Before Cut")
            }
        }
    }

    @Test(arguments: [CMYKFormat.cmyk8, .cmyk16], Command.allCases)
    func nativeCMYK(format: CMYKFormat, command: Command) async throws {
        _ = NSApplication.shared
        for locks: LayerLocks in [[], .position, .transparency, .pixels] {
            var document = Document(size: size, inkFormat: format, profile: try .generic())
            let layer = try #require(document.activeLayerID)
            document.updateLayer(layer) {
                $0.locks = locks
                $0.withInks { $0.fill(documentBounds, with: .black(format)) }
            }
            document.selection = Selection(rect: IntRect(origin: point, size: .init(width: 1, height: 1)), canvas: size)
            let session = makeSession(document)
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            pasteboard.setString("Before Cut", forType: .string)

            let canErase = locks.isEmpty || locks == .position
            #expect((command.reason(in: session) == nil) == canErase, "Locks: \(locks)")
            command.run(in: session, pasteboard: pasteboard)
            if command == .cut || command == .layerViaCut {
                try #require(await eventually { !session.isConvertingMode })
            }
            let raster = try #require(session.document.layer(layer)?.inkRaster)
            #expect(raster.sample(at: point).alpha == (canErase ? 0 : format.maximum))
            #expect(raster.sample(at: outside) == .black(format))
            #expect(session.history.entries.count == (canErase ? 2 : 1))
            #expect((session.statusMessage == nil) == canErase)
            #expect(session.document.layers.count == (command == .layerViaCut && canErase ? 2 : 1))
            if command == .cut, canErase {
                #expect(pasteboard.types?.contains(EditorSession.inkClipboardType) == true)
                #expect(pasteboard.types?.contains(.png) == true)
            } else {
                #expect(pasteboard.string(forType: .string) == "Before Cut")
            }
        }
    }

    private var documentBounds: IntRect { IntRect(size: size) }

    private func makeSession(_ document: Document) -> EditorSession {
        let defaults = TestDefaults.make("pixel-command-locks")
        let app = AppModel(swatchDefaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        return EditorSession(document: document, name: "Pixel Command Locks", app: app, viewDefaults: defaults)
    }
}
