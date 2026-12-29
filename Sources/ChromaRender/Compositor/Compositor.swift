import ChromaCore
import Metal
import simd
import OSLog
import Synchronization

/// Turns a layer stack into one image. Use each instance from a single serial executor.
public final class Compositor: @unchecked Sendable {
    public let context: MetalContext
    static let textureLimit = 16_384
    // A cancelled panel preview can still be draining its GPU work when the next preview starts.
    // Return immutable display textures after serializing the per-document tile cache.
    private let inkCanvas = Mutex<CMYKCanvas?>(nil)
    private var target: DisplayTarget?
    private var canvasTexture: (any MTLTexture)?
    private var mipLevels: [any MTLTexture] = []
    private var lastCommand: FrameCommand?
    private var previousMode: ColorMode?
    private var previousProfile: String?
    private var previousStructure: [LayerSignature] = []
    private var damage = CompositeDamage()
    private let viewportComposite = ViewportComposite()
    let transformRenderer = TransformPreviewRenderer()
    private let pyramid = LayerPyramid()
    let benchmarkCanvas = CanvasPreparation()
    /// Whether the last benchmark frame showed the final image (contract: `renderViewportFramesUntilRefined`).
    var benchmarkFrameIsFinal = false
    var benchmarkCapture: ViewportFrameCapture?
    var benchmarkDrawable: (any MTLTexture)? {
        didSet { benchmarkDrawableResidency = benchmarkDrawable.flatMap { context.registerDisplayResource($0) } }
    }
    private var benchmarkDrawableResidency: Metal4Residency.Lease?
    var benchmarkAntsDrawable: (any MTLTexture)? {
        didSet { benchmarkAntsDrawableResidency = benchmarkAntsDrawable.flatMap { context.registerDisplayResource($0) } }
    }
    private var benchmarkAntsDrawableResidency: Metal4Residency.Lease?
    var benchmarkAntsSample: CanvasAntsSample?
    /// Effect geometry cache for full-document renders (display, flatten, samples, thumbnails).
    let layerStyles = LayerStyleCache()
    // Readback geometry can overlap display tiles in document space while using different precision.
    private lazy var preciseReadbackStyles = LayerStyleCache(budget: 24 * 1024 * 1024)
    private var samplesFloat32Document = false
    private static let logger = Logger(subsystem: "Chroma", category: "Compositor")

    public init(context: MetalContext = .shared) {
        self.context = context
    }

    func sampleStyleCache(float32: Bool) -> LayerStyleCache {
        if samplesFloat32Document != float32 {
            preciseReadbackStyles.removeAll()
            samplesFloat32Document = float32
        }
        return preciseReadbackStyles
    }

    /// Enqueues compositing on `context.queue` and returns a premultiplied floating-point RGBA canvas.
    /// Encode GPU consumers on that queue. Use `flatten` for synchronous CPU access. The texture
    /// is owned by the compositor and its contents are valid until the next render.
    public func render(_ document: Document, dirty: IntRect? = nil) throws -> any MTLTexture {
        if document.colorMode == .cmyk { return try renderInks(document, target: CanvasTarget(rect: document.bounds, grid: .full), forCanvas: false) }
        return try render(document, dirty: dirty, target: DisplayTarget(region: document.bounds,
            size: document.size, mipmapped: false, storage: .shared,
            format: document.pixelFormat == .rgba32f ? .rgba32Float : .rgba16Float))
    }

    /// Synchronously composites the whole visible document to CPU memory.
    public func flatten(_ document: Document) -> PixelBuffer {
        flatten(document, only: nil)
    }

    /// Synchronously composites the listed layers and descendants of listed groups. Hidden layers
    /// and descendants of hidden groups are excluded. Pass nil to include the whole document.
    /// Returns an empty buffer if Metal cannot render the document.
    public func flatten(_ document: Document, only layers: Set<LayerID>?) -> PixelBuffer {
        do {
            return try readComposite(document, region: document.bounds, only: layers)
        } catch {
            Self.logger.error("Could not flatten document: \(String(describing: error), privacy: .public)")
            return PixelBuffer(size: .zero)
        }
    }

