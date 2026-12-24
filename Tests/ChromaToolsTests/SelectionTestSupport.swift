import ChromaCore
import ChromaTools
import CoreGraphics

@MainActor
final class SelectionTestContext: ToolContext {
    var document: Document
    private(set) var committedDocument: Document
    var foregroundColor = RGBA.black
    var backgroundColor = RGBA.white
    var options = ToolOptions()
    var viewport: Viewport
    var viewSize: CGSize
    var paintTarget: PaintTarget = .pixels
    var compositeOverride: PixelBuffer?
    /// Runs where the tool draws the composite, before it gets the image.
    var onCompositeRead: (@Sendable () -> Void)?
    private var tools: [ToolID: any Tool] = [:]
    private(set) var activeID: ToolID = .move
    private(set) var commits: [String] = []
    private(set) var messages: [String] = []

    init(_ document: Document) {
        self.document = document
        committedDocument = document
        viewport = Viewport(center: CGPoint(x: Double(document.size.width) / 2, y: Double(document.size.height) / 2))
        viewSize = document.size.cgSize
    }

    func commit(_ actionName: String) {
        commits.append(actionName)
        committedDocument = document
    }

    func revert() { document = committedDocument }
    /// Every `invalidate` rect (nil = the whole document), for checking tools don't redraw everything per event.
    private(set) var invalidations: [IntRect?] = []
    func invalidate(_ documentRect: IntRect?) { invalidations.append(documentRect) }
    func invalidateOverlay() {}
    func compositeImage() -> PixelBuffer { compositeOverride ?? PixelBuffer(size: document.size) }
    func paintCompositeSource() -> @Sendable () -> PixelBuffer {
        let image = compositeImage(), onRead = onCompositeRead
        return {
            onRead?()
            return image
        }
    }
    func beginTextEditing(layerID: LayerID) {}
    func showMessage(_ text: String) { messages.append(text) }

    func selectTool(_ id: ToolID) {
        guard activeID != id else { return }
        tool(for: activeID).deactivate(self)
        activeID = id
        tool(for: id).activate(self)
    }

    func tool(for id: ToolID) -> any Tool {
        if let tool = tools[id] { return tool }
        let tool = ToolFactory.make(id)
        tools[id] = tool
        return tool
    }

    func modifyWithoutHistory(_ body: (inout Document) -> Void) {
        body(&document)
        committedDocument = document
    }
}

func pointer(_ x: Double, _ y: Double, _ modifiers: ToolModifiers = [], clicks: Int = 1) -> ToolEvent {
    let point = CGPoint(x: x, y: y)
    return ToolEvent(location: point, viewLocation: point, modifiers: modifiers, clickCount: clicks)
}

let selectionRed = RGBA(r: 1, g: 0, b: 0)
let selectionBlue = RGBA(r: 0, g: 0, b: 1)
