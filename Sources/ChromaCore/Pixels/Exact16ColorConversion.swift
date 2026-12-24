import PrismColorApple
import PrismColorCore
import simd

/// PrismColor takes tightly packed color samples. Tile alpha is never passed to the transform.
struct Exact16ColorConversion {
    enum Transform {
        case device(ColorConversion)
        case lab(LabProjection)

        var inputChannels: Int {
            switch self {
            case .device(let conversion): conversion.inputChannels
            case .lab(let projection): projection.toLab.inputChannels
            }
        }

        var outputChannels: Int {
            switch self {
            case .device(let conversion): conversion.outputChannels
            case .lab(let projection): projection.fromLab.outputChannels
            }
        }

    }

    let transform: Transform
    var linearReference: ICCConversion? = nil

    init(transform: Transform) { self.transform = transform }

    init(transform: ColorConversion) { self.transform = .device(transform) }

    static func transfer(from source: WorkingColorProfile, to destination: WorkingColorProfile,
                         format: PixelFormat, settings: InkConversionSettings) throws -> Self {
        let transform = try ColorConversion.make(from: source.apple, to: destination.apple,
                                                 options: settings.options(separatingRGB: false))
        var result = Self(transform: transform)
        if format == .rgba32f, destination.icc.colorModel == .rgb, case .linear = destination.icc.representation,
           case .owned(let policy) = transform.route {
            // The packed ICC device conversion bounds destination codes. An RGB linear
            // destination stores the pre-shaper result directly, including out-of-gamut values.
            result.linearReference = try ICCConversion(from: source.icc, to: destination.icc, intent: settings.intent,
                                                       policy: policy, compensateBlack: settings.compensateBlack)
        }
        return result
    }

    static func makeTransform(from source: WorkingColorProfile, to destination: WorkingColorProfile,
                              intent: RenderingIntent, compensateBlack: Bool) throws -> ColorConversion {
        let options = ConversionOptions(intent: intent, blackPoint: compensateBlack ? .iso18619 : .off,
                                        policy: .chroma)
        let route = try ColorConversion.preflight(from: source.icc, to: destination.icc, options: options)
        if case .colorSyncFallback(let reason) = route {
            throw ColorError("This color conversion is unavailable. \(reason)")
        }
        return try ColorConversion.make(from: source.apple, to: destination.apple, options: options)
    }