    /// Drops this compositor's canvas and incremental rendering state.
    public func purgeCaches() {
        inkCanvas.withLock { $0 = nil }
        target = nil
        canvasTexture = nil
        mipLevels.removeAll()
        lastCommand = nil
        previousMode = nil
        previousProfile = nil
        previousStructure.removeAll()
        damage = CompositeDamage()
        layerStyles.removeAll()
        preciseReadbackStyles.removeAll()
        viewportComposite.removeAll()
        transformRenderer.retainSource(for: nil)
        pyramid.removeAll()
        benchmarkFrameIsFinal = false
        benchmarkDrawable = nil
        benchmarkAntsDrawable = nil
        benchmarkAntsSample = nil
    }

    var hasViewportFrame: Bool { viewportComposite.hasFrame }

    func settledViewportTarget(for bounds: IntRect) -> CanvasTarget? {
        viewportComposite.settledTarget(for: bounds)
    }

    func renderProgressive(_ document: Document, dirty: IntRect?, target: CanvasTarget,
                           refinement: CanvasRefinement) throws -> (texture: any MTLTexture, isFinal: Bool) {
        if document.colorMode == .cmyk { return (try renderInks(document, target: target, forCanvas: true), true) }
        return try LayerTreeStack.run(ifNeeded: LayerTreeStack.needsWorker(document)) {
            try self.viewportComposite.renderFrame(document, target: target, dirty: dirty, compositor: self,
                                                   pyramid: self.pyramid, refinement: refinement)
        }
    }

    func renderForDisplay(_ document: Document, dirty: IntRect?, target: CanvasTarget,
                          coarseBootstrap: Bool = false, transform: TransformPreview? = nil) throws -> any MTLTexture {
        if document.colorMode == .cmyk { return try renderInks(document, target: target, forCanvas: true) }
        return try LayerTreeStack.run(ifNeeded: LayerTreeStack.needsWorker(document)) {
            try self.viewportComposite.render(document, target: target, dirty: dirty, compositor: self,
                                              pyramid: self.pyramid, coarseBootstrap: coarseBootstrap, transform: transform)
        }
    }

    func renderForDisplay(_ document: Document, dirty: IntRect?) throws -> any MTLTexture {
        guard max(document.size.width, document.size.height) <= Self.textureLimit else {
            let size = Self.previewSize(document.size, maxDimension: 1536)
            return try renderForDisplay(document, dirty: dirty, region: document.bounds, size: size)
        }
        return try render(document, dirty: dirty, target: DisplayTarget(region: document.bounds,
            size: document.size, mipmapped: true, storage: .shared))
    }

    func renderForDisplay(_ document: Document, dirty: IntRect?, region: IntRect,
                          size: IntSize) throws -> any MTLTexture {
        try render(document, dirty: dirty, target: DisplayTarget(region: region,
            size: size, mipmapped: true, storage: .private))
    }

    func renderInks(_ document: Document, target: CanvasTarget, forCanvas: Bool) throws -> any MTLTexture {
        try inkCanvas.withLock { state in
            try Task.checkCancellation()
            let cache = state ?? CMYKCanvas()
            state = cache
            return try cache.render(document, target: target, context: context, forCanvas: forCanvas)
        }
    }

    private struct DisplayTarget: Equatable {
        let region: IntRect
        let size: IntSize
        let mipmapped: Bool
        let storage: MTLStorageMode
        var format: MTLPixelFormat = .rgba16Float
    }

    private func render(_ document: Document, dirty: IntRect?, target next: DisplayTarget) throws -> any MTLTexture {
        try LayerTreeStack.run(ifNeeded: LayerTreeStack.needsWorker(document)) {
            try self.renderStack(document, dirty: dirty, target: next)
        }
    }

