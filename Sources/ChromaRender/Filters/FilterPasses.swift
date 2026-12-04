import ChromaCore
import Foundation
import Metal

final class FilterTextures {
    enum Slot: Hashable { case input, output, reduced(Int), horizontal, blurred, mosaic }
    private var slots: [Slot: any MTLTexture] = [:]
    private var sourceSize = IntSize.zero
    private var sourceFormat: MTLPixelFormat = .invalid
    private var exactInput: (any MTLBuffer)?
    private var exactOutput: (any MTLBuffer)?
    private var exactOffset: (any MTLBuffer)?
    private var maskInput: (any MTLBuffer)?
    private var maskOutput: (any MTLBuffer)?

    func exactWords(for rect: IntRect, context: MetalContext, result: Bool = false) throws -> any MTLBuffer {
        let count = rect.area * MemoryLayout<SIMD4<UInt16>>.stride
        if let buffer = result ? exactOutput : exactInput, buffer.length >= count { return buffer }
        guard let buffer = context.device.makeBuffer(length: count, options: .storageModeShared) else {
            throw FilterError.gpu("Couldn’t allocate exact 16-bit filter samples.")
        }
        if result { exactOutput = buffer } else { exactInput = buffer }
        return buffer
    }

    func exactOffsetWords(for rect: IntRect, context: MetalContext) throws -> any MTLBuffer {
        let count = rect.area * MemoryLayout<SIMD4<UInt16>>.stride
        if let exactOffset, exactOffset.length >= count { return exactOffset }
        guard let buffer = context.device.makeBuffer(length: count, options: .storageModeShared) else {
            throw FilterError.gpu("Couldn’t allocate exact 16-bit Offset samples.")
        }
        exactOffset = buffer
        return buffer
    }

    func maskBytes(for rect: IntRect, context: MetalContext, result: Bool = false) throws -> any MTLBuffer {
        if let buffer = result ? maskOutput : maskInput, buffer.length >= rect.area { return buffer }
        guard let buffer = context.device.makeBuffer(length: rect.area, options: .storageModeShared) else {
            throw FilterError.gpu("Couldn’t allocate mask filter samples.")
        }
        if result { maskOutput = buffer } else { maskInput = buffer }
        return buffer
    }

    func get(_ size: IntSize, slot: Slot, context: MetalContext, format: MTLPixelFormat) throws -> any MTLTexture {
        if slot == .input && (size != sourceSize || format != sourceFormat) {
            sourceSize = size
            sourceFormat = format
            slots.removeAll(keepingCapacity: true)
        }
        if let texture = slots[slot], texture.width == size.width, texture.height == size.height, texture.pixelFormat == format { return texture }
        guard size.width <= FilterTiles.textureLimit, size.height <= FilterTiles.textureLimit else { throw RenderError.textureAllocation(size) }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size.width,
                                                                  height: size.height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = slot == .input || slot == .output ? .shared : .private
        guard let texture = context.device.makeTexture(descriptor: descriptor) else { throw RenderError.textureAllocation(size) }
        slots[slot] = texture
        return texture
    }
}

// Mirrors FilterArguments in Metal. Coordinate vectors are in document pixels.
struct FilterArguments {
    var values: SIMD4<Float> = .zero
    var foreground: SIMD4<Float> = .zero
    var background: SIMD4<Float> = .zero
    var geometry: SIMD4<Int32> = .zero // read rect origin x/y, canvas width/height
    var options: SIMD4<Int32> = .zero // operation, integer x/y, seed or wrap flag
}

enum FilterOperation: Int32 {
    case motion, radial, surface, sharpen, noise, median, reduceNoise, halftone
    case emboss, edges, solarize, oil, twirl, pinch, spherize, ripple, wave, clouds, vignette, offset
}

struct FilterFrame {
    let context: MetalContext
    let command: any MTLCommandBuffer
    let textures: FilterTextures
    var format: MTLPixelFormat = .rgba16Float

    func texture(_ size: IntSize, slot: FilterTextures.Slot) throws -> any MTLTexture {
        try textures.get(size, slot: slot, context: context, format: format)
    }