    func convert(_ tile: Tile, to format: PixelFormat) throws -> Tile {
        let inputCount = transform.inputChannels
        let outputCount = transform.outputChannels
        let uniform = tile.uniformPixelBits != nil
        let count = uniform ? 1 : Tile.size * Tile.size

        return try tile.withUnsafeBytes { bytes in
            guard let source = bytes.baseAddress else { return tile }
            if tile.format == .rgba16u, tile.uniformPixelBits == 0 {
                return format == tile.format ? tile : Tile(format: format)
            }

            func evaluate<Sample>(_ packed: [Sample], from precision: SampleLayout.Precision) throws -> ConvertedColor {
                let conversion: ColorConversion
                switch transform {
                case .device(let device): conversion = device
                case .lab(let projection):
                    let values: [Float] = packed.withUnsafeBytes { bytes in
                        switch precision {
                        case .uInt8: bytes.bindMemory(to: UInt8.self).map { Float($0) / 255 }
                        case .uInt16: bytes.bindMemory(to: UInt16.self).map { Float($0) / 65535 }
                        case .float32: Array(bytes.bindMemory(to: Float.self))
                        }
                    }
                    let output = try projection.convert(values)
                    switch format {
                    case .rgba8: return .bytes(output.map { UInt8((clamp($0, 0, 1) * 255).rounded()) })
                    case .rgba16u: return .words(output.map(Exact16.quantize))
                    case .rgba16f, .rgba32f: return .floats(output)
                    }
                }
                let layout = conversion.inputLayout(precision: precision)
                func output<T>(_ zero: T, _ precision: SampleLayout.Precision) throws -> [T] {
                    var result = [T](repeating: zero, count: count * outputCount)
                    try packed.withUnsafeBytes { input in
                        try result.withUnsafeMutableBytes {
                            try conversion.convert(input, layout: layout, into: $0, precision: precision)
                        }
                    }
                    return result
                }
                switch format {
                case .rgba8: return .bytes(try output(UInt8(0), .uInt8))
                case .rgba16u: return .words(try output(UInt16(0), .uInt16))
                case .rgba16f, .rgba32f: return .floats(try output(Float(0), .float32))
                }
            }

            let colors: ConvertedColor
            if let linearReference {
                colors = .floats(try [Float](unsafeUninitializedCapacity: count * 3) { packed, initialized in
                    for i in 0..<count {
                        let color = RGBA(premultiplied: PixelConversion.read(source, at: i, format: tile.format))
                        let linear = try linearReference.linearRGB(SIMD4(Double(color.r), Double(color.g), Double(color.b), 0))
                        for c in 0..<3 { packed[i * 3 + c] = Float(linear[c]) }
                    }
                    initialized = packed.count
                })
            } else {
                switch tile.format {
                case .rgba16u:
                    let words = bytes.bindMemory(to: SIMD4<UInt16>.self)
                    colors = try evaluate(Self.pack(count: count, channels: inputCount) { words[$0][$1] }, from: .uInt16)
                case .rgba8:
                    let words = bytes.bindMemory(to: SIMD4<UInt8>.self)
                    colors = try evaluate(Self.pack(count: count, channels: inputCount) { words[$0][$1] }, from: .uInt8)
                case .rgba16f, .rgba32f:
                    let packed = [Float](unsafeUninitializedCapacity: count * inputCount) { output, initialized in
                        for i in 0..<count {
                            let rgb = RGBA(premultiplied: PixelConversion.read(source, at: i, format: tile.format))
                            output[i * inputCount] = rgb.r
                            if inputCount == 3 {
                                output[i * inputCount + 1] = rgb.g
                                output[i * inputCount + 2] = rgb.b
                            }
                        }
                        initialized = output.count
                    }
                    colors = try evaluate(packed, from: .float32)
                }
            }
            func alpha(_ i: Int) -> UInt16 {
                switch tile.format {
                case .rgba16u: source.load(fromByteOffset: i * 8 + 6, as: UInt16.self)
                case .rgba8: UInt16(source.load(fromByteOffset: i * 4 + 3, as: UInt8.self)) * 257
                case .rgba16f, .rgba32f: Exact16.quantize(PixelConversion.read(source, at: i, format: tile.format).w)
                }
            }
            func isClear(_ i: Int) -> Bool {
                switch tile.format {
                case .rgba16u: source.load(fromByteOffset: i * 8, as: UInt64.self) == 0
                case .rgba8: source.load(fromByteOffset: i * 4, as: UInt32.self) == 0
                case .rgba16f, .rgba32f: PixelConversion.read(source, at: i, format: tile.format).w == 0
                }
            }
            var result = format == tile.format ? tile : Tile(format: format)
            _ = result.editBytes { destination in
                func scatter<T: FixedWidthInteger & SIMDScalar>(_ converted: [T], alpha: (Int) -> T) -> Bool {
                    let pixels = destination.assumingMemoryBound(to: SIMD4<T>.self)
                    func pixel(_ i: Int) -> SIMD4<T> {
                        guard !isClear(i) else { return .zero }
                        let j = i * outputCount
                        return SIMD4(converted[j], converted[j + (outputCount == 1 ? 0 : 1)],
                                     converted[j + outputCount - 1], alpha(i))
                    }
                    if uniform {
                        let value = pixel(0)
                        guard format != tile.format || value != pixels[0] else { return false }
                        pixels.update(repeating: value, count: Tile.size * Tile.size)
                        return true
                    }
                    var changed = false
                    for i in 0..<count {
                        let value = pixel(i)
                        if value != pixels[i] { pixels[i] = value; changed = true }
                    }
                    return changed
                }
                switch colors {
                case .bytes(let values):
                    return scatter(values) { UInt8((UInt32(alpha($0)) + 128) / 257) }
                case .words(let values):
                    return scatter(values, alpha: alpha)
                case .floats(let values):
                    for i in 0..<Tile.size * Tile.size {
                        let sample = uniform ? 0 : i
                        let a = PixelConversion.read(source, at: sample, format: tile.format).w
                        guard a != 0 else { continue }
                        let j = sample * outputCount
                        var rgb = SIMD3(values[j], values[j + (outputCount == 1 ? 0 : 1)], values[j + outputCount - 1])
                        if format != .rgba32f { rgb = simd_clamp(rgb, .zero, SIMD3(repeating: 1)) }
                        PixelConversion.write(SIMD4(rgb * a, a), to: destination, at: i, format: format)
                    }
                    return true
                }
            }
            return result
        }
    }

    static func pack<T>(count: Int, channels: Int, _ sample: (Int, Int) -> T) -> [T] {
        [T](unsafeUninitializedCapacity: count * channels) { output, initialized in
            for i in 0..<count {
                for c in 0..<channels { output[i * channels + c] = sample(i, c) }
            }
            initialized = output.count
        }
    }

    private enum ConvertedColor {
        case bytes([UInt8])
        case words([UInt16])
        case floats([Float])
    }
}


extension RasterContent {
    /// Transfers native raster samples through one packed conversion or a same-profile storage change.
    /// Converting to associated formats clears color under zero coverage.
    package func transferring(from source: WorkingColorProfile, to destination: WorkingColorProfile,
                                     format: PixelFormat, settings: InkConversionSettings) throws -> RasterContent {
        var result = self
        // Only exact storage preserves the source plane outside nontransparent tiles.
        if format != .rgba16u { result.declaredExtent = nil }
        if source.digest == destination.digest {
            result.surface = surface.converted(to: format)
        } else {
            let edit = try Exact16ColorConversion.transfer(from: source, to: destination, format: format, settings: settings)
            var converted = TiledSurface(format: format)
            for (coordinate, source) in surface.tiles {
                try Task.checkCancellation()
                converted.setTile(try edit.convert(source, to: format), at: coordinate)
            }
            result.surface = converted
        }
        return result
    }
}
