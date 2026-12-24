// Canvas edits made from the Properties panel's Canvas section: size (Canvas Size semantics, centered),
// orientation, resolution and the Background layer's fill. Each is one undo step.
import ChromaCore
import ChromaTools

/// The Background layer's fill as Properties shows and sets it.
enum BackgroundFill: Equatable {
    /// No Background layer: the canvas is transparent.
    case transparent
    case color(RGBA)

    static let white = BackgroundFill.color(.white)
    static let black = BackgroundFill.color(.black)
}

extension Document {
    /// Index of the Background layer: the bottom layer when it is a pixel layer locked in position (as File ▸ New and
    /// imports make it), else nil.
    var backgroundLayerIndex: Int? {
        guard let first = layers.first, first.kind == .pixels, first.locks.contains(.position) else { return nil }
        return 0
    }

    /// Native recipe at the Background layer's top-left pixel.
    var backgroundInkAtOrigin: CMYKSample? {
        guard let i = backgroundLayerIndex, let raster = layers[i].inkRaster else { return nil }
        let sample = raster.sample(at: .zero)
        return sample.alpha > 0 ? sample : nil
    }

    /// The Background layer's fill, read from its top-left pixel (O(1): a fill covers the whole layer).
    @MainActor var backgroundFill: BackgroundFill {
        if let ink = backgroundInkAtOrigin, let format = inkFormat, let profile = cmykProfile,
           let preview = try? InkPreviewTransforms.for(profile).preview([ink], format: format).first {
            return .color(RGBA(r: preview.r, g: preview.g, b: preview.b, a: 1))
        }
        guard let i = backgroundLayerIndex, case .pixels(let r) = layers[i].content else { return .transparent }
        let c = RGBA(premultiplied: r.pixel(atDocument: IntPoint(x: 0, y: 0)))
        return c.a <= 0 ? .transparent : .color(RGBA(r: c.r, g: c.g, b: c.b, a: 1))
    }
}

extension EditorSession {
    /// Resizes the canvas about its center (Canvas Size with the center anchor), extending a Background layer with
    /// its own fill; other layers extend transparent.
    func resizeCanvasCentered(to size: IntSize, name: String = "Canvas Size") {
        let size = IntSize(width: clampSide(size.width), height: clampSide(size.height))
        endPendingToolEdits()
        guard size != document.size else { return }
        if document.inkFormat != nil {
            resizeCanvas(to: size, anchor: .center, inkFill: document.backgroundInkAtOrigin, name: name)
            return
        }
        let fill: RGBA? = if case .color(let c) = document.backgroundFill { c } else { nil }
        resizeCanvas(to: size, anchor: .center, fill: fill, name: name)
    }

    func resizeCanvas(to size: IntSize, anchor: Anchor, interfaceFill: RGBA?) {
        endPendingToolEdits()
        guard allows(.canvasSize), !size.isEmpty, size != document.size else { return }
        if let format = document.inkFormat, let profile = document.cmykProfile {
            do {
                let expands = size.width > document.size.width || size.height > document.size.height
                let ink = try (expands ? interfaceFill : nil).map { color in
                    color == .white ? .paper(format) : try InkPreviewTransforms.for(profile).separating(color, format: format)
                }
                resizeCanvas(to: size, anchor: anchor, inkFill: ink)
            } catch {
                showMessage(error.localizedDescription)
            }
            return
        }
        resizeCanvas(to: size, anchor: anchor, fill: interfaceFill.map(document.grayCodeFromInterface))
    }

    func resizeCanvas(to size: IntSize, anchor: Anchor, swatch: ColorTarget) {
        endPendingToolEdits()
        if let format = document.inkFormat {
            let ink = swatch == .background ? document.backgroundInk ?? .paper(format) : document.foregroundInk ?? .black(format)
            resizeCanvas(to: size, anchor: anchor, inkFill: ink)
        } else {
            resizeCanvas(to: size, anchor: anchor, interfaceFill: swatch == .background ? app.backgroundColor : app.foregroundColor)
        }
    }