    func complete() throws {
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else {
            throw FilterError.gpu(command.error?.localizedDescription ?? "The command buffer did not complete.")
        }
    }

    func run(_ filter: Filter, input: any MTLTexture, origin: IntPoint, canvas: IntSize, domain: IntSize,
             precise: Bool = false, range: AdjustmentMath.Range = .bounded) throws -> any MTLTexture {
        let extended = range == .unbounded
        let size = IntSize(width: input.width, height: input.height)
        var args = FilterArguments()
        args.geometry = SIMD4(Int32(clamping: origin.x), Int32(clamping: origin.y),
                              Int32(clamping: canvas.width), Int32(clamping: canvas.height))
        let operation: FilterOperation
        var motionOffsets: [SIMD4<Float>] = []
        switch filter {
        case .gaussianBlur(let radius):
            return try gaussian(radius: radius, scale: filter.gaussianScale, input: input, domain: domain,
                                mode: 0, preciseTaps: precise || extended, extended: extended)
        case .unsharpMask(let amount, let radius, let threshold):
            guard amount > 0 else { return input }
            return try gaussian(radius: radius, scale: filter.gaussianScale, input: input, domain: domain,
                                mode: 1, amount: amount / 100, threshold: threshold / 255, preciseTaps: precise || extended, extended: extended)
        case .highPass(let radius):
            return try gaussian(radius: radius, scale: filter.gaussianScale, input: input, domain: domain,
                                mode: 2, preciseTaps: precise || extended, extended: extended)
        case .boxBlur(let radius):
            return try box(radius: Int(radius.rounded()), input: input, precise: precise || extended, extended: extended)
        case .minimum(let radius):
            return try morphology(radius: Int(radius.rounded()), maximum: false, input: input)
        case .maximum(let radius):
            return try morphology(radius: Int(radius.rounded()), maximum: true, input: input)
        case .motionBlur(let angle, let distance):
            guard distance > 0 else { return input }
            operation = .motion
            let radians = angle * (.pi / 180)
            args.values = SIMD4(cos(radians) * distance, sin(radians) * distance, distance, 0)
            if precise || extended {
                let count = clamp(Int(ceil(distance)) + 1, 2, 128)
                let radians = Double(angle) * (.pi / 180)
                let x = cos(radians) * Double(distance), y = sin(radians) * Double(distance)
                motionOffsets = (0..<count).map { index in
                    let t = (Double(index) + 0.5) / Double(count) - 0.5
                    let dx = x.isFinite ? x * t : 0, dy = y.isFinite ? y * t : 0
                    let ix = floor(dx), iy = floor(dy)
                    return SIMD4(Float(ix), Float(iy), Float(dx - ix), Float(dy - iy))
                }
                args.values.w = Float(count)
            }
        case .radialBlur(let amount, let zoom, let center):
            guard amount != 0 else { return input }
            operation = .radial
            args.values = SIMD4(clamp(amount, -100, 100) / 100, zoom ? 1 : 0, Float(center.x), Float(center.y))
        case .surfaceBlur(let radius, let threshold):
            guard radius >= 1, threshold > 0 else { return input }
            operation = .surface
            args.values = SIMD4(radius, threshold / 255, 0, 0)
        case .sharpen:
            operation = .sharpen
        case .addNoise(let amount, let gaussian, let monochromatic, let seed):
            guard amount > 0 else { return input }
            operation = .noise
            args.values = SIMD4(clamp(amount, 0, 400) / 100, gaussian ? 1 : 0, monochromatic ? 1 : 0, 0)
            args.options.w = Int32(bitPattern: seed)
        case .median(let radius):
            guard radius >= 1 else { return input }
            operation = .median
            args.values.x = radius.rounded(.down)
        case .reduceNoise(let strength, let preserveDetails):
            guard strength > 0 else { return input }
            operation = .reduceNoise
            args.values = SIMD4(clamp(strength, 0, 10) / 10, clamp(preserveDetails, 0, 100) / 100, 0, 0)
        case .mosaic(let cellSize):
            return try mosaic(cellSize: cellSize, origin: origin, input: input, precise: precise || extended)
        case .colorHalftone(let maxRadius):
            guard maxRadius > 0 else { return input }
            operation = .halftone
            args.values.x = max(1, maxRadius)
        case .emboss(let angle, let height, let amount):
            operation = .emboss
            let radians = angle * (.pi / 180)
            args.values = SIMD4(cos(radians) * height, sin(radians) * height, amount / 100, 0)
            if precise {
                let angle = Double(angle) * (.pi / 180)
                let x = cos(angle) * Double(height), y = sin(angle) * Double(height)
                let ix = x.isFinite ? Int32(x.rounded(.towardZero)) : 0
                let iy = y.isFinite ? Int32(y.rounded(.towardZero)) : 0
                args.options.y = ix
                args.options.z = iy
                args.values.x = x.isFinite ? Float(x - Double(ix)) : 0
                args.values.y = y.isFinite ? Float(y - Double(iy)) : 0
            }
        case .findEdges:
            operation = .edges
        case .solarize:
            operation = .solarize
        case .oilPaint(let stylization, let cleanliness):
            guard stylization >= 1 else { return input }
            operation = .oil
            args.values = SIMD4(stylization.rounded(.down), clamp(cleanliness, 0, 10) / 10, 0, 0)
        case .twirl(let angle):
            guard angle != 0 else { return input }
            operation = .twirl
            args.values.x = angle * (.pi / 180)
        case .pinch(let amount):
            guard amount != 0 else { return input }
            operation = .pinch
            args.values.x = clamp(amount, -100, 100) / 100
        case .spherize(let amount):
            guard amount != 0 else { return input }
            operation = .spherize
            args.values.x = clamp(amount, -100, 100) / 100
        case .ripple(let amount, let size):
            guard amount != 0 else { return input }
            if precise || extended {
                return try displace(input: input, origin: origin, wavelength: Double(clamp(size, 1, 3)) * 8,
                                    amplitude: Double(amount) * 0.03, inBothAxes: true)
            }
            operation = .ripple
            args.values = SIMD4(amount / 100, clamp(size, 1, 3), 0, 0)
        case .wave(let wavelength, let amplitude):
            guard amplitude != 0 else { return input }
            if precise || extended {
                return try displace(input: input, origin: origin, wavelength: max(Double(wavelength), 1),
                                    amplitude: Double(amplitude), inBothAxes: false)
            }
            operation = .wave
            args.values = SIMD4(max(wavelength, 1), amplitude, 0, 0)
        case .clouds(let foreground, let background, let seed):
            operation = .clouds
            args.foreground = foreground.premultiplied
            args.background = background.premultiplied
            args.options.w = Int32(bitPattern: seed)
        case .vignette(let amount, let midpoint, let feather):
            guard amount != 0 else { return input }
            operation = .vignette
            args.values = SIMD4(clamp(amount, -100, 100) / 100, clamp(midpoint, 0, 100) / 100, clamp(feather, 0, 100) / 100, 0)
        case .offset(let dx, let dy, let wrap):
            guard dx != 0 || dy != 0 else { return input }
            operation = .offset
            args.options.y = Int32(clamp(wrap ? dx % canvas.width : dx, -1_000_000_000, 1_000_000_000))
            args.options.z = Int32(clamp(wrap ? dy % canvas.height : dy, -1_000_000_000, 1_000_000_000))
            args.options.w = wrap ? 1 : 0
        }
        args.options.x = operation.rawValue
        let output = try texture(size, slot: .output)
        let kernel = extended ? "chroma_filter_float32" : (precise ? "chroma_filter_exact16" : "chroma_filter")
        try pass(kernel, input, output) { encoder in
            encoder.setBytes(&args, length: MemoryLayout<FilterArguments>.stride, index: 0)
            if precise || extended {
                if motionOffsets.isEmpty { motionOffsets = [.zero] }
                motionOffsets.withUnsafeBytes { bytes in
                    if let base = bytes.baseAddress { encoder.setBytes(base, length: bytes.count, index: 1) }
                }
            }
        }
        return output
    }

