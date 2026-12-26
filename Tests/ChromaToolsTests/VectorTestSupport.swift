import ChromaCore
@testable import ChromaTools
import CoreGraphics

/// Minimal `ToolContext` for Text/Shape tool tests.
@MainActor
final class VectorMockContext: ToolContext, TextEditingState {
    var document: Document
    private(set) var committedDocument: Document
    var foregroundColor: RGBA = RGBA(r: 1, g: 0, b: 0)
    var backgroundColor: RGBA = .white
    var options = ToolOptions()
    var viewport = Viewport(zoom: 1, center: CGPoint(x: 100, y: 100))
    var viewSize = CGSize(width: 400, height: 300)
    var paintTarget: PaintTarget = .pixels

    var commits: [String] = []
    var messages: [String] = []
    var textEditingLayerID: LayerID?
    var invalidations = 0
    var supportsDeferredBrushCommit = false
    var onRevisionRead: (() -> Void)?
    var structureRevision: Int { onRevisionRead?(); return 0 }

    init(size: IntSize = IntSize(width: 200, height: 200)) {
        document = Document(size: size)
        committedDocument = document
    }

    func commit(_ actionName: String) { commits.append(actionName); committedDocument = document }
    func revert() { document = committedDocument }
    func invalidate(_ documentRect: IntRect?) { invalidations += 1 }
    func invalidateOverlay() {}
    func compositeImage() -> PixelBuffer { PixelBuffer(size: document.size) }
    func beginTextEditing(layerID: LayerID) { textEditingLayerID = layerID }
    /// `commit` flags of every `endTextEditing` call.
    var endedEditing: [Bool] = []
    func endTextEditing(commit: Bool) {
        guard textEditingLayerID != nil else { return }
        endedEditing.append(commit)
        textEditingLayerID = nil
    }
    func showMessage(_ text: String) { messages.append(text) }
    func selectTool(_ id: ToolID) {}
}

/// Pixel helpers over a rendered raster in document coordinates.
extension RasterContent {
    /// Sum of alpha over the content (≈ covered area in px²).
    func alphaSum() -> Double {
        guard let b = contentBounds() else { return 0 }
        let buf = read(documentRect: b)
        var s = 0.0
        for i in stride(from: 3, to: buf.data.count, by: 4) { s += Double(buf.data[i]) }
        return s
    }

    /// Bounds of pixels with alpha > `threshold`, in document coordinates.
    func opaqueBounds(threshold: Float = 0) -> IntRect? {
        guard let b = contentBounds() else { return nil }
        let buf = read(documentRect: b)
        var x0 = Int.max, y0 = Int.max, x1 = Int.min, y1 = Int.min
        for y in 0..<buf.height { for x in 0..<buf.width where buf.pixel(x, y).w > threshold {
            x0 = min(x0, x); y0 = min(y0, y); x1 = max(x1, x); y1 = max(y1, y)
        } }
        guard x1 >= x0 else { return nil }
        return IntRect(x: x0 + b.x, y: y0 + b.y, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    /// Alpha-weighted centroid x of the ink (document coordinates).
    func inkCentroidX() -> Double {
        guard let b = contentBounds() else { return 0 }
        let buf = read(documentRect: b)
        var sum = 0.0, wx = 0.0
        for y in 0..<buf.height { for x in 0..<buf.width {
            let a = Double(buf.pixel(x, y).w); sum += a; wx += a * (Double(x + b.x) + 0.5)
        } }
        return sum > 0 ? wx / sum : 0
    }
}

let testColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
