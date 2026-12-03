import AppKit
import ChromaCore
import MetalKit
import QuartzCore

/// A crop of the canvas drawable containing the selection outline.
struct CanvasAntsGeometry: Equatable {
    let pixels: IntRect
    let points: CGRect

    init?(edges: CanvasEdges, viewport: Viewport, viewSize: CGSize, drawableSize: IntSize) {
        guard viewSize.width > 0, viewSize.height > 0, !drawableSize.isEmpty else { return nil }
        let scaleX = CGFloat(drawableSize.width) / viewSize.width
        let scaleY = CGFloat(drawableSize.height) / viewSize.height
        let screen = edges.rect.cgRect.applying(viewport.transform(viewSize: viewSize))
        let crop = IntRect(enclosing: screen.applying(.init(scaleX: scaleX, y: scaleY)))
            .intersection(IntRect(size: drawableSize))
        guard !crop.isEmpty else { return nil }
        pixels = crop
        points = crop.cgRect.applying(.init(scaleX: 1 / scaleX, y: 1 / scaleY))
    }
}

struct CanvasAntsSample: Equatable {
    let texture: ObjectIdentifier
    let geometry: CanvasAntsGeometry
    let viewport: Viewport
    let phase: Double

    init(edges: CanvasEdges, geometry: CanvasAntsGeometry, viewport: Viewport, phase: Double) {
        texture = ObjectIdentifier(edges.texture)
        self.geometry = geometry
        self.viewport = viewport
        self.phase = phase.truncatingRemainder(dividingBy: 8)
    }
}

func encodeCanvasAnts(_ edges: CanvasEdges, into pass: MTLRenderPassDescriptor, command: FrameCommand,
                      pipeline: any MTLRenderPipelineState, geometry: CanvasAntsGeometry, viewport: Viewport,
                      viewSize: CGSize, drawableSize: IntSize, documentSize: IntSize, phase: Double) -> Bool {
    guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
    defer { encoder.endEncoding() }
    var uniforms = CanvasUniformsCPU(viewport: viewport, viewSize: viewSize, drawableSize: drawableSize,
        documentSize: documentSize, pasteboard: .zero, selectionBounds: edges.rect, displaysGrid: false, phase: phase,
        drawableOrigin: geometry.pixels.origin)
    do {
        try encoder.drawQuad(pipeline: pipeline, uniforms: &uniforms, texture: edges.texture)
    } catch { return false }
    return true
}

func canvasAntsPass(_ texture: any MTLTexture) -> MTLRenderPassDescriptor {
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = texture
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
    pass.colorAttachments[0].storeAction = .store
    return pass
}

/// Animating the outline only presents this small transparent layer. The canvas drawable stays put.
@MainActor
final class CanvasAntsOverlay {
    static let pixelFormat: MTLPixelFormat = .bgra8Unorm
    let layer = CAMetalLayer()
    private var inFlight: CanvasAntsDraw?
    private let feedback = CanvasAntsFeedback()
    private var generation: UInt64 = 0
    private var lastSample: CanvasAntsSample?
    // Retain the texture so its identity cannot be reused for a different outline.
    private var lastTexture: (any MTLTexture)?

    init(device: any MTLDevice, parent: CALayer?) {
        layer.device = device
        layer.pixelFormat = Self.pixelFormat
        layer.framebufferOnly = true
        layer.isOpaque = false
        layer.isHidden = true
        parent?.addSublayer(layer)
    }

    func setColorSpace(_ colorSpace: CGColorSpace) {
        layer.colorspace = colorSpace
        generation &+= 1
        lastSample = nil
    }

    func hide() {
        if !layer.isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.isHidden = true
            CATransaction.commit()
        }
        generation &+= 1
        lastTexture = nil
        lastSample = nil
    }

    enum Request { case unchanged, busy, draw(CanvasAntsDraw) }

    /// Maps y-down view points into the superlayer's coordinate space. `isGeometryFlipped` is a local
    /// toggle relative to the parent layer, so a flipped canvas view inside a flipped container leaves
    /// its backing layer with `isGeometryFlipped == false` even though its effective coordinates are
    /// flipped (`contentsAreFlipped() == true`).
    static func layerFrame(for geometry: CanvasAntsGeometry, viewSize: CGSize, flipped: Bool) -> CGRect {
        var rect = geometry.points
        if !flipped { rect.origin.y = viewSize.height - rect.maxY }
        return rect
    }

    /// Encodes the outline only when its transform, coverage or phase changes.
    func prepare(frame: CanvasFrame, geometry: CanvasAntsGeometry, viewport: Viewport, viewSize: CGSize,
                 drawableSize: IntSize, phase: Double) -> Request {
        guard let edges = frame.edges, frame.antsPipeline != nil else { hide(); return .unchanged }
        if let inFlight, let didRender = feedback.didRender { complete(inFlight, didRender: didRender) }
        let sample = CanvasAntsSample(edges: edges, geometry: geometry, viewport: viewport, phase: phase)
        if inFlight != nil { return .busy }
        let targetFrame = Self.layerFrame(for: geometry, viewSize: viewSize,
                                          flipped: layer.superlayer?.contentsAreFlipped() == true)
        let targetDrawableSize = geometry.pixels.size.cgSize
        let needsLayerUpdate = layer.frame != targetFrame || layer.drawableSize != targetDrawableSize
        if lastSample == sample && !needsLayerUpdate { return .unchanged }

        if needsLayerUpdate {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.frame = targetFrame
            layer.drawableSize = targetDrawableSize
            CATransaction.commit()
        }
        feedback.reset()
        let draw = CanvasAntsDraw(surface: CanvasDrawableSurface(layer: layer), frame: frame,
                                 sample: sample, viewSize: viewSize, drawableSize: drawableSize,
                                 generation: generation, revealsLayer: layer.isHidden, feedback: feedback)
        inFlight = draw
        return .draw(draw)
    }

    func complete(_ draw: CanvasAntsDraw, didRender: Bool) {
        inFlight = nil
        guard draw.generation == generation, didRender else { return }
        lastTexture = draw.frame.edges?.texture
        lastSample = draw.sample
        if layer.isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.isHidden = false
            CATransaction.commit()
        }
    }
}