    private func pass(_ kernel: String, _ input: any MTLTexture, _ output: any MTLTexture,
                      _ bind: (any MTLComputeCommandEncoder) -> Void = { _ in }) throws {
        try context.encodeFilterGrid(kernel, on: command, width: output.width, height: output.height) {
            $0.setTexture(input, index: 0)
            $0.setTexture(output, index: 1)
            bind($0)
        }
    }

    private func displace(input: any MTLTexture, origin: IntPoint, wavelength: Double,
                          amplitude: Double, inBothAxes: Bool) throws -> any MTLTexture {
        guard wavelength.isFinite, amplitude.isFinite else { throw FilterError.notEditable("Invalid distortion settings.") }
        let size = IntSize(width: input.width, height: input.height)
        let output = try texture(size, slot: .output)
        let offsets = filterDisplacementOffsets(output: IntRect(origin: origin, size: size), sourceSize: size,
                                                wavelength: wavelength, amplitude: amplitude, inBothAxes: inBothAxes)
        let buffer = offsets.withUnsafeBytes { bytes in
            bytes.baseAddress.flatMap { context.device.makeBuffer(bytes: $0, length: bytes.count, options: .storageModeShared) }
        }
        guard let buffer else { throw FilterError.gpu("Couldn’t allocate distortion offsets.") }
        try pass("chroma_displace_exact16", input, output) {
            var rowOffsets: UInt32 = inBothAxes ? UInt32(size.width) : 0
            $0.setBuffer(buffer, offset: 0, index: 0)
            $0.setBytes(&rowOffsets, length: MemoryLayout.size(ofValue: rowOffsets), index: 1)
        }
        return output
    }