    /// Compare in stack order and replace only the signatures that changed.
    private func updateStructure(_ document: Document, exposesBackground: Bool) -> Bool {
        var changed = false
        var index = 0
        LayerTreeStack.visit(document.layers) { layer in
            let signature = LayerSignature(layer, light: document.globalLight, isExposed: index == 0 && exposesBackground).compositeStructure
            if index == previousStructure.count {
                previousStructure.append(signature)
                changed = true
            } else if previousStructure[index] != signature {
                previousStructure[index] = signature
                changed = true
            }
            index += 1
        }
        if index < previousStructure.count {
            previousStructure.removeSubrange(index...)
            changed = true
        }
        return changed
    }

    private func renderStack(_ document: Document, dirty: IntRect?, target next: DisplayTarget) throws -> any MTLTexture {
        let bounds = next.region
        let limit = Self.textureLimit
        guard !bounds.isEmpty, !next.size.isEmpty, next.size.width <= limit, next.size.height <= limit else {
            throw RenderError.canvasSize(next.size, limit: limit)
        }

        if lastCommand?.failed == true { purgeCaches() }
        do {
            let plan = RenderLayer.plan(document)
            let structureChanged = updateStructure(document, exposesBackground: plan.first?.isExposed == true)
            let alignmentChanged = layerStyles.prepare(plan, canvas: document.bounds, light: document.globalLight,
                                                       scopeChanged: false)
            // Effects reach beyond their layer's pixels: a changed tile repaints its halo.
            let padding = layerStyles.dirtyPadding
            let recreate = next != target || canvasTexture == nil
            let reset = recreate || document.colorMode != previousMode
                || document.colorProfile.digest != previousProfile || structureChanged || alignmentChanged
            if reset { damage = CompositeDamage() }
            let changed = damage.update(document.layers, within: bounds.insetBy(dx: -padding, dy: -padding))
                .flatMap { $0.isEmpty ? nil : $0.insetBy(dx: -padding, dy: -padding) }
            let update = reset ? bounds : (dirty.union(changed) ?? .zero).intersection(bounds)

            let texture: any MTLTexture
            if let existing = canvasTexture, !recreate {
                texture = existing
            } else {
                texture = try context.makeCompositeTexture(next.size, storage: next.storage, mipmapped: next.mipmapped, format: next.format)
                mipLevels = try context.mipViews(of: texture)
                canvasTexture = texture
            }

            if !update.isEmpty {
                let output = CompositePlane(texture: mipLevels.first ?? texture, origin: bounds.origin)
                if next.size != bounds.size {
                    lastCommand = try fillPreview(plan, styles: layerStyles, region: bounds, output: output.texture,
                                                  dirty: update, displayMipLevels: mipLevels, outputMode: document.colorMode)
                } else {
                    let command = try makeCompositeCommand()
                    let localUpdate = update.offsetBy(dx: -bounds.x, dy: -bounds.y)
                    try encode(plan, styles: layerStyles, into: output, region: update, command: command,
                               mipLevels: mipLevels, mipDirty: localUpdate, outputMode: document.colorMode)
                    command.commit()
                    lastCommand = .legacy(command)
                }
                layerStyles.trim()
            }
            target = next
            previousMode = document.colorMode
            previousProfile = document.colorProfile.digest
            return texture
        } catch {
            purgeCaches()
            throw error
        }
    }

}

struct RenderLayer {
    var layer: Layer
    let children: [RenderLayer]
    /// An unselected ancestor keeps its children in their sibling scope without styling them.
    var includesLayer: Bool

    var transform: TransformPreview? = nil
    var transformedVectorMask: VectorMask?
    var transformedEffectShapeMask: VectorMask? = nil
    var vectorMaskWords = false
    var adjustmentRange: AdjustmentMath.Range = .bounded
    /// Set on a document's Background layer when a knockout above exposes it.
    var isExposed = false
    /// Set on a Background that a subset leaves out, and that is composited only for the knockouts that expose it.
    var isOnlyExposed = false

