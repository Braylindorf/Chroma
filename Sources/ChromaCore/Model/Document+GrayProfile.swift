import PrismColorCore

extension Document {
    package var usesGrayProfile: Bool { colorMode == .grayscale && bitDepth != .thirtyTwo && colorProfile.graySpace != nil }

    /// Validates a profile change against the same policy used by dispatch.
    public func requireGrayProfile(_ profile: WorkingColorProfile, operation: ProfileOperation) throws {
        guard usesGrayProfile else { throw ColorError("This command requires an 8- or 16-bit Grayscale document.") }
        try profile.requireGray(operation, depth: bitDepth)
    }

    /// Changes the interpretation of existing grayscale device codes.
    public func assigningGrayProfile(_ profile: WorkingColorProfile) throws -> Document {
        try requireGrayProfile(profile, operation: .assign)
        try Task.checkCancellation()
        var result = self
        result.colorProfile = profile.assigned()
        return result
    }

    /// Converts the grayscale device codes and editable colors to another gray profile.
    public func convertingGrayProfile(to profile: WorkingColorProfile, intent: RenderingIntent = .relativeColorimetric,
                                      compensateBlack: Bool = true) throws -> Document {
        try requireGrayProfile(profile, operation: .convertTo)
        try Task.checkCancellation()
        var result = self
        result.colorProfile = profile.assigned()
        guard profile.digest != colorProfile.digest else { return result }
        return try result.applyingProfileConversion(from: colorProfile, intent: intent, compensateBlack: compensateBlack)
    }

    /// Resolves and validates the working profile involved in a managed mode change.
    package func grayModeDestination(to mode: ColorMode, depth: BitDepth, profile: WorkingColorProfile?) throws -> WorkingColorProfile {
        let enteringGray = mode == .grayscale && depth != .thirtyTwo
        if enteringGray {
            let destination = profile ?? (usesGrayProfile ? colorProfile : .genericGray())
            try destination.requireGray(.convertTo, depth: depth)
            return destination
        }
        guard usesGrayProfile else { throw ColorError("This conversion requires managed Grayscale.") }
        if mode == .grayscale && depth == .thirtyTwo {
            // The 32-bit mode still interprets extended encoded RGB and uses its legacy editing path.
            return colorProfile.rgbRepresentation
        }
        let destination = profile ?? .sRGB
        try destination.requireRGB(.convertTo, depth: mode == .rgb ? depth : .sixteen)
        return destination
    }

    /// Converts to or from managed Grayscale with the given intent and Chroma's conversion policy.
    public func convertingGrayMode(to mode: ColorMode, depth: BitDepth, profile: WorkingColorProfile? = nil,
                                   intent: RenderingIntent = .relativeColorimetric,
                                   compensateBlack: Bool = true) throws -> Document {
        guard mode != .cmyk, colorMode != .cmyk else { throw ColorError("Use the CMYK conversion command.") }
        try Task.checkCancellation()
        let depth = mode.clampedDepth(depth)
        if mode == .lab || colorMode == .lab {
            return try convertingLabMode(to: mode, depth: depth, profile: profile,
                                         settings: .init(intent: intent, compensateBlack: compensateBlack))
        }
        if exact16BitEditingUnavailableReason != nil, Self.projectsExact16ToLegacy(mode, depth: depth) {
            return try convertingExact16ToLegacy(mode, depth: depth, intent: intent, compensateBlack: compensateBlack)
        }
        let destination = try grayModeDestination(to: mode, depth: depth, profile: profile)
        let destinationFormat = mode.pixelFormat(for: depth)
        if exact16BitEditingUnavailableReason != nil || destinationFormat == .rgba16u {
            let format = depth == bitDepth && destinationFormat == pixelFormat ? nil : destinationFormat
            var result = self
            result.colorMode = mode
            if destination.digest != colorProfile.digest {
                result.colorProfile = destination.assigned()
                result = try result.applyingProfileConversion(from: colorProfile, intent: intent,
                                                              compensateBlack: compensateBlack, destinationFormat: format)
            } else if let format {
                result.convertPixelFormat(to: format)
            }
            if let format { result.convertPixelFormat(to: format) }
            return result
        }
        var result = self
        if mode == .grayscale && depth == .thirtyTwo {
            result.colorProfile = destination
        } else if destination.digest != colorProfile.digest {
            result.colorProfile = destination.assigned()
            // Widen before conversion to avoid rounding the destination to an 8-bit code.
            if pixelFormat == .rgba8, depth.pixelFormat != .rgba8 { result.convertPixelFormat(to: depth.pixelFormat) }
            result = try result.applyingProfileConversion(from: colorProfile, intent: intent, compensateBlack: compensateBlack)
        }
        try Task.checkCancellation()
        if mode == .rgb || mode == .grayscale {
            result.colorMode = mode
            result.convertPixelFormat(to: depth.pixelFormat)
            result.bitDepth = depth
        } else {
            result.convertLegacyColorMode(to: mode, depth: depth)
        }
        return result
    }
}