    private func gaussian(radius: Float, scale requestedScale: Int, input: any MTLTexture, domain: IntSize, mode: UInt32,
                          amount: Float = 0, threshold: Float = 0, preciseTaps: Bool = false, extended: Bool = false) throws -> any MTLTexture {
        if radius < 0.1 && mode != 2 { return input }
        // For a broad blur on a small image, the edge pixels carry much of the weight.
        // Keep them exact and collapse the off-image taps into a single weighted edge read.
        let diameter = max(domain.width, domain.height)
        let direct = diameter <= 256 && radius > Float(diameter) * 0.25 && requestedScale > 1
        let scale = direct ? 1 : requestedScale
        let fullSize = IntSize(width: input.width, height: input.height)
        var source = input
        var size = fullSize
        var level = 1
        while level < scale {
            size = IntSize(width: (size.width + 1) / 2, height: (size.height + 1) / 2)
            let smaller = try texture(size, slot: .reduced(level))
            try pass("chroma_reduce_half", source, smaller)
            source = smaller
            level *= 2
        }

        let output = try texture(fullSize, slot: .output)
        var blurred = source
        if radius >= 0.1 {
            // Box prefilter and linear reconstruction contribute to the final variance.
            let s = Float(scale)
            let pyramidVariance = scale == 1 ? 0 : (s * s - 1) / 12 + (s * s) / 6
            let sigma = sqrt(max(radius * radius - pyramidVariance, 0.01)) / s
            let extent = scale == 1 ? Int(ceil(3 * sigma)) : max(1, Int(floor(3 * sigma - 1)))
            let intermediate = try texture(size, slot: .horizontal)
            blurred = scale == 1 && mode == 0 ? output : try texture(size, slot: .blurred)
            if direct || preciseTaps {
                let weights = try gaussianWeightsWithPrefix(sigma: sigma, extent: extent)
                for (vertical, source, destination) in [(false, source, intermediate), (true, intermediate, blurred)] {
                    try pass("chroma_gaussian_long_axis", source, destination) {
                        var args = SIMD2(UInt32(extent), vertical ? 1 : 0)
                        $0.setBuffer(weights, offset: 0, index: 0)
                        $0.setBytes(&args, length: MemoryLayout.size(ofValue: args), index: 1)
                    }
                }
            } else {
                let taps = gaussianTaps(sigma: sigma, extent: extent)
                try gaussianAxis(source, intermediate, taps: taps, direction: SIMD2(1, 0))
                try gaussianAxis(intermediate, blurred, taps: taps, direction: SIMD2(0, 1))
            }
        }
        if scale == 1 && mode == 0 { return output }
        try pass(extended ? "chroma_blur_result_float32" : "chroma_blur_result", input, output) { encoder in
            var args = SIMD4(Float(scale), Float(mode), amount, threshold)
            encoder.setTexture(blurred, index: 2)
            encoder.setBytes(&args, length: MemoryLayout.size(ofValue: args), index: 0)
        }
        return output
    }

