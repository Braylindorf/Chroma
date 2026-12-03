import Foundation
import PrismColorCore

public extension Document {
    /// Converts each native ink layer into the document's RGB working space, preserving its placement
    /// and coverage. Shared ink tiles need only one profile conversion for the whole document.
    func convertedFromInks(toRGBAt depth: BitDepth, settings: InkConversionSettings = .init()) throws -> Document {
        if depth == .sixteen || prefersExactInkProof {
            return try convertedFromInksExactly(to: colorProfile.rgbRepresentation, mode: .rgb, depth: depth, settings: settings)
        }
        return try convertedFromInks(to: depth.pixelFormat, settings: settings)
    }

    package func convertedFromInksUsingFloatTiles(settings: InkConversionSettings) throws -> Document {
        try convertedFromInks(to: .rgba16f, settings: settings)
    }

    private func convertedFromInks(to format: PixelFormat, settings: InkConversionSettings) throws -> Document {
        try validateInkStack()
        guard let profile = cmykProfile, let rgb = colorSpace.copyICCData() else { throw CMYKColorError.invalidProfile }
        let conversion = try InkColorTransform(sourceProfile: profile, destinationICC: rgb as Data, settings: settings)
        return try convertingInkLayers(to: format) { try conversion.convert($0, to: format) }
    }

    /// Proofs native ink values directly to RGB or Gray, retaining hidden recipes in integer output.
    package func convertedFromInksExactly(to destination: WorkingColorProfile, mode: ColorMode, depth: BitDepth,
                                          settings: InkConversionSettings, preservesExtendedRGB: Bool = false) throws -> Document {
        try validateInkStack()
        guard depth != .one, let profile = cmykProfile else {
            throw ColorError("Ink proofs require an RGB or Grayscale working profile and channel depth.")
        }
        switch mode {
        case .rgb:
            // Mode conversion may widen an existing encoded RGB carrier.
            try destination.requireRGB(depth == .thirtyTwo ? .openPreserving : .convertTo, depth: depth)
        case .grayscale where depth == .thirtyTwo:
            try destination.requireRGB(.openPreserving, depth: depth)
        case .grayscale: try destination.requireGray(.convertTo, depth: depth)
        default: throw ColorError("Exact ink proofs require an RGB or Grayscale profile.")
        }
        let format = mode.pixelFormat(for: depth)
        let conversion = try InkColorTransform(source: profile.appleProfile, destination: destination.apple, settings: settings)
        let linear: ICCConversion? = if preservesExtendedRGB, depth == .thirtyTwo, destination.icc.colorModel == .rgb,
                                      case .linear = destination.icc.representation {
            try conversion.ownedReference()
        } else { nil }
        var result = try convertingInkLayers(to: format) { tile in
            if depth == .thirtyTwo { return try conversion.convert(tile, to: format, linear: linear) }
            return try tile.proofExact(to: format, with: conversion)
        }
        result.colorProfile = destination.assigned()
        if mode == .grayscale, depth == .thirtyTwo {
            result.convertLegacyColorMode(to: mode, depth: depth)
        } else {
            result.colorMode = mode
        }
        return result
    }

    private func convertingInkLayers(to format: PixelFormat, convertTile: (CMYKTile) throws -> Tile) throws -> Document {
        var tiles: [UInt64: Tile] = [:]

        func convert(_ layer: inout Layer) throws {
            if format == .rgba16u { layer.mask?.promoteTo16Bit() }
            else if format.bitDepth != .sixteen { layer.mask?.narrowTo8Bit() }
            switch layer.content {
            case .group:
                try layer.withChildren { children in
                    for i in children.indices { try convert(&children[i]) }
                }
            case .inks(let inks):
                var raster = RasterContent(format: format, at: inks.offset)
                for (coord, source) in inks.tiles {
                    try Task.checkCancellation()
                    let tile: Tile
                    if let cached = tiles[source.version] {
                        tile = cached
                    } else {
                        tile = try convertTile(source)
                        tiles[source.version] = tile
                    }
                    raster.surface.setTile(tile, at: coord)
                }
                layer.content = .pixels(raster)
            default: throw CMYKDocumentError.unsupportedLayer(layer.name)
            }
        }

        var result = self
        for i in result.layers.indices { try convert(&result.layers[i]) }
        result.cmykProfile = nil
        result.prefersExactInkProof = false
        result.foregroundInk = nil
        result.backgroundInk = nil
        result.colorMode = .rgb
        result.pixelFormat = format
        result.bitDepth = format.bitDepth
        return result
    }
}

private extension InkColorTransform {
    func convert(_ tile: CMYKTile, to format: PixelFormat, linear: ICCConversion? = nil) throws -> Tile {
        var result = Tile(format: format)
        try tile.storage.withBytes { source in
            let inkFormat = tile.format
            let inks = UnsafeRawBufferPointer(rebasing: source.prefix(inkFormat.alphaOffset))
            let alpha = source.baseAddress! + inkFormat.alphaOffset
            func write<T: FixedWidthInteger & UnsignedInteger & SIMDScalar>(_ type: T.Type) throws {
                let codes = alpha.assumingMemoryBound(to: T.self)
                let recipes = inks.bindMemory(to: SIMD4<T>.self)
                guard let first = recipes.indices.first(where: { codes[$0] != 0 }) else { return }
                // Solid or masked paint often has just one visible recipe and varying coverage.
                let recipe = recipes[first]
                let uniform = recipes.indices.allSatisfy { codes[$0] == 0 || recipes[$0] == recipe }
                let stride = 4 * inkFormat.sampleBytes
                let firstRecipe = (first * stride)..<((first + 1) * stride)
                let samples = uniform ? UnsafeRawBufferPointer(rebasing: inks[firstRecipe]) : inks
                var colors = [Float](repeating: 0, count: uniform ? 3 : Tile.size * Tile.size * 3)
                if let linear {
                    for i in 0..<(colors.count / 3) {
                        let recipe = SIMD4<Double>(recipes[uniform ? first : i]) / Double(T.max)
                        let rgb = try linear.linearRGB(recipe)
                        for c in 0..<3 { colors[i * 3 + c] = Float(rgb[c]) }
                    }
                } else {
                    try colors.withUnsafeMutableBytes {
                        try convert(samples, precision: inkFormat.precision, into: $0, precision: .float32)
                    }
                }
                let scale = 1 / Float(T.max)
                colors.withUnsafeBufferPointer { rgb in
                    result.withMutableBytes { output in
                        for i in recipes.indices where codes[i] != 0 {
                            let a = Float(codes[i]) * scale
                            let j = uniform ? 0 : i * 3
                            PixelConversion.write(SIMD4(rgb[j] * a, rgb[j+1] * a, rgb[j+2] * a, a),
                                                  to: output, at: i, format: format)
                        }
                    }
                }
            }
            switch inkFormat {
            case .cmyk8: try write(UInt8.self)
            case .cmyk16: try write(UInt16.self)
            }
        }
        return result
    }
}
