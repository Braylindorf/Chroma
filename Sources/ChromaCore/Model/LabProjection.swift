import PrismColorApple
import PrismColorCore

/// Projects through literal D50 Lab into an RGB or Gray carrier without quantizing Lab.
struct LabProjection {
    let toLab: LabConversion
    let fromLab: LabConversion

    init(source: AppleProfile, destination: AppleProfile, settings: InkConversionSettings) throws {
        toLab = try LabConversion(profile: source, direction: .deviceToLab, options: settings.options())
        fromLab = try LabConversion(profile: destination, direction: .labToDevice, options: settings.options())
    }

    func convert(_ samples: [Float]) throws -> [Float] {
        try fromLab.convert(toLab.convert(samples))
    }

    func convert(_ sample: SIMD4<Double>) throws -> SIMD4<Double> {
        try fromLab.convert(toLab.convert(sample))
    }
}

extension Document {
    /// Converts to or from Lab through PrismColor, keeping the editable RGB carrier within its gamut.
    package func convertingLabMode(to mode: ColorMode, depth: BitDepth, profile: WorkingColorProfile? = nil,
                                   settings: InkConversionSettings = .init()) throws -> Document {
        guard mode == .lab || colorMode == .lab, mode != .cmyk, colorMode != .cmyk else {
            throw ColorError("This conversion requires an RGB-backed Lab mode.")
        }
        let depth = mode.clampedDepth(depth)
        let format = mode.pixelFormat(for: depth)
        let destination: WorkingColorProfile
        if mode == .grayscale, depth != .thirtyTwo {
            destination = try grayModeDestination(to: mode, depth: depth, profile: profile)
        } else {
            destination = profile ?? (usesGrayProfile ? .sRGB : colorProfile)
            try destination.requireRGB(.openPreserving, depth: depth == .one ? .eight : depth)
        }

        var result = self
        // The Lab carrier already contains the device codes when returning to the same RGB profile.
        let sameCarrier = colorMode == .lab && mode == .rgb && destination.digest == colorProfile.digest
        if mode != colorMode, !sameCarrier {
            let projection = try LabProjection(source: colorProfile.apple, destination: destination.apple, settings: settings)
            // Bitmap still needs its existing threshold after color matching.
            let carrierFormat = mode == .bitmap ? .rgba32f : format
            result = try result.applyingLabConversion(projection, destinationFormat: carrierFormat)
            if mode == .bitmap {
                result.colorMode = .rgb
                result.pixelFormat = carrierFormat
                for i in result.layers.indices { result.layers[i].narrowLayerMasks() }
                result.convertLegacyColorMode(to: mode, depth: depth)
            }
        }
        result.colorProfile = destination
        result.colorMode = mode
        result.convertPixelFormat(to: format)
        return result
    }
}