    /// Adjustments in the plan are resolved for the document's profile, so caches compare what they will draw.
    static func plan(_ document: Document, only: Set<LayerID>? = nil, transform: TransformPreview? = nil) -> [RenderLayer] {
        var result = plan(document.layers, profile: document.colorProfile, only: only, transform: transform,
                          adjustmentRange: .init(pixelFormat: document.pixelFormat),
                          vectorMaskWords: document.bitDepth == .sixteen || document.bitDepth == .thirtyTwo)
        if let bottom = result.first, bottom.layer.isBackgroundLayer, Layer.revealsBackground(document.layers) {
            result[0].isExposed = true
            (result[0].includesLayer, result[0].isOnlyExposed) = (true, !bottom.includesLayer)
        }
        return result
    }

    static func plan(_ layers: [Layer], profile: WorkingColorProfile, only: Set<LayerID>?,
                     transform: TransformPreview? = nil, adjustmentRange: AdjustmentMath.Range = .bounded, vectorMaskWords: Bool = false) -> [RenderLayer] {
        let additional = transform?.additionalLayers ?? []
        let transforms = Dictionary(uniqueKeysWithValues: additional.map { ($0.source.layerID, $0) })
        return plan(layers, profile: profile, only: only, primary: transform, additional: transforms, adjustmentRange: adjustmentRange,
                    vectorMaskWords: vectorMaskWords)
    }

    private static func plan(_ layers: [Layer], profile: WorkingColorProfile, only: Set<LayerID>?,
                             primary: TransformPreview?, additional: [LayerID: TransformPreview],
                             adjustmentRange: AdjustmentMath.Range, vectorMaskWords: Bool) -> [RenderLayer] {
        layers.map { layer in
            let includesLayer = only?.contains(layer.id) ?? true
            let children = layer.isVisible ? plan(layer.children ?? [], profile: profile,
                                                  only: includesLayer ? nil : only, primary: primary, additional: additional,
                                                  adjustmentRange: adjustmentRange, vectorMaskWords: vectorMaskWords) : []
            let preview = layer.id == primary?.source.layerID ? primary : additional[layer.id]
            let transformedVectorMask: VectorMask?
            let transformedEffectShapeMask: VectorMask?
            if let preview, !preview.isIdentity, preview.source.selection == nil {
                if let mask = layer.vectorMask, mask.affectsCoverage, mask.isLinked {
                    transformedVectorMask = preview.warp.map { try? $0.bend(mask) } ?? mask.applying(preview.inverse.inverse)
                } else {
                    transformedVectorMask = nil
                }
                if let shape = layer.effectShapeMask, shape.affectsCoverage {
                    transformedEffectShapeMask = preview.warp.map { try? $0.bend(shape) } ?? shape.applying(preview.inverse.inverse)
                } else {
                    transformedEffectShapeMask = nil
                }
            } else {
                transformedVectorMask = nil
                transformedEffectShapeMask = nil
            }
            return RenderLayer(layer: resolved(layer, for: profile), children: children, includesLayer: includesLayer,
                               transform: preview, transformedVectorMask: transformedVectorMask,
                               transformedEffectShapeMask: transformedEffectShapeMask,
                               vectorMaskWords: vectorMaskWords, adjustmentRange: adjustmentRange)
        }
    }

    private static func resolved(_ layer: Layer, for profile: WorkingColorProfile) -> Layer {
        guard case .adjustment(.exposure) = layer.content, case .adjustment(let adjustment) = layer.content else { return layer }
        var layer = layer
        layer.content = .adjustment(adjustment.resolved(for: profile))
        return layer
    }

