import Foundation
import PrismColorCore
import simd

public extension Document {
    /// Converts raster/Normal stacks on a worker. Input remains intact on failure or cancellation.
    func convertedInks(profile: CMYKProfile, format: CMYKFormat, settings: InkConversionSettings = .init()) throws -> Document {
        let exact = exact16BitEditingUnavailableReason != nil
        if let board = layers.first(where: { $0.artboard != nil }) {
            throw CMYKDocumentError.unsupportedLayer(board.name)
        }
        let sameICC = cmykProfile?.bytes == profile.bytes && colorMode == .cmyk
        let conversion: InkColorTransform?
        if sameICC {
            conversion = nil
        } else if let current = cmykProfile {
            conversion = try InkColorTransform(source: current.appleProfile, destination: profile.appleProfile, settings: settings)
        } else {
            if exact {
                conversion = try InkColorTransform(source: colorProfile.apple, destination: profile.appleProfile, settings: settings)
            } else {
                guard let rgb = colorSpace.copyICCData() else { throw CMYKColorError.invalidProfile }
                conversion = try InkColorTransform(sourceICC: rgb as Data, destinationProfile: profile, settings: settings)
            }
        }
        var convertedTiles: [UInt64: CMYKTile] = [:]
        var document = self
        let separated = Self.separatedBases(in: layers)
        func convertLayer(_ layer: inout Layer) throws {
            try Task.checkCancellation()
            if format == .cmyk8 { layer.mask?.narrowTo8Bit() }
            guard layer.style?.isEmpty != false, layer.knockout == .none, !separated.contains(layer.id) else {
                throw CMYKDocumentError.unsupportedLayer(layer.name)
            }
            // Without effects, neither setting shows without layers to separate.
            layer.transparencyShapesLayer = true
            layer.effectShapeMask = nil
            (layer.blendsClippedLayersAsGroup, layer.blendsInteriorEffectsAsGroup) = (true, false)
            if layer.children != nil, [.normal, .passThrough].contains(layer.blendMode) { return }
            guard layer.blendMode == .normal else { throw CMYKDocumentError.unsupportedLayer(layer.name) }
            let oldInk = layer.inkRaster
            let rgb = layer.raster
            guard layer.kind == .pixels, oldInk != nil || rgb != nil else { throw CMYKDocumentError.unsupportedLayer(layer.name) }
            if sameICC, oldInk?.format == format { return }
            var raster = CMYKRaster(format: format, at: oldInk?.offset ?? rgb?.offset ?? .zero)
            func store(_ coord: TileCoord, version: UInt64, convert: () throws -> CMYKTile) throws {
                try Task.checkCancellation()
                if let tile = convertedTiles[version] {
                    raster.setTile(tile, at: coord)
                } else {
                    let tile = try convert()
                    convertedTiles[version] = tile
                    raster.setTile(tile, at: coord)
                }
            }
            if let oldInk {
                for (coord, tile) in oldInk.tiles {
                    try store(coord, version: tile.version) { try tile.converted(to: format, using: conversion) }
                }
            } else if let rgb, let conversion {
                for (coord, tile) in rgb.surface.tiles {
                    try store(coord, version: tile.version) {
                        if tile.format == .rgba16u { return try tile.separateExact16(to: format, with: conversion) }
                        return try tile.separated(to: format, using: conversion)
                    }
                }
            } else { throw CMYKColorError.invalidTransform }
            layer.content = .inks(raster)
        }
        for i in document.layers.indices { try document.layers[i].editTree(convertLayer) }
        document.cmykProfile = profile
        document.prefersExactInkProof = exact || prefersExactInkProof
        document.colorMode = .cmyk
        document.bitDepth = format.depth
        document.pixelFormat = ColorMode.cmyk.pixelFormat(for: format.depth)
        func swatch(_ s: CMYKSample?, default fallback: CMYKSample) throws -> CMYKSample {
            guard let s, let from = inkFormat else { return fallback }
            let scale = Float(format.maximum), original = Float(from.maximum)
            var inks = (0..<4).map { Float(s.ink[$0])/original }
            if let conversion { inks = try conversion.convert(inks) }
            let codes = inks.map { UInt16((clamp($0,0,1)*scale).rounded()) }
            return CMYKSample(ink: SIMD4(codes[0],codes[1],codes[2],codes[3]), alpha: UInt16((Float(s.alpha)/original*scale).rounded()))
        }
        document.foregroundInk = try swatch(foregroundInk, default: .black(format))
        document.backgroundInk = try swatch(backgroundInk, default: .paper(format))
        try document.validateInkStack()
        return document
    }
}

