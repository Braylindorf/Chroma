import CoreGraphics
import Foundation
import PrismColorApple
import PrismColorCore
import simd

/// The derived RGB representation of a one-channel ICC profile. Only the gray ICC is persisted.
package final class GrayWorkingSpace: Sendable {
    let carrier: WorkingColorProfile
    private let projection: Transform
    private let fromChrome: Transform
    private let toChrome: Transform

    fileprivate static let colorMatching = ConversionOptions(intent: .relativeColorimetric, blackPoint: .iso18619,
                                                        policy: .chroma)

    private enum Transform: Sendable {
        case owned(ICCConversion)
        case platform(ColorConversion)

        init(from source: AppleProfile, to target: AppleProfile,
             options: ConversionOptions = .init(intent: .relativeColorimetric)) throws {
            do {
                self = .owned(try ICCConversion(from: source.profile, to: target.profile, intent: options.intent,
                                                policy: options.policy ?? .specification,
                                                compensateBlack: options.blackPoint == .iso18619))
            } catch is UnsupportedICCTransform {
                self = .platform(try ColorConversion.make(from: source, to: target, options: options))
            }
        }

        func apply(_ value: SIMD4<Double>, input: Int) throws -> SIMD4<Double> {
            switch self {
            case .owned(let transform): return transform.convert(value)
            case .platform(let transform):
                let result = try transform.convert((0..<input).map { Float(value[$0]) })
                if result.count == 1 { return SIMD4(Double(result[0]), 0, 0, 0) }
                return SIMD4(Double(result[0]), Double(result[1]), Double(result[2]), 0)
            }
        }
    }

    private static let encoding = Result {
        try RGBEncoding(red: Chromaticity(0.64, 0.33), green: Chromaticity(0.30, 0.60),
                        blue: Chromaticity(0.15, 0.06), tone: GrayEncoding(transfer: .gamma(1)))
    }

    private static let linear = Result { () throws -> AppleProfile in
        try AppleProfile(ICCWriter.rgb(encoding.get(), description: "Chroma Linear RGB", copyright: "Chroma"))
    }

    /// A uniform grid of 4097 samples matches the smaller half-float step around mid-gray.
    /// Rounding the light values to UInt16 adds at most half a 16-bit step.
    private static func neutralCurve(of profile: AppleProfile, legacy: CGColorSpace? = nil) throws -> ToneCurve {
        let target = try linear.get()
        let matrix = try encoding.get().toD50
        let count = 4096
        let light: [Double]
        if let legacy, let linearRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) {
            // Old files displayed through the original system RGB space, including its shadow behavior.
            light = try (0...count).map { index in
                let code = CGFloat(index) / CGFloat(count)
                guard let rgb = CGColor(colorSpace: legacy, components: [code, code, code, 1])?
                    .converted(to: linearRGB, intent: .relativeColorimetric, options: nil)?.components else {
                    throw ColorError("Could not recover the legacy grayscale response.")
                }
                return (matrix * XYZ(Double(rgb[0]), Double(rgb[1]), Double(rgb[2]))).y
            }
        } else {
            let transform = try Transform(from: profile, to: target)
            light = try (0...count).map { index in
                let code = Double(index) / Double(count)
                let channels = profile.channelCount
                let rgb = try transform.apply(channels == 1 ? SIMD4(code, 0, 0, 0) : SIMD4(code, code, code, 0), input: channels)
                return (matrix * XYZ(rgb.x, rgb.y, rgb.z)).y
            }
        }
        guard light.allSatisfy(\.isFinite) else { throw ColorError("Invalid grayscale tone response.") }
        return .sampled(light.map { UInt16((clamp($0, 0, 1) * 65535).rounded()) })
    }

    package static func carrier(curve: ToneCurve, origin: WorkingColorProfile.Origin,
                                intentionallyUntagged: Bool = false) throws -> WorkingColorProfile {
        let rgb = try ICCWriter.rgb(encoding.get(), red: curve, green: curve, blue: curve,
                                    description: "Chroma Gray RGB Carrier", copyright: "Chroma")
        return try WorkingColorProfile(bytes: rgb.bytes, origin: origin, intentionallyUntagged: intentionallyUntagged)
    }

    init(_ gray: AppleProfile) throws {
        let curve: ToneCurve
        if !gray.profile.tagSignatures.contains(where: { $0.hasPrefix("A2B") || $0.hasPrefix("D2B") }),
           gray.profile.pcs == "XYZ ",
           case .sampled(let samples)? = gray.profile.toneCurves["kTRC"], samples.count <= 65536 {
            curve = .sampled(samples)
        } else {
            curve = try Self.neutralCurve(of: gray)
        }
        carrier = try Self.carrier(curve: curve, origin: .assumed)
        projection = try Transform(from: carrier.apple, to: gray)
        let srgb = WorkingColorProfile.sRGB.apple
        if let preferred = try? (Transform(from: srgb, to: gray, options: Self.colorMatching),
                                 Transform(from: gray, to: srgb, options: Self.colorMatching)) {
            (fromChrome, toChrome) = preferred
        } else {
            // Existing ICCs that cannot build a compensated pair still support the original relative route.
            fromChrome = try Transform(from: srgb, to: gray)
            toChrome = try Transform(from: gray, to: srgb)
        }
    }

    static func legacyProfile(_ rgb: WorkingColorProfile) throws -> ICCProfile {
        let curve = try neutralCurve(of: rgb.apple, legacy: rgb.cgColorSpace)
        return try ICCWriter.gray(white: .d65, curve: curve,
                                  description: "Chroma Legacy Gray (\(rgb.displayName))", copyright: "Chroma")
    }

    /// Projects an existing working-space color, preserving a neutral device code exactly.
    package func constrain(_ color: RGBA) -> RGBA {
        if color.r == color.g, color.g == color.b { return color }
        return gray(color, through: projection)
    }

    /// Encodes an entering sRGB color as a gray device code, including neutral sRGB inputs.
    package func chromeColor(_ color: RGBA) -> RGBA { gray(color, through: fromChrome) }

    package func previewInChrome(_ color: RGBA) -> RGBA {
        guard let rgb = try? toChrome.apply(SIMD4(Double(color.r), 0, 0, 0), input: 1) else { return color }
        return RGBA(r: Float(rgb.x), g: Float(rgb.y), b: Float(rgb.z), a: color.a)
    }

    private func gray(_ color: RGBA, through transform: Transform) -> RGBA {
        let sample = SIMD4(Double(color.r), Double(color.g), Double(color.b), 0)
        let code = (try? transform.apply(sample, input: 3).x) ?? 0
        let value = code.isFinite ? Float(clamp(code, 0, 1)) : 0
        return RGBA(r: value, g: value, b: value, a: color.a)
    }
}

