import ChromaCore
import Foundation
import Metal
import simd

/// Builds backdrop-independent effect masks and applies them to the raw layer composite.
final class LayerStylePass {
    // The signed distances must survive every effect, even when the matte is also R32Float.
    private enum ScratchSlot { case runs, distance, matte, horizontal }

    private struct ScratchKey: Hashable {
        let size: IntSize
        let format: MTLPixelFormat
        let slot: ScratchSlot
    }

    private struct CompositeArguments {
        var origin: SIMD2<Int32>
        var targetOrigin: SIMD2<Int32>
        var inputOrigin: SIMD2<Int32>
        var outputOrigin: SIMD2<Int32>
        var clippedOrigin: SIMD2<Int32>
        var bounds: SIMD4<Float>
        var layerBounds: SIMD4<Float>
        var fill: Float
        var count: UInt32
        var seed: UInt32
        var clippedColors: UInt32
        var factor: UInt32
    }

    private struct BlendArguments {
        var maskOrigin: SIMD2<Int32>
        var groupOrigin: SIMD2<Int32>
        var startOrigin: SIMD2<Int32>
        var opacity: Float
        var maskDefault: Float
        var neutral: Float
        var groupFill: Float
        var mode: Int32
        var content: UInt32
        var flags: UInt32
    }

    /// How much of a layer one composite draws.
    enum Stage {
        /// The layer's appearance, still to be blended with the target.
        case appearance
        /// The target with the layer on it: its content blended by its mode and Fill, the effects drawn on that, and both mixed
        /// in by its opacity and mask.
        case finished
        /// Only the colors of the content on the target, at full coverage, for clipped layers to blend with.
        case content
        /// The rest of `finished` over such colors.
        case effects(over: CompositePlane)

        var finishes: Bool { if case .appearance = self { false } else { true } }
    }

    private struct GradientFillArguments {
        var bounds: SIMD4<Float>
        var canvas: SIMD4<Float>
        var gradient: SIMD4<Float>
        var offset: SIMD2<Float>
        var origin: SIMD2<Int32>
        var style: Int32
        var flags: UInt32
        var seed: UInt32
        var factor: UInt32
    }

    private struct PatternArguments {
        var clip: simd_float4x4
        var canvas: SIMD4<Float>
        var phase: SIMD2<Float>
        var axisX: SIMD2<Float>
        var axisY: SIMD2<Float>
        var period: SIMD2<Float>
        var origin: SIMD2<Int32>
        var first: SIMD2<Int32>
        var second: SIMD2<Int32>
        var factor: UInt32
        var levelMix: Float
        // Only the turned and enlarged kernels read the rest.
        var direction: SIMD2<Int64>
        var slope: SIMD2<Int64>
        var gridOrigin: SIMD2<Int32>
        var gridX: SIMD2<Int32>
        var gridY: SIMD2<Int32>
        var turnPhase: SIMD2<Int64>
        var turnSpacing: SIMD2<Int32>
        var turnSize: SIMD2<Int32>
        var turnStart: SIMD2<Int32>
        var quarters: Int32
        var bounds: UInt32
    }

    private let context: MetalContext
    private let command: FrameCommand
    private let float32: Bool
    private let capture: ViewportFrameCapture?
    private var scratch: [ScratchKey: any MTLTexture] = [:]
    private var gradients: [LayerID: any MTLBuffer] = [:]
    private var fillRamps: [LayerID: any MTLBuffer] = [:]
    private var curves: (any MTLBuffer)?
    private var dummyMasks: (any MTLTexture)?
    private struct BlurKey: Hashable {
        let radius: Float
        let triangular: Bool
    }
    private var blurTaps: [BlurKey: [SIMD2<Float>]] = [:]

    init(context: MetalContext, command: FrameCommand, float32: Bool = false, capture: ViewportFrameCapture? = nil) {
        self.context = context
        self.command = command
        self.float32 = float32
        self.capture = capture
    }

    func sourceTexture(_ size: IntSize) throws -> any MTLTexture {
        try makeTexture(size, format: float32 ? .rgba32Float : .rgba16Float)
    }

