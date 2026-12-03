import ChromaCore
import Metal

// The textures are handed across executors after upload or GPU submission.
struct CanvasEdges: @unchecked Sendable {
    let rect: IntRect
    let texture: any MTLTexture
    var residency: Metal4Residency.Lease? = nil
}

struct CanvasFrame: @unchecked Sendable {
    let image: any MTLTexture
    let target: CanvasTarget
    let documentSize: IntSize
    let overview: DisplayPreviewSource?
    let edges: CanvasEdges?
    let pipeline: any MTLRenderPipelineState
    var antsPipeline: (any MTLRenderPipelineState)?
    var displayKernel: ProfileDisplayKernel?
    var displaysLinearP3 = false
    var exposureGamma: Float = 1
    var isFinal = true
    var transform: TransformPreview?
    var transformPipeline: (any MTLRenderPipelineState)?
}

struct CanvasRefinement {
    let viewport: Viewport
    let visible: IntRect
    let reducedQuality: Bool
    let overview: DisplayPreviewSource?
    let timings: CanvasGPUTiming?
}

/// Owned by the canvas preparation queue. Textures reach the display command buffer through
/// the same Metal command queue, so the main thread never waits for a composite or edge pass.
final class CanvasPreparation: @unchecked Sendable {
    private let compositor: Compositor?
    private struct EdgeRegion: Equatable {
        let revision: UInt64
        let maskBounds: IntRect
        let rect: IntRect
        let size: IntSize
    }

    private var edgeRegion: EdgeRegion?
    private var edges: CanvasEdges?
    private var transformEdgeRevision: UInt64?
    private var transformEdgeTarget: CanvasTarget?
    private var transformEdges: CanvasEdges?
    private var lastOverview: DisplayPreviewSource?
    private var extendedProfile: (digest: String, encoding: CanvasExtendedProfile)?

    init(compositor: Compositor? = nil) {
        self.compositor = compositor
    }

    func prepare(_ document: Document?, dirty: IntRect?, selection: Selection?,
                 pixelFormat: MTLPixelFormat, target: CanvasTarget? = nil,
                 viewport: Viewport? = nil, viewSize: CGSize = .zero, reducedQuality: Bool = false,
                 timings: CanvasGPUTiming? = nil, transform sample: TransformPreview? = nil,
                 using suppliedCompositor: Compositor? = nil) throws -> CanvasFrame? {
        guard let compositor = compositor ?? suppliedCompositor else { throw RenderError.commandFailure(nil) }
        guard let document else {
            compositor.purgeCaches()
            edges = nil
            edgeRegion = nil
            lastOverview = nil
            transformEdges = nil
            transformEdgeRevision = nil
            transformEdgeTarget = nil
            return nil
        }
        let context = compositor.context
        let requested = target ?? CanvasTarget.overview(document.bounds, maxSide: 1536)
        let cached = document.colorMode != .cmyk && (viewport != nil || requested.rect != document.bounds) ? context.displayOverview.cached(for: document) : nil
        let target: CanvasTarget
        let image: any MTLTexture
        let isFinal: Bool
        let transform = sample?.isIdentity == false ? sample : nil
        if document.colorMode == .cmyk {
            target = requested
            image = try compositor.renderInks(document, target: target, forCanvas: true)
            lastOverview = nil
            isFinal = true
        } else if let sample {
            target = viewport == nil ? requested : requested.forTransform(layerCount: 1 + sample.additionalLayers.count)
            image = try compositor.renderForDisplay(document, dirty: dirty, target: target, transform: sample)
            isFinal = true
        } else if let viewport, compositor.hasViewportFrame || cached != nil {
            let visible = IntRect(enclosing: CGRect(origin: .zero, size: viewSize)
                .applying(viewport.transform(viewSize: viewSize).inverted())).intersection(document.bounds)
            // Painting a new fine level can pay a cold checkpoint just to show a dab. Keep
            // updating the settled image under the pointer until the first quiet frame.
            if let dirty, !dirty.isEmpty, dirty.area <= Tile.size * Tile.size,
               let settled = compositor.settledViewportTarget(for: document.bounds),
               settled.grid.factor > requested.grid.factor, settled.rect.contains(visible) {
                target = settled
            } else {
                target = requested
            }
            let refinement = CanvasRefinement(viewport: viewport, visible: visible, reducedQuality: reducedQuality,
                                              overview: cached, timings: timings)
            let result = try compositor.renderProgressive(document, dirty: dirty, target: target, refinement: refinement)
            image = result.texture
            isFinal = result.isFinal && target == requested
        } else {
            target = viewport == nil ? requested : requested.initialFrame
            image = try compositor.renderForDisplay(document, dirty: dirty, target: target,
                                                    coarseBootstrap: target != requested)
            isFinal = target == requested
        }
        if let cached { lastOverview = cached }
        if lastOverview?.target.rect != document.bounds { lastOverview = nil }
        let overview = target.rect == document.bounds ? nil : lastOverview
        let region = selection.flatMap { Self.edgeRegion(for: $0, canvas: document.bounds, target: target) }
        if region != edgeRegion {
            if let selection, let region {
                edges = try makeEdges(selection, region: region, compositor: compositor)
            } else {
                edges = nil
            }
            edgeRegion = region
        }
        if let transform, transform.source.selection != nil {
            if transformEdgeRevision != transform.revision || transformEdgeTarget != target {
                transformEdges = try compositor.transformRenderer.makeSelectionEdges(transform, target: target,
                    canvas: document.bounds, context: context, capture: compositor.benchmarkCapture)
                transformEdgeRevision = transform.revision
                transformEdgeTarget = target
            }
        } else {
            transformEdges = nil
            transformEdgeRevision = nil
            transformEdgeTarget = nil
        }
        let visibleEdges = transform?.source.selection == nil ? edges : transformEdges
        let extended = extendedEncoding(for: document)
        let converts = extended.map { $0.taggedGamma == nil } ?? document.convertsCompositeForDisplay
        let presentation = converts ? try context.profileDisplays.resolve(document.colorProfile, context: context) : nil
        let extendsInput = extended?.extendsProfileInput ?? false
        let managedPipeline = presentation?.canvasPipeline(pixelFormat, context: context,
                                                           exposure: extended != nil, extendsInput: extendsInput)
        let fallback = managedPipeline == nil ? presentation : nil
        let displayed = try fallback?.converted(image, context: context, extendsInput: extendsInput) ?? image
        let displayedOverview = try overview.map { source in
            guard let fallback else { return source }
            return try DisplayPreviewSource(texture: fallback.converted(source.texture, context: context, extendsInput: extendsInput),
                                            target: source.target)
        }
        let fragment = extended == nil ? "chroma_canvas_region_fragment" : "chroma_canvas_exposure_fragment"
        let pipeline = try managedPipeline ?? context.renderPipeline(vertex: "chroma_quad_vertex", fragment: fragment,
                                                                     pixelFormat: pixelFormat)
        let antsPipeline = try visibleEdges.map { _ in
            try context.renderPipeline(vertex: "chroma_quad_vertex", fragment: "chroma_canvas_ants_fragment",
                                       pixelFormat: .bgra8Unorm)
        }
        let transformPipeline = try sample.map { _ in
            try context.renderPipeline(vertex: "chroma_transform_handles_vertex",
                                       fragment: "chroma_transform_handles_fragment", pixelFormat: pixelFormat, blending: true)
        }
        return CanvasFrame(image: displayed, target: target, documentSize: document.size, overview: displayedOverview,
                           edges: visibleEdges, pipeline: pipeline, antsPipeline: antsPipeline,
                           displayKernel: managedPipeline == nil ? nil : presentation?.kernel,
                           displaysLinearP3: document.colorMode == .cmyk || presentation != nil,
                           exposureGamma: extended?.taggedGamma ?? 1, isFinal: isFinal,
                           transform: sample, transformPipeline: transformPipeline)
    }