extension WorkingColorProfile {
    /// Color matches straight source samples in bounded batches and carries coverage alongside them.
    package func convertIncomingGray(_ pixels: PixelBuffer, from source: WorkingColorProfile) throws -> PixelBuffer {
        guard graySpace != nil else { throw ColorError("A gray destination profile is required.") }
        if source.digest == rgbRepresentation.digest { return pixels }
        return try convertWorkingPixels(pixels, from: source)
    }

    /// Converts a bounded working buffer for a tagged file preview or managed gray input.
    package func convertWorkingPixels(_ pixels: PixelBuffer, from source: WorkingColorProfile) throws -> PixelBuffer {
        if source.digest == digest { return pixels }
        let transform = try ColorConversion.make(from: source.apple, to: apple,
                                                 options: GrayWorkingSpace.colorMatching)
        let input = pixels.data
        let channels = transform.inputChannels
        let values = try [Float16](unsafeUninitializedCapacity: input.count) { output, initialized in
            try input.withUnsafeBufferPointer { input in
                for start in stride(from: 0, to: input.count, by: 4096 * 4) {
                    let count = min(4096, (input.count - start) / 4)
                    let straight = [Float](unsafeUninitializedCapacity: count * channels) { packed, written in
                        for i in 0..<count {
                            let index = start + i * 4
                            let alpha = Float(input[index + 3])
                            for channel in 0..<channels {
                                packed[i * channels + channel] = alpha > 0 ? Float(input[index + channel]) / alpha : 0
                            }
                        }
                        written = packed.count
                    }
                    let converted = try transform.convert(straight)
                    let outputs = transform.outputChannels
                    for i in 0..<count {
                        let index = start + i * 4
                        let alpha = input[index + 3]
                        for c in 0..<3 {
                            let value = converted[i * outputs + (outputs == 1 ? 0 : c)]
                            output[index + c] = Float16(clamp(value, 0, 1) * Float(alpha))
                        }
                        output[index + 3] = alpha
                    }
                }
                initialized = output.count
            }
        }
        return PixelBuffer(width: pixels.width, height: pixels.height, data: values)
    }
}