    func gradientTile(_ fill: LayerStyleCache.Fill, id: LayerID, region: IntRect, canvas: IntRect,
                      grid: DisplayGrid, compute: FrameComputeEncoder) throws -> CompositePlane {
        let texture = try sourceTexture(region.size)
        let ramp: any MTLBuffer
        if let cached = fillRamps[id] {
            ramp = cached
        } else {
            ramp = try buffer(fill.table)
            fillRamps[id] = ramp
        }
        let scale = Float(max(0.000001, fill.value.scale))
        let size = SIMD2(Float(fill.bounds.width), Float(fill.bounds.height))
        let direction = fill.value.direction
        var gradient = SIMD4(direction.x, direction.y, scale, 0)
        var flags: UInt32 = (fill.value.reverse ? 16 : 0) | (fill.value.dither ? 64 : 0) | (fill.value.reflectedAngle ? 128 : 0)
        if fill.value.usesPixelAxis {
            let linear = fill.value.style == .linear
            let geometry = GradientFill.pixelGeometry(size: size, direction: direction, scale: scale, linear: linear)
            gradient = SIMD4(lowHalf: geometry.axis, highHalf: linear ? geometry.center : SIMD2(1, 0))
            flags |= linear ? StyleEffect.pixelLine : 256
        }
        var args = GradientFillArguments(
            bounds: Self.vector(fill.bounds), canvas: Self.vector(canvas),
            gradient: gradient,
            offset: SIMD2(Float(fill.value.offset.x), Float(fill.value.offset.y)),
            origin: Self.vector(region.origin), style: fill.value.styleIndex,
            flags: flags,
            seed: fill.value.ditherSeed(for: id), factor: UInt32(grid.factor))
        try run("chroma_gradient_fill", compute, size: region.size, textures: [texture]) {
            try $0.setBytes(&args, length: MemoryLayout<GradientFillArguments>.stride, index: 0)
            $0.setBuffer(ramp, offset: 0, index: 1)
        }
        return CompositePlane(texture: texture, origin: region.origin, residency: command.registerDisplayResource(texture))
    }

    func patternTile(_ fill: PatternFill, region: IntRect, canvas: IntRect, grid: DisplayGrid,
                     cache: LayerStyleCache, compute: FrameComputeEncoder) throws -> CompositePlane {
        let texture = try sourceTexture(region.size)
        let (arguments, buffers, reading) = try patternBindings(fill, origin: region.origin, canvas: canvas, grid: grid, cache: cache)
        var args = arguments
        try run("chroma_\(reading)pattern_fill", compute, size: region.size, textures: [texture]) {
            try $0.setBytes(&args, length: MemoryLayout<PatternArguments>.stride, index: 0)
            $0.setBuffer(buffers.first, offset: 0, index: 1)
            $0.setBuffer(buffers.second, offset: 0, index: 2)
        }
        return CompositePlane(texture: texture, origin: region.origin, residency: command.registerDisplayResource(texture))
    }

