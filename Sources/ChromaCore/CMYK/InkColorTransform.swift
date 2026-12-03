import Foundation
import PrismColorApple
import PrismColorCore

/// User choices for a conversion. Display and picker previews use the media-relative defaults.
public struct InkConversionSettings: Sendable, Equatable {
    public var intent: RenderingIntent
    public var compensateBlack: Bool

    public init(intent: RenderingIntent = .relativeColorimetric, compensateBlack: Bool = true) {
        self.intent = intent
        self.compensateBlack = compensateBlack
    }

    package func options(separatingRGB: Bool = false) -> ConversionOptions {
        .init(intent: intent, blackPoint: compensateBlack ? .iso18619 : .off, policy: .chroma,
              paperWhite: separatingRGB && intent == .relativeColorimetric ? .zeroInk : .profile)
    }
}

/// A cached conversion of straight color channels. Chroma owns alpha.
public struct InkColorTransform: Sendable {
    package let conversion: ColorConversion

    public var route: ConversionRoute { conversion.route }
    public var sourceChannels: Int { conversion.inputChannels }
    public var destinationChannels: Int { conversion.outputChannels }

    public init(sourceICC: Data, destinationICC: Data, settings: InkConversionSettings = .init()) throws {
        try self.init(source: Self.profile(sourceICC), destination: Self.profile(destinationICC), settings: settings)
    }

    package init(sourceICC: Data, destinationProfile: CMYKProfile, settings: InkConversionSettings = .init()) throws {
        try self.init(source: Self.profile(sourceICC), destination: destinationProfile.appleProfile, settings: settings)
    }

    package init(sourceProfile: CMYKProfile, destinationICC: Data, settings: InkConversionSettings = .init()) throws {
        try self.init(source: sourceProfile.appleProfile, destination: Self.profile(destinationICC), settings: settings)
    }

    package init(source: AppleProfile, destination: AppleProfile, settings: InkConversionSettings = .init()) throws {
        conversion = try ColorConversion.make(from: source, to: destination, options: settings.options(
            separatingRGB: [.rgb, .gray].contains(source.colorModel) && destination.colorModel == .cmyk))
    }

    // PrismColor exposes unclipped linear RGB on its scalar evaluator.
    package func ownedReference() throws -> ICCConversion? {
        guard case .owned(let policy) = route else { return nil }
        return try ICCConversion(from: conversion.source.profile, to: conversion.destination.profile,
                                 intent: conversion.intent, policy: policy,
                                 compensateBlack: conversion.options.blackPoint == .iso18619, paperWhite: conversion.options.paperWhite)
    }

    private static func profile(_ bytes: Data) throws -> AppleProfile {
        do {
            return try AppleProfile(ICCProfile(bytes: bytes))
        } catch {
            throw CMYKColorError.invalidProfile
        }
    }

    public func convert(_ input: [Float]) throws -> [Float] {
        guard input.count.isMultiple(of: sourceChannels) else { throw CMYKColorError.conversionFailed }
        var result = [Float](repeating: 0, count: input.count / sourceChannels * destinationChannels)
        try input.withUnsafeBytes { source in
            try result.withUnsafeMutableBytes {
                try convert(source, precision: .float32, into: $0, precision: .float32)
            }
        }
        return result
    }

    func convert(_ input: UnsafeRawBufferPointer, precision source: SampleLayout.Precision,
                 into output: UnsafeMutableRawBufferPointer, precision destination: SampleLayout.Precision) throws {
        try conversion.convert(input, layout: conversion.inputLayout(precision: source), into: output, precision: destination)
        // Press-to-press paper and delegated paper previews also preserve the relative white endpoint.
        guard conversion.intent == .relativeColorimetric else { return }
        let sourceModel = conversion.source.colorModel, destinationModel = conversion.destination.colorModel
        guard sourceModel == .cmyk, [.cmyk, .rgb].contains(destinationModel) else { return }
        if destinationModel == .rgb, case .owned = route { return } // Handled by the owned evaluator.
        func restore<T: Equatable>(_ pixels: UnsafeBufferPointer<T>, white: T) {
            for i in stride(from: 0, to: pixels.count, by: sourceChannels) {
                guard (0..<sourceChannels).allSatisfy({ pixels[i + $0] == white }) else { continue }
                let j = i / sourceChannels * destinationChannels
                for channel in j..<j + destinationChannels {
                    switch destination {
                    case .float32: output.bindMemory(to: Float.self)[channel] = destinationModel == .rgb ? 1 : 0
                    case .uInt8: output[channel] = destinationModel == .rgb ? 255 : 0
                    case .uInt16: output.bindMemory(to: UInt16.self)[channel] = destinationModel == .rgb ? .max : 0
                    }
                }
            }
        }
        switch source {
        case .float32: restore(input.bindMemory(to: Float.self), white: 0)
        case .uInt8: restore(input.bindMemory(to: UInt8.self), white: 0)
        case .uInt16: restore(input.bindMemory(to: UInt16.self), white: 0)
        }
    }
}

extension CMYKFormat {
    var precision: SampleLayout.Precision { self == .cmyk8 ? .uInt8 : .uInt16 }
}
