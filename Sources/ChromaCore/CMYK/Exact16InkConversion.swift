import PrismColorCore
import simd

extension Tile {
    func separateExact16(to format: CMYKFormat, with transform: InkColorTransform) throws -> CMYKTile {
        try withUnsafeBytes { raw in
            let source = raw.bindMemory(to: SIMD4<UInt16>.self)
            let uniform = uniformPixelBits != nil
            let count = uniform ? 1 : source.count
            if uniform, source[0] == .zero { return CMYKTile(format: format) }
            let packed = Exact16ColorConversion.pack(count: count, channels: transform.sourceChannels) { source[$0][$1] }
            func run<T: FixedWidthInteger & UnsignedInteger & SIMDScalar>(_ type: T.Type) throws -> CMYKTile {
                func alpha(_ index: Int) -> T {
                    let a = source[index].w
                    return T(format == .cmyk16 ? UInt32(a) : (UInt32(a) + 128) / 257)
                }
                var result = CMYKTile(format: format)
                if uniform {
                    var color = SIMD4<T>.zero
                    try packed.withUnsafeBytes { input in
                        try withUnsafeMutableBytes(of: &color) {
                            try transform.convert(input, precision: .uInt16, into: $0, precision: format.precision)
                        }
                    }
                    return CMYKTile(format: format, filledWith: CMYKSample(ink: SIMD4<UInt16>(clamping: color),
                                                                           alpha: UInt16(alpha(0))))
                }
                try result.editPlanes { inks, alphas in
                    try packed.withUnsafeBytes { try transform.convert($0, precision: .uInt16, into: inks, precision: format.precision) }
                    let colors = inks.bindMemory(to: SIMD4<T>.self)
                    let coverage = alphas.bindMemory(to: T.self)
                    for i in source.indices {
                        if source[i] == .zero { colors[i] = .zero }
                        coverage[i] = alpha(i)
                    }
                }
                return result
            }
            switch format {
            case .cmyk8: return try run(UInt8.self)
            case .cmyk16: return try run(UInt16.self)
            }
        }
    }
}

extension CMYKTile {
    func proofExact(to destination: PixelFormat, with transform: InkColorTransform) throws -> Tile {
        try storage.withBytes { raw in
            let ink = UnsafeRawBufferPointer(rebasing: raw.prefix(format.alphaOffset))
            let alpha = UnsafeRawBufferPointer(rebasing: raw.dropFirst(format.alphaOffset))

            func encode<In, Out>(_ input: In.Type, _ output: Out.Type, precision: SampleLayout.Precision) throws -> Tile
            where In: FixedWidthInteger & UnsignedInteger & SIMDScalar, Out: FixedWidthInteger & UnsignedInteger & SIMDScalar {
                let recipes = ink.bindMemory(to: SIMD4<In>.self)
                let coverage = alpha.bindMemory(to: In.self)
                let uniform = recipes.dropFirst().allSatisfy { $0 == recipes[0] }
                let channels = transform.destinationChannels
                let count = uniform ? 1 : recipes.count
                let input = uniform ? UnsafeRawBufferPointer(rebasing: ink.prefix(format.sampleBytes * 4)) : ink
                var colors = [Out](repeating: 0, count: count * channels)
                try colors.withUnsafeMutableBytes {
                    try transform.convert(input, precision: format.precision, into: $0, precision: precision)
                }

                var result = Tile(format: destination)
                result.withMutableBytes { output in
                    let pixels = output.assumingMemoryBound(to: SIMD4<Out>.self)
                    for i in recipes.indices where coverage[i] != 0 || recipes[i] != .zero {
                        let j = uniform ? 0 : i * channels
                        let value = UInt32(coverage[i])
                        let a: Out
                        if In.bitWidth == Out.bitWidth { a = Out(value) }
                        else if Out.bitWidth == 16 { a = Out(value * 257) }
                        else { a = Out((value + 128) / 257) }
                        pixels[i] = SIMD4(colors[j], colors[j + (channels == 1 ? 0 : 1)], colors[j + channels - 1], a)
                    }
                }
                return result
            }

            switch (format, destination) {
            case (.cmyk8, .rgba8): return try encode(UInt8.self, UInt8.self, precision: .uInt8)
            case (.cmyk8, .rgba16u): return try encode(UInt8.self, UInt16.self, precision: .uInt16)
            case (.cmyk16, .rgba8): return try encode(UInt16.self, UInt8.self, precision: .uInt8)
            case (.cmyk16, .rgba16u): return try encode(UInt16.self, UInt16.self, precision: .uInt16)
            default: throw CMYKColorError.invalidTransform
            }
        }
    }
}