    private func patternBindings(_ fill: PatternFill, origin tile: IntPoint, canvas: IntRect, grid: DisplayGrid,
                                 cache: LayerStyleCache) throws -> (PatternArguments, LayerStyleCache.PatternBuffers, reading: String) {
        let sampler = fill.sampler(footprint: grid.factor, loadsPixels: false)
        let key = LayerStyleCache.PatternKey(pixels: fill.storage, first: sampler.firstSource, second: sampler.secondSource)
        let buffers: LayerStyleCache.PatternBuffers
        if let cached = cache.patternBuffers.value(for: key) {
            buffers = cached
        } else {
            let first = try buffer(fill.storage.level(sampler.firstSource).pixels)
            let second = sampler.firstSource == sampler.secondSource ? first : try buffer(fill.storage.level(sampler.secondSource).pixels)
            buffers = LayerStyleCache.PatternBuffers(first: first, second: second)
            cache.patternBuffers.store(buffers, for: key, bytes: first.length + (first === second ? 0 : second.length))
            cache.patternBuffers.trim()
        }
        let origin = SIMD2(Double(tile.x * grid.factor), Double(tile.y * grid.factor))
        let edges = sampler.clipEdges(relativeTo: origin)
        let clip = edges.isEmpty ? simd_float4x4(columns: (.zero, .zero, .zero, .zero)) : simd_float4x4(edges[0], edges[1], edges[2], edges[3])
        let turn = sampler.turn
        let corner = turn == nil ? .zero : sampler.gridPixel(at: origin + 0.5)
        let args = PatternArguments(
            clip: clip, canvas: Self.vector(canvas), phase: sampler.phase(at: origin),
            axisX: SIMD2<Float>(sampler.axes.columns.0), axisY: SIMD2<Float>(sampler.axes.columns.1),
            period: sampler.period, origin: Self.vector(tile),
            first: SIMD2(Int32(sampler.first.size.width), Int32(sampler.first.size.height)),
            second: SIMD2(Int32(sampler.second.size.width), Int32(sampler.second.size.height)),
            factor: UInt32(grid.factor), levelMix: sampler.mix,
            direction: turn?.angle.lowHalf ?? .zero, slope: turn?.angle.highHalf ?? .zero, gridOrigin: SIMD2(Int32(corner.x), Int32(corner.y)),
            gridX: turn == nil ? .zero : SIMD2<Int32>(sampler.axes.columns.0, rounding: .toNearestOrEven),
            gridY: turn == nil ? .zero : SIMD2<Int32>(sampler.axes.columns.1, rounding: .toNearestOrEven),
            turnPhase: turn?.phase ?? .zero, turnSpacing: turn?.spacing ?? .zero,
            turnSize: turn?.size ?? .zero, turnStart: turn?.start ?? .zero, quarters: turn?.quarters ?? 0,
            bounds: sampler.bounds.rawValue)
        let reading = (sampler.averages ? "averaged_" : "") + (turn.map { $0.enlarges ? "enlarged_" : "turned_" } ?? "")
        return (args, buffers, reading)
    }

    private var matteFormat: MTLPixelFormat { float32 ? .r32Float : .r16Float }
    private var maskFormat: MTLPixelFormat { float32 ? .rg32Float : .rg16Float }

    func masks(source: CompositePlane, region: IntRect, style: LayerStyleParameters) throws -> (any MTLTexture)? {
        guard style.sliceCount > 0 else { return nil }
        let size = IntSize(width: source.texture.width, height: source.texture.height)
        let result = try makeTexture(region.size, format: maskFormat, slices: style.sliceCount)
        guard let compute = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        compute.label = "Chroma layer effect geometry"
        defer { compute.endEncoding() }

        // Bevel and precise glow share the search but use the binary silhouette.
        let coverage = style.effects.lazy.filter(\.coverageDistance).map(\.distanceRadius).max() ?? 0
        let silhouette = style.effects.lazy.filter { !$0.coverageDistance }.map(\.distanceRadius).max() ?? 0
        let mixed = coverage > 0 && silhouette > 0
        let radius = Int(ceil(max(coverage, silhouette)))
        var field = source.texture
        if radius > 0 {
            field = try temporary(size, format: mixed ? .rg32Float : .r32Float, slot: .distance)
            let rows = try temporary(size, format: mixed ? .rg16Sint : .r16Sint, slot: .runs)
            let strip = max(64, 2 * radius)
            var options = SIMD4<Int32>(Int32(radius), mixed ? 2 : coverage > 0 ? 1 : 0, Int32(strip), Int32(ceil(silhouette)))
            let runs = IntSize(width: size.height, height: (size.width + strip - 1) / strip)
            try run("chroma_style_runs", compute, size: runs, textures: [source.texture, rows]) {
                try $0.setBytes(&options, length: MemoryLayout<SIMD4<Int32>>.stride, index: 0)
            }
            try run("chroma_style_distance", compute, size: size, textures: [rows, source.texture, field]) {
                try $0.setBytes(&options, length: MemoryLayout<SIMD4<Int32>>.stride, index: 0)
            }
        }
        for var effect in style.effects where effect.slice >= 0 {
            if mixed && !effect.coverageDistance { effect.flags |= 512 }
            var matte: any MTLTexture = source.texture
            if effect.effect == .bevel {
                matte = try temporary(size, format: matteFormat, slot: .matte)
                try run("chroma_style_height", compute, size: size, textures: [field, matte]) {
                    try $0.setBytes(&effect, length: MemoryLayout<StyleEffect>.stride, index: 0)
                }
                try blurMatte(matte, size: size, radius: effect.blurRadius, compute: compute)
            } else if effect.geometry.x > 0 && effect.effect != .stroke && effect.technique != 1 {
                matte = try temporary(size, format: matteFormat, slot: .matte)
                var spread = effect.morphology
                try run("chroma_style_matte", compute, size: size, textures: [source.texture, field, matte]) {
                    try $0.setBytes(&spread, length: MemoryLayout<Float>.stride, index: 0)
                }
                let shift = Int(ceil(max(abs(effect.offset.x), abs(effect.offset.y))))
                let footprint = region.offsetBy(dx: -source.origin.x, dy: -source.origin.y)
                    .insetBy(dx: -shift, dy: -shift)
                try blurMatte(matte, size: size, radius: effect.blurRadius, footprint: footprint,
                              triangular: effect.usesCoverage, compute: compute)
            }
            var offset = Self.vector(region.origin - source.origin)
            let kernel = float32 ? "chroma_style_mask_float" : "chroma_style_mask"
            try run(kernel, compute, size: region.size, textures: [source.texture, matte, field, result]) {
                try $0.setBytes(&effect, length: MemoryLayout<StyleEffect>.stride, index: 0)
                try $0.setBytes(&offset, length: MemoryLayout<SIMD2<Int32>>.stride, index: 1)
            }
        }
        return result
    }