    private func resizeCanvas(to size: IntSize, anchor: Anchor, inkFill: CMYKSample?, name: String = "Canvas Size") {
        guard allows(.canvasSize), !size.isEmpty, size != document.size else { return }
        guard canResizeCanvas(to: size) else { return }
        performImmediately(name) { $0 = ImageOps.resizeInkCanvas($0, to: size, anchor: anchor, fill: inkFill) }
    }

    func resizeCanvas(to size: IntSize, anchor: Anchor, fill: RGBA?, name: String = "Canvas Size") {
        guard allows(.canvasSize), !size.isEmpty, size != document.size else { return }
        guard canResizeCanvas(to: size) else { return }
        performImmediately(name) { $0 = ImageOps.resizeCanvas($0, to: size, anchor: anchor, fill: fill) }
    }

    private func canResizeCanvas(to size: IntSize) -> Bool {
        if let reason = DocumentSizeLimit.reason(size, in: document) { showMessage(reason); return false }
        guard ImageOps.fitsSelection(size, in: document) else {
            showMessage("Canvas Size exceeds the supported selection dimensions.")
            return false
        }
        return true
    }

    /// Portrait ↔ landscape: swaps width and height about the center (pixels aren't rotated; Image ▸ Image Rotation does that).
    func setCanvasOrientation(portrait: Bool) {
        let s = document.size
        guard s.width != s.height, (s.height > s.width) != portrait else { return }
        resizeCanvasCentered(to: IntSize(width: s.height, height: s.width), name: "Canvas Orientation")
    }

    /// Changes the resolution (pixels per inch) without resampling, like Image Size with Resample off.
    func setResolution(_ ppi: Double) {
        guard ppi.isFinite else { return }
        let ppi = min(max(ppi, 1), 30_000)
        endPendingToolEdits()
        guard abs(ppi - document.resolution) > 1e-9 else { return }
        perform("Resolution") { $0.resolution = ppi }
    }

    /// Fills the Background layer (creating it at the bottom if there is none), or for `.transparent` clears it and
    /// makes it an ordinary layer. Other layers are untouched. One undo step.
    func setBackgroundFill(_ fill: BackgroundFill) {
        guard allows(.adjustmentLayer) else { return }
        endPendingToolEdits()
        guard fill != document.backgroundFill || document.backgroundLayerIndex == nil && fill != .transparent else { return }
        perform("Background Fill") { d in
            let size = d.size, format = d.pixelFormat
            switch fill {
            case .color(let c) where format == .rgba16u:
                var raster = RasterContent(format: format)
                raster.surface.fill(premultiplied: d.constrainColor(c).premultiplied, in: d.bounds)
                if let i = d.backgroundLayerIndex {
                    d.layers[i].content = .pixels(raster)
                } else {
                    var background = Layer(name: "Background", content: .pixels(raster))
                    background.locks = [.position]
                    d.layers.insert(background, at: 0)
                }
            case .color(let c):
                let buffer = PixelBuffer(width: size.width, height: size.height, fill: c)
                if let i = d.backgroundLayerIndex {
                    let id = d.layers[i].id, raster = d.makeRaster(buffer)
                    d.updateLayer(id) { l in l.content = .pixels(raster) }
                } else {
                    var bg = Layer.pixels("Background", buffer: buffer, format: format)
                    bg.locks = [.position]
                    d.layers.insert(bg, at: 0)
                }
            case .transparent:
                guard let i = d.backgroundLayerIndex else { return }
                let id = d.layers[i].id, raster = d.makeRaster()
                d.updateLayer(id) { l in
                    l.content = .pixels(raster)
                    l.locks.remove(.position)
                    if l.name == "Background" { l.name = "Layer 0" }
                }
            }
        }
    }

    private func clampSide(_ v: Int) -> Int { min(max(v, 1), Int(maxDocumentSide)) }
}