    var hasTransformedRaster: Bool { transform?.source.bounds.isEmpty == false }
    var containsTransform: Bool { transform != nil || children.contains(where: \.containsTransform) }

    var clipsToBase: Bool { (includesLayer || children.isEmpty) && layer.isClippingMask }
    var isDrawn: Bool { layer.isVisible && (includesLayer || !children.isEmpty) }
}

struct LayerSignature: Equatable {
    var id: LayerID
    var kind: LayerKind
    var childCount: Int
    var isVisible: Bool
    var isClippingMask: Bool
    var opacity: Float
    var fillOpacity: Float
    var mode: BlendMode
    var knockout: LayerKnockout
    var transparencyShapesLayer: Bool
    var blendsClippedLayersAsGroup: Bool
    var blendsInteriorEffectsAsGroup: Bool
    /// Whether this is the Background that a knockout exposes, which its position lock decides.
    var isExposed: Bool
    var rasterOffset: IntPoint?
    /// Set in a document made to be measured, `Document.inputOfAdjustment`.
    var showsOnlyItself: Bool
    var isMeasuredClipped: Bool
    var measuredStack: MeasuredStack?
    var adjustment: Adjustment?
    var color: RGBA?
    var gradientFill: GradientFill?
    var patternFill: PatternFill?
    var artboard: Artboard?
    var maskOrigin: IntPoint?
    var maskSize: IntSize?
    var maskDefault: UInt8?
    var maskEnabled: Bool?
    var layerMaskHidesEffects: Bool
    var vectorMaskHidesEffects: Bool
    var maskAdjustments: MaskAdjustments?
    var vectorMaskAdjustments: MaskAdjustments?
    var effectShapeMaskRevision: UInt64?
    var style: LayerStyle?
    var globalLight: GlobalLight?

    /// Placement and extent changes damage the previous and new mask rectangles.
    var compositeStructure: Self {
        var result = self
        result.maskOrigin = nil
        result.maskSize = nil
        return result
    }

    init(_ layer: Layer, light: GlobalLight? = nil, isExposed: Bool = false) {
        id = layer.id
        kind = layer.kind
        childCount = layer.children?.count ?? 0
        artboard = layer.artboard
        isVisible = layer.isVisible
        isClippingMask = layer.isClippingMask
        opacity = layer.opacity
        fillOpacity = layer.fillOpacity
        mode = layer.blendMode
        knockout = layer.activeKnockout
        transparencyShapesLayer = layer.transparencyShapesLayer
        blendsClippedLayersAsGroup = layer.blendsClippedLayersAsGroup
        blendsInteriorEffectsAsGroup = layer.blendsInteriorEffectsAsGroup
        self.isExposed = isExposed
        showsOnlyItself = layer.showsOnlyItself
        isMeasuredClipped = layer.isMeasuredClipped
        measuredStack = layer.measuredStack
        rasterOffset = layer.raster?.offset
        if case .adjustment(let value) = layer.content { adjustment = value }
        if case .solidColor(let value) = layer.content { color = value }
        if case .gradientFill(let value) = layer.content { gradientFill = value }
        if case .patternFill(let value) = layer.content { patternFill = value }
        layerMaskHidesEffects = layer.layerMaskHidesEffects
        vectorMaskHidesEffects = layer.vectorMaskHidesEffects
        maskOrigin = layer.mask?.origin
        maskSize = layer.mask?.size
        maskDefault = layer.mask?.defaultValue
        maskEnabled = layer.mask?.isEnabled
        maskAdjustments = layer.mask?.adjustments
        vectorMaskAdjustments = layer.vectorMask.flatMap { $0.adjustments == .standard ? nil : $0.adjustments }
        effectShapeMaskRevision = layer.effectShapeMask.flatMap { $0.affectsCoverage ? $0.revision : nil }
        if layer.kind != .adjustment {
            style = layer.style
            if style?.hasVisibleEffects == true { globalLight = light }
        }
    }
}