    func composite(_ geometry: LayerStyleCache.Geometry, style: LayerStyleParameters, layer: Layer,
                   over target: CompositePlane, into output: CompositePlane, region: IntRect,
                   bounds: IntRect, alignment: IntRect, grid: DisplayGrid, clippedColors: CompositePlane?,
                   cache: LayerStyleCache, stage: Stage = .appearance, mask: LayerTextureCache.Mask? = nil) throws {
        let curves: any MTLBuffer
        if let cached = self.curves {
            curves = cached
        } else {
            curves = try buffer(LayerStyleParameters.contours)
            self.curves = curves
        }
        let ramp: any MTLBuffer
        if let cached = gradients[layer.id] {
            ramp = cached
        } else {
            ramp = try buffer(style.gradients.isEmpty ? [SIMD4<Float>.zero] : style.gradients)
            gradients[layer.id] = ramp
        }
        let masks: any MTLTexture
        if let cached = geometry.masks ?? dummyMasks {
            masks = cached
        } else {
            masks = try makeTexture(IntSize(width: 1, height: 1), format: maskFormat, slices: 1)
            dummyMasks = masks
        }
        var args = CompositeArguments(origin: Self.vector(region.origin), targetOrigin: Self.vector(target.origin),
                                      inputOrigin: Self.vector(geometry.source.origin), outputOrigin: Self.vector(output.origin),
                                      clippedOrigin: Self.vector(clippedColors?.origin ?? .zero),
                                      bounds: Self.vector(bounds), layerBounds: Self.vector(alignment),
                                      fill: clamp(layer.fillOpacity, 0, 1), count: UInt32(style.effects.count),
                                      seed: BlendMath.dissolveSeed(layer.id), clippedColors: clippedColors == nil ? 0 : 1,
                                      factor: UInt32(grid.factor))

        guard let compute = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        compute.label = "Chroma layer effect composite"
        defer { compute.endEncoding() }
        let pattern = try style.pattern.map {
            try patternBindings($0, origin: geometry.source.origin, canvas: bounds, grid: grid, cache: cache)
        }
        let finishes = stage.finishes
        let kernel = "chroma_style_" + (pattern.map { "\($0.reading)pattern_" } ?? "") + (finishes ? "finish" : "composite")
        var textures = [geometry.source.texture, target.texture, output.texture, masks,
                        clippedColors?.texture ?? geometry.source.texture]
        var effects = style.alignedEffects(canvas: bounds, layer: alignment)
        let group = target.group
        var blend = BlendArguments(maskOrigin: Self.vector(mask?.rect.origin ?? .zero), groupOrigin: Self.vector(group?.below.origin ?? .zero),
                                   startOrigin: .zero, opacity: clamp(layer.opacity, 0, 1), maskDefault: mask?.defaultValue ?? 1,
                                   neutral: layer.blendMode.fillNeutral ?? -1, groupFill: group?.fill ?? 1,
                                   mode: layer.blendMode.shaderIndex, content: 0, flags: (mask?.texture == nil ? 0 : 1) | (group == nil ? 0 : 2))
        if finishes {
            let below = effects.filter(\.isBelowContent), interior = effects.filter(\.isInterior)
            let onTop = effects.filter { !$0.isBelowContent && !$0.isInterior }, groups = layer.blendsInteriorEffectsAsGroup
            var start: CompositePlane?
            switch stage {
            case .appearance, .finished:
                effects = below + interior + onTop
                blend.content = UInt32(below.count + (groups ? interior.count : 0))
            case .content:
                effects = below + (groups ? interior : [])
                blend.content = UInt32(effects.count)
                blend.flags |= 8
            case .effects(let colors):
                effects = below + (groups ? [] : interior) + onTop
                blend.content = UInt32(below.count)
                blend.flags |= 4
                blend.startOrigin = Self.vector(colors.origin)
                start = colors
            }
            if start == nil, let paint = geometry.paint {
                start = paint
                blend.startOrigin = Self.vector(paint.origin)
                blend.flags |= 16 | (layer.transparencyShapesLayer ? 0 : 32)
            }
            args.count = UInt32(effects.count)
            // The kernel reads as many effects as `count` says. The buffer needs contents even for none.
            if effects.isEmpty { effects = style.effects }
            textures += [mask?.texture, group?.below.texture, start?.texture].map { $0 ?? geometry.source.texture }
        }
        try run(kernel, compute, size: region.size, textures: textures) { compute in
            try compute.setBytes(&args, length: MemoryLayout<CompositeArguments>.stride, index: 0)
            try effects.withUnsafeBytes { data in
                if let base = data.baseAddress { try compute.setBytes(base, length: data.count, index: 1) }
            }
            compute.setBuffer(curves, offset: 0, index: 2)
            compute.setBuffer(ramp, offset: 0, index: 3)
            if finishes { try compute.setBytes(&blend, length: MemoryLayout<BlendArguments>.stride, index: 7) }
            if let (arguments, buffers, _) = pattern {
                var arguments = arguments
                try compute.setBytes(&arguments, length: MemoryLayout<PatternArguments>.stride, index: 4)
                compute.setBuffer(buffers.first, offset: 0, index: 5)
                compute.setBuffer(buffers.second, offset: 0, index: 6)
            }
        }
    }