    private func gaussianWeightsWithPrefix(sigma: Float, extent: Int) throws -> any MTLBuffer {
        let weights = (0...extent).map { i -> Double in
            let x = Double(i) / Double(sigma)
            return exp(-0.5 * x * x)
        }
        let total = 1 + 2 * weights.dropFirst().reduce(0, +)
        var prefix: Double = 0
        var rows = [SIMD2(Float(1 / total), 0)]
        for weight in weights.dropFirst() {
            prefix += weight
            rows.append(SIMD2(Float(weight / total), Float(prefix / total)))
        }
        let buffer = rows.withUnsafeBytes { bytes -> (any MTLBuffer)? in
            guard let address = bytes.baseAddress else { return nil }
            return context.device.makeBuffer(bytes: address, length: bytes.count, options: .storageModeShared)
        }
        guard let buffer else { throw FilterError.gpu("Couldn’t allocate Gaussian weights.") }
        return buffer
    }

    // Combine adjacent discrete weights into one bilinear texture fetch on either side.
    private func gaussianTaps(sigma: Float, extent: Int) -> [SIMD2<Float>] {
        let weights = (0...extent).map { i -> Float in
            let x = Float(i) / sigma
            return exp(-0.5 * x * x)
        }
        let normalization = 1 + 2 * weights.dropFirst().reduce(0, +)
        var taps = [SIMD2<Float>(0, 1 / normalization)]
        for i in stride(from: 1, through: extent, by: 2) {
            let a = weights[i], b = i < extent ? weights[i + 1] : 0
            if a + b > 0 { taps.append(SIMD2(Float(i) + b / (a + b), (a + b) / normalization)) }
        }
        return taps
    }

    private func gaussianAxis(_ input: any MTLTexture, _ output: any MTLTexture, taps: [SIMD2<Float>],
                              direction: SIMD2<UInt32>) throws {
        try pass("chroma_gaussian_axis", input, output) { encoder in
            var args = SIMD4(direction.x, direction.y, UInt32(taps.count), 0)
            taps.withUnsafeBytes { bytes in
                if let address = bytes.baseAddress { encoder.setBytes(address, length: bytes.count, index: 0) }
            }
            encoder.setBytes(&args, length: MemoryLayout.size(ofValue: args), index: 1)
        }
    }

    private func box(radius: Int, input: any MTLTexture, precise: Bool, extended: Bool) throws -> any MTLTexture {
        guard radius > 0 else { return input }
        let size = IntSize(width: input.width, height: input.height)
        let horizontal = try texture(size, slot: .horizontal)
        let output = try texture(size, slot: .output)
        for (vertical, source, destination) in [(false, input, horizontal), (true, horizontal, output)] {
            let length = vertical ? size.height : size.width
            let lines = vertical ? size.width : size.height
            try context.encodeFilterGrid("chroma_box_axis", on: command, width: (length + 63) / 64, height: lines) {
                var args = SIMD4(Int32(radius), Int32(length), vertical ? 1 : 0, (precise ? 1 : 0) | (extended ? 2 : 0))
                $0.setTexture(source, index: 0)
                $0.setTexture(destination, index: 1)
                $0.setBytes(&args, length: MemoryLayout.size(ofValue: args), index: 0)
            }
        }
        return output
    }

    private func morphology(radius: Int, maximum: Bool, input: any MTLTexture) throws -> any MTLTexture {
        guard radius > 0 else { return input }
        let size = IntSize(width: input.width, height: input.height)
        let horizontal = try texture(size, slot: .horizontal)
        let output = try texture(size, slot: .output)
        for (vertical, source, destination) in [(false, input, horizontal), (true, horizontal, output)] {
            try pass("chroma_morphology_axis", source, destination) {
                var args = SIMD4(Int32(radius), vertical ? 1 : 0, maximum ? 1 : 0, 0)
                $0.setBytes(&args, length: MemoryLayout.size(ofValue: args), index: 0)
            }
        }
        return output
    }