private extension CMYKTile {
    func converted(to destination: CMYKFormat, using conversion: InkColorTransform?) throws -> CMYKTile {
        var result = CMYKTile(format: destination)
        try storage.withBytes { bytes in
            let inks = UnsafeRawBufferPointer(rebasing: bytes.prefix(format.alphaOffset))
            let alpha = UnsafeRawBufferPointer(rebasing: bytes.dropFirst(format.alphaOffset))
            try result.editPlanes { outInks, outAlpha in
                func copyCodes(_ src: UnsafeRawBufferPointer, to dst: UnsafeMutableRawBufferPointer) {
                    if format == destination {
                        dst.copyMemory(from: src)
                    } else if format == .cmyk8 {
                        let words = dst.bindMemory(to: UInt16.self)
                        for i in src.indices { words[i] = UInt16(src[i]) * 257 }
                    } else {
                        let words = src.bindMemory(to: UInt16.self)
                        for i in dst.indices { dst[i] = UInt8((UInt32(words[i]) + 128) / 257) }
                    }
                }
                if let conversion {
                    try conversion.convert(inks, precision: format.precision, into: outInks, precision: destination.precision)
                } else { copyCodes(inks, to: outInks) }
                copyCodes(alpha, to: outAlpha)
            }
        }
        return result
    }
}

private extension Tile {
    func separated(to destination: CMYKFormat, using conversion: InkColorTransform) throws -> CMYKTile {
        let count = Tile.size * Tile.size
        var result = CMYKTile(format: destination)
        try withUnsafeBytes { bytes in
            try result.editPlanes { inks, alpha in
                func separate<T: FixedWidthInteger & UnsignedInteger>(_ alphas: UnsafeMutableBufferPointer<T>) throws {
                    let stride = conversion.sourceChannels
                    var channels = [Float](repeating: 0, count: count * stride)
                    try channels.withUnsafeMutableBufferPointer { rgb in
                        for i in 0..<count {
                            let rgba = RGBA(premultiplied: PixelConversion.read(bytes.baseAddress!, at: i, format: format))
                            rgb[i * stride] = rgba.r.isFinite ? rgba.r : 0
                            if stride == 3 {
                                rgb[i * stride + 1] = rgba.g.isFinite ? rgba.g : 0
                                rgb[i * stride + 2] = rgba.b.isFinite ? rgba.b : 0
                            }
                            alphas[i] = T((clamp(rgba.a.isFinite ? rgba.a : 0, 0, 1) * Float(T.max)).rounded())
                        }
                        try conversion.convert(UnsafeRawBufferPointer(rgb), precision: .float32, into: inks,
                                               precision: destination.precision)
                    }
                    // A transparent RGB source contributes no process recipe.
                    for i in 0..<count where alphas[i] == 0 && PixelConversion.read(bytes.baseAddress!, at: i, format: format).w == 0 {
                        let offset = i * 4 * destination.sampleBytes
                        memset(inks.baseAddress! + offset, 0, 4 * destination.sampleBytes)
                    }
                }
                switch destination {
                case .cmyk8: try separate(alpha.bindMemory(to: UInt8.self))
                case .cmyk16: try separate(alpha.bindMemory(to: UInt16.self))
                }
            }
        }
        return result
    }
}
