@preconcurrency import ColorSync
import CoreGraphics
import PrismColorApple
import PrismColorCore
import Synchronization

extension WorkingColorProfile {
    /// Presents a single working color for a chip or the fill visible before the first canvas frame.
    package func displayColor(_ color: RGBA) throws -> CGColor {
        if usesTaggedPresentation { return color.cgColor(in: cgColorSpace) }
        let transform = try displayConversion()
        if let linear = transform.linear {
            let rgb = try linear.linearRGB([Double(color.r), Double(color.g), Double(color.b), 0])
            let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
            guard let result = CGColor(colorSpace: space, components: [rgb.x, rgb.y, rgb.z, Double(color.a)]) else {
                throw ColorError("Could not create a display color.")
            }
            return result
        }
        let source = transform.transform.sourceChannels == 1 ? [color.r] : [color.r, color.g, color.b]
        let rgb = try transform.transform.convert(source)
        return RGBA(r: rgb[0], g: rgb[1], b: rgb[2], a: color.a).cgColor(in: Self.displayP3.cgColorSpace)
    }

    /// Presents a row-major grid of straight working colors the way `displayColor` presents each one, as one
    /// image: tagged with the profile when the canvas tags it, otherwise converted by the canvas's display stages.
    package func displayImage(_ colors: [RGBA], width: Int, height: Int) throws -> CGImage {
        guard width > 0, height > 0, colors.count == width * height else {
            throw ColorError("A display image needs one color per pixel.")
        }
        var pixels = PixelBuffer(width: width, height: height)
        let space: CGColorSpace?
        if usesTaggedPresentation {
            for (i, color) in colors.enumerated() { pixels.setPixel(i % width, i / width, color.premultiplied) }
            space = cgColorSpace
        } else {
            let transform = try displayConversion()
            if let linear = transform.linear {
                for (i, color) in colors.enumerated() {
                    let rgb = try linear.linearRGB([Double(color.r), Double(color.g), Double(color.b), 0])
                    let a = color.a
                    pixels.setPixel(i % width, i / width, SIMD4(Float(rgb.x) * a, Float(rgb.y) * a, Float(rgb.z) * a, a))
                }
                space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            } else {
                let channels = transform.transform.sourceChannels
                let source = colors.flatMap { channels == 1 ? [$0.r] : [$0.r, $0.g, $0.b] }
                let rgb = try transform.transform.convert(source)
                for (i, color) in colors.enumerated() {
                    let a = color.a
                    pixels.setPixel(i % width, i / width, SIMD4(rgb[3 * i] * a, rgb[3 * i + 1] * a, rgb[3 * i + 2] * a, a))
                }
                space = Self.displayP3.cgColorSpace
            }
        }
        guard let space, let image = pixels.makeCGImage(colorSpace: space) else {
            throw ColorError("Could not create a display image.")
        }
        return image
    }

    package func displayConversion() throws -> ProfileDisplayConversion {
        try Self.displayColorCache.withLock { cached in
            if let index = cached.firstIndex(where: { $0.digest == digest }) {
                let entry = cached.remove(at: index)
                cached.append(entry)
                return entry
            }
            let conversion = try ProfileDisplayConversion.transform(from: apple)
            let entry = try ProfileDisplayConversion(digest: digest, transform: conversion, linear: conversion.ownedReference())
            // A few entries so chips of documents in different profiles don't rebuild each other's conversion.
            if cached.count >= 4 { cached.removeFirst() }
            cached.append(entry)
            return entry
        }
    }

    private static let displayColorCache = Mutex<[ProfileDisplayConversion]>([])
}

/// The encoded P3 conversion and its unclipped linear reference share the selected ICC stages and intent.
package struct ProfileDisplayConversion: Sendable {
    let digest: String
    package let transform: InkColorTransform
    package let linear: ICCConversion?

    package static func transform(from source: AppleProfile) throws -> InkColorTransform {
        let p3 = try AppleProfile.colorSyncNamed(kColorSyncDisplayP3Profile.takeUnretainedValue())
        return try InkColorTransform(source: source, destination: p3)
    }
}