    private func mosaic(cellSize: Int, origin: IntPoint, input: any MTLTexture, precise: Bool) throws -> any MTLTexture {
        guard cellSize > 1 else { return input }
        let x = origin.x - floorDiv(origin.x, cellSize) * cellSize
        let y = origin.y - floorDiv(origin.y, cellSize) * cellSize
        let grid = IntSize(width: (input.width + x + cellSize - 1) / cellSize,
                           height: (input.height + y + cellSize - 1) / cellSize)
        let cells = try texture(grid, slot: .mosaic)
        let output = try texture(IntSize(width: input.width, height: input.height), slot: .output)
        var args = SIMD4(Int32(x), Int32(y), Int32(cellSize), precise ? 1 : 0)
        try pass("chroma_mosaic_cells", input, cells) {
            $0.setBytes(&args, length: MemoryLayout.size(ofValue: args), index: 0)
        }
        try pass("chroma_mosaic_expand", cells, output) {
            $0.setBytes(&args, length: MemoryLayout.size(ofValue: args), index: 0)
        }
        return output
    }

    func histogram(_ source: any MTLTexture) throws -> Histogram {
        let bins = try context.encodeHistogram(source, command: .legacy(command))
        try complete()
        return readHistogram(bins)
    }
}

extension MetalContext {
    func encodeHistogram(_ source: any MTLTexture, command: FrameCommand) throws -> any MTLBuffer {
        let byteCount = 4 * 256 * MemoryLayout<UInt32>.stride
        guard let bins = device.makeBuffer(length: byteCount, options: .storageModeShared),
              let clear = command.makeBlitCommandEncoder() else { throw FilterError.gpu("Couldn’t allocate histogram bins.") }
        clear.fill(buffer: bins, range: 0..<byteCount, value: 0)
        clear.endEncoding()
        let pipeline = try computePipeline("chroma_histogram")
        guard let encoder = command.makeComputeCommandEncoder() else { throw FilterError.gpu("Couldn’t encode the histogram.") }
        let threads = 256
        let samplesPerThread = 16
        let groups = (source.width * source.height + threads * samplesPerThread - 1) / (threads * samplesPerThread)
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setBuffer(bins, offset: 0, index: 0)
        encoder.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
        encoder.endEncoding()
        return bins
    }
}

func readHistogram(_ bins: any MTLBuffer) -> Histogram {
    let counts = UnsafeBufferPointer(start: bins.contents().assumingMemoryBound(to: UInt32.self), count: 4 * 256)
    let luminosity = Array(counts[768..<1024])
    return Histogram(red: Array(counts[0..<256]), green: Array(counts[256..<512]), blue: Array(counts[512..<768]),
                     luminosity: luminosity, pixelCount: luminosity.reduce(0) { $0 + Int($1) })
}


private func filterDisplacementOffsets(output: IntRect, sourceSize: IntSize, wavelength: Double,
                                       amplitude: Double, inBothAxes: Bool) -> [SIMD2<Float>] {
    // Compute phase in document coordinates at Double precision, then store the integer
    // and fractional displacement separately. More distant coordinates don't lose subpixels.
    func offset(_ coordinate: Int, limit: Int) -> SIMD2<Float> {
        let phase = (Double(coordinate) + 0.5).truncatingRemainder(dividingBy: wavelength) * (2 * .pi / wavelength)
        let shift = clamp(sin(phase) * amplitude, -Double(limit), Double(limit))
        let whole = floor(shift)
        return SIMD2(Float(whole), Float(shift - whole))
    }
    var offsets = (output.minX..<output.maxX).map { offset($0, limit: sourceSize.height) }
    if inBothAxes { offsets.append(contentsOf: (output.minY..<output.maxY).map { offset($0, limit: sourceSize.width) }) }
    return offsets
}

struct SplitFilterSampling {
    private let arguments: FilterArguments
    private let kernel: String
    private let displacement: (wavelength: Double, amplitude: Double, bothAxes: Bool)?