    private func run(_ name: String, _ compute: FrameComputeEncoder, size: IntSize,
                     textures: [any MTLTexture], bindings: ((FrameComputeEncoder) throws -> Void)? = nil) throws {
        let pipeline = try context.computePipeline(name)
        compute.setComputePipelineState(pipeline)
        for (index, texture) in textures.enumerated() { compute.setTexture(texture, index: index) }
        try bindings?(compute)
        dispatch(compute, pipeline: pipeline, size: size)
        compute.textureBarrier()
    }

    private func blurMatte(_ matte: any MTLTexture, size: IntSize, radius: Float, footprint: IntRect? = nil,
                           triangular: Bool = false, compute: FrameComputeEncoder) throws {
        guard radius > 0 else { return }
        let taps = filterTaps(BlurKey(radius: radius, triangular: triangular))
        let horizontal = try temporary(size, format: matteFormat, slot: .horizontal)
        var count = Int32(taps.count)
        let bounds = IntRect(size: size)
        let vertical = footprint?.intersection(bounds) ?? bounds
        // The horizontal pass produces the columns and the vertical halo read by the second pass.
        let horizontalRegion = vertical.insetBy(dx: 0, dy: -Int(ceil(radius))).intersection(bounds)
        // After the horizontal pass's texture barrier, the vertical pass can overwrite the original matte.
        for (input, target, direction, rect) in [(matte, horizontal, SIMD2<Float>(1, 0), horizontalRegion),
                                                 (horizontal, matte, SIMD2<Float>(0, 1), vertical)] {
            var axis = direction
            var origin = Self.vector(rect.origin)
            try run("chroma_style_blur", compute, size: rect.size, textures: [input, target]) { encoder in
                try encoder.setBytes(&axis, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
                try taps.withUnsafeBytes { data in
                    if let base = data.baseAddress { try encoder.setBytes(base, length: data.count, index: 1) }
                }
                try encoder.setBytes(&count, length: MemoryLayout<Int32>.stride, index: 2)
                try encoder.setBytes(&origin, length: MemoryLayout<SIMD2<Int32>>.stride, index: 3)
            }
        }
    }

    private func filterTaps(_ key: BlurKey) -> [SIMD2<Float>] {
        if let cached = blurTaps[key] { return cached }
        let radius = key.radius
        // Pair neighboring taps for linear sampling. For unusually large
        // radii, sample a coarser grid with the same finite support.
        let extent = Int(ceil(radius))
        let step = max(1, (extent + 127) / 128)
        let sigma = max(0.25, radius / 3)
        func weight(_ distance: Int) -> Float {
            if key.triangular { return max(0, 1 - Float(distance) / radius) }
            let x = Float(distance) / sigma
            return exp(-0.5 * x * x)
        }
        var taps = [SIMD2<Float>(0, 1)]
        for i in stride(from: step, through: extent, by: 2 * step) {
            let a = weight(i), b = i + step <= extent ? weight(i + step) : 0
            if a + b == 0 { continue }
            let offset = step == 1 ? Float(i) + b / (a + b) : Float(i)
            taps.append(SIMD2(offset, step == 1 ? a + b : a))
            if step > 1 && b > 0 { taps.append(SIMD2(Float(i + step), b)) }
        }
        let normalization = 2 * taps.dropFirst().reduce(Float(0)) { $0 + $1.y } + 1
        taps = taps.map { SIMD2($0.x, $0.y / normalization) }
        blurTaps[key] = taps
        return taps
    }

    private func temporary(_ size: IntSize, format: MTLPixelFormat, slot: ScratchSlot) throws -> any MTLTexture {
        let key = ScratchKey(size: size, format: format, slot: slot)
        if let existing = scratch[key] { return existing }
        let texture = try makeTexture(size, format: format, usage: .scratch)
        capture?.scratchTextureBytes += texture.allocatedSize
        scratch[key] = texture
        return texture
    }

    private func makeTexture(_ size: IntSize, format: MTLPixelFormat, slices: Int? = nil,
                             usage: DisplayHeapPool.Usage = .display) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size.width,
                                                                   height: size.height, mipmapped: false)
        if let slices {
            descriptor.textureType = .type2DArray
            descriptor.arrayLength = slices
        }
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        let output: (any MTLTexture)?
        if case .metal4 = command { output = context.makeDisplayTexture(descriptor, usage: usage) }
        else { output = context.device.makeTexture(descriptor: descriptor) }
        guard let texture = output else {
            throw RenderError.textureAllocation(size)
        }
        return texture
    }

    private func buffer<T>(_ values: [T]) throws -> any MTLBuffer {
        try values.withUnsafeBytes { data in
            guard let base = data.baseAddress else { throw RenderError.commandFailure("Layer style lookup table is empty.") }
            let buffer: (any MTLBuffer)?
            if case .metal4 = command { buffer = context.makeDisplayBuffer(bytes: base, length: data.count) }
            else { buffer = context.device.makeBuffer(bytes: base, length: data.count) }
            guard let result = buffer else {
                throw RenderError.commandFailure("Could not allocate a layer style lookup table.")
            }
            return result
        }
    }

    private static func vector(_ point: IntPoint) -> SIMD2<Int32> {
        SIMD2(Int32(clamping: point.x), Int32(clamping: point.y))
    }

    private static func vector(_ rect: IntRect) -> SIMD4<Float> {
        SIMD4(Float(rect.x), Float(rect.y), Float(rect.width), Float(rect.height))
    }
}