    private func extendedEncoding(for document: Document) -> CanvasExtendedProfile? {
        guard document.pixelFormat == .rgba32f, document.colorMode != .cmyk else { return nil }
        let digest = document.colorProfile.digest
        if extendedProfile?.digest == digest { return extendedProfile?.encoding }
        guard let encoding = CanvasExtendedProfile(document) else { return nil }
        extendedProfile = (digest, encoding)
        return encoding
    }

    private static func edgeRegion(for selection: Selection, canvas: IntRect, target: CanvasTarget) -> EdgeRegion? {
        guard let visible = selection.bounds?.intersection(target.rect), !visible.isEmpty else { return nil }
        let maskBounds = selection.mask.bounds.intersection(canvas)
        let rect = visible.insetBy(dx: -1, dy: -1).intersection(maskBounds)
        let size: IntSize
        if target.size == target.rect.size || (rect.area <= 4_194_304 && max(rect.width, rect.height) <= 4096) {
            size = rect.size
        } else {
            size = Compositor.previewSize(rect.size, maxDimension: 1024)
        }
        return EdgeRegion(revision: selection.revision, maskBounds: maskBounds, rect: rect, size: size)
    }

    private func makeEdges(_ selection: Selection, region: EdgeRegion, compositor: Compositor) throws -> CanvasEdges {
        let context = compositor.context
        let rect = region.rect
        let size = region.size
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
            width: size.width, height: size.height, mipmapped: true)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let output = context.makeDisplayTexture(descriptor) else { throw RenderError.textureAllocation(size) }

        if size != rect.size {
            // The halo lets the threshold kernel see neighbors across compositing chunk edges.
            _ = try compositor.filterPreview(region: rect, output: output, dirty: rect, forCanvas: true) { chunk, command, scratch in
                let halo = chunk.insetBy(dx: -1, dy: -1).intersection(region.maskBounds)
                try encodeEdges(selection, at: halo, into: scratch.texture, command: command, context: context)
                return CompositePlane(texture: scratch.texture, origin: halo.origin)
            }
        }
        let residency = context.registerDisplayResource(output)
        let command = try context.makeFrameCommand(label: "Chroma selection edges")
        if size == rect.size { try encodeEdges(selection, at: rect, into: output, command: command, context: context) }
        if output.mipmapLevelCount > 1 {
            guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.commandFailure(nil) }
            blit.generateMipmaps(for: output)
            blit.endEncoding()
        }
        compositor.benchmarkCapture?.track(command)
        command.commit()
        return CanvasEdges(rect: rect, texture: output, residency: residency)
    }

    private func encodeEdges(_ selection: Selection, at rect: IntRect, into output: any MTLTexture,
                             command: FrameCommand, context: MetalContext) throws {
        guard let mask = try context.makeGrayTexture(selection.mask, rect: rect),
              let compute = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        defer { compute.endEncoding() }
        let pipeline = try context.computePipeline("chroma_selection_edges")
        compute.setComputePipelineState(pipeline)
        compute.setTexture(mask, index: 0)
        compute.setTexture(output, index: 1)
        dispatch(compute, pipeline: pipeline, size: rect.size)
    }
}