    init?(_ filter: Filter, source: IntRect, canvas: IntSize, exact: Bool, extended: Bool, outside: SIMD4<Float>) {
        var args = FilterArguments()
        args.geometry = SIMD4(Int32(clamping: source.x), Int32(clamping: source.y),
                              Int32(clamping: canvas.width), Int32(clamping: canvas.height))
        args.background = outside
        var displacement: (Double, Double, Bool)?
        let operation: FilterOperation
        switch filter {
        case .radialBlur(let amount, let zoom, let center):
            guard amount.isFinite, amount != 0,
                  (Float(center.x) * Float(canvas.width)).isFinite,
                  (Float(center.y) * Float(canvas.height)).isFinite else { return nil }
            operation = .radial
            args.values = SIMD4(clamp(amount, -100, 100) / 100, zoom ? 1 : 0, Float(center.x), Float(center.y))
        case .twirl(let angle):
            guard angle.isFinite, angle != 0 else { return nil }
            operation = .twirl
            args.values.x = angle * (.pi / 180)
        case .pinch(let amount), .spherize(let amount):
            guard amount.isFinite, amount != 0 else { return nil }
            operation = filter.kind == .pinch ? .pinch : .spherize
            args.values.x = clamp(amount, -100, 100) / 100
        case .ripple(let amount, let size):
            guard amount.isFinite, amount != 0, size.isFinite else { return nil }
            operation = .ripple
            args.values = SIMD4(amount / 100, clamp(size, 1, 3), 0, 0)
            if exact || extended { displacement = (Double(args.values.y) * 8, Double(amount) * 0.03, true) }
        case .wave(let wavelength, let amplitude):
            guard wavelength.isFinite, amplitude.isFinite, amplitude != 0 else { return nil }
            operation = .wave
            args.values = SIMD4(max(wavelength, 1), amplitude, 0, 0)
            if exact || extended { displacement = (Double(args.values.x), Double(amplitude), false) }
        case .offset(let dx, let dy, let wrap):
            let shift = FilterEngine.filterOffset(dx: dx, dy: dy, wrap: wrap, canvas: IntRect(size: canvas))
            guard shift != .zero else { return nil }
            operation = .offset
            args.options.y = Int32(shift.x)
            args.options.z = Int32(shift.y)
            args.options.w = wrap ? 1 : 0
        default:
            return nil
        }
        args.options.x = operation.rawValue
        self.arguments = args
        kernel = exact ? "chroma_filter_split_exact16" : (extended ? "chroma_filter_split_float32" : "chroma_filter_split")
        self.displacement = displacement
    }

    func render(_ source: SplitFilterSource, output: IntRect, frame: FilterFrame) throws -> any MTLTexture {
        let target = try frame.texture(output.size, slot: .output)
        var args = arguments
        var layout = source.layout
        let local = output.origin - source.rect.origin
        var region = SIMD4(Int32(local.x), Int32(local.y), Int32(source.rect.width), Int32(source.rect.height))
        let offsets: any MTLBuffer
        if let displacement {
            let values = filterDisplacementOffsets(output: output, sourceSize: source.rect.size, wavelength: displacement.wavelength,
                                                   amplitude: displacement.amplitude, inBothAxes: displacement.bothAxes)
            guard let buffer = values.withUnsafeBytes({ bytes in
                frame.context.device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
            }) else { throw FilterError.gpu("Couldn’t allocate distortion offsets.") }
            offsets = buffer
            args.options.w = Int32(output.width)
        } else {
            offsets = source.table
        }

        try frame.context.encodeFilterGrid(kernel, on: frame.command, width: output.width, height: output.height) {
            $0.setTexture(source.texture, index: 0)
            $0.setTexture(target, index: 1)
            $0.setBytes(&args, length: MemoryLayout<FilterArguments>.stride, index: 0)
            $0.setBytes(&region, length: MemoryLayout.size(ofValue: region), index: 1)
            $0.setBytes(&layout, length: MemoryLayout.size(ofValue: layout), index: 2)
            $0.setBuffer(source.table, offset: 0, index: 3)
            $0.setBuffer(offsets, offset: 0, index: 4)
        }
        return target
    }
}
