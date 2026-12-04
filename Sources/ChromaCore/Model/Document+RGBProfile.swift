import Foundation
import PrismColorApple
import PrismColorCore

extension Document {
    /// Checks the destination policy for the session and the value-typed editor.
    public func requireRGBProfile(_ profile: WorkingColorProfile, operation: ProfileOperation) throws {
        guard colorMode == .rgb else { throw ColorError("This command requires an RGB document.") }
        try profile.requireRGB(operation, depth: bitDepth)
    }

    /// Changes the characterization without touching stored channel values.
    public func assigningRGBProfile(_ profile: WorkingColorProfile) throws -> Document {
        try requireRGBProfile(profile, operation: .assign)
        try Task.checkCancellation()
        var result = self
        result.colorProfile = profile.assigned()
        return result
    }

    /// Converts all RGB content through Chroma's PrismColor conversion policy.
    /// The returned document owns the edits, so a failure or cancellation leaves the input intact.
    public func convertingRGBProfile(to profile: WorkingColorProfile, intent: RenderingIntent = .relativeColorimetric,
                                     compensateBlack: Bool = true) throws -> Document {
        try requireRGBProfile(profile, operation: .convertTo)
        try Task.checkCancellation()
        var result = self
        result.colorProfile = profile.assigned()
        guard profile.digest != colorProfile.digest else { return result }

        return try result.applyingProfileConversion(from: colorProfile, intent: intent,
                                                    compensateBlack: compensateBlack)
    }

    package func applyingProfileConversion(from source: WorkingColorProfile, intent: RenderingIntent,
                                           compensateBlack: Bool, destinationFormat: PixelFormat? = nil) throws -> Document {
        let transform = try Exact16ColorConversion.makeTransform(from: source, to: colorProfile,
                                                                    intent: intent, compensateBlack: compensateBlack)
        return try applyingWorkingColorEdit(.device(transform), destinationFormat: destinationFormat)
    }

    func applyingLabConversion(_ projection: LabProjection, destinationFormat: PixelFormat) throws -> Document {
        try applyingWorkingColorEdit(.lab(projection), destinationFormat: destinationFormat)
    }

    private func applyingWorkingColorEdit(_ transform: Exact16ColorConversion.Transform,
                                          destinationFormat: PixelFormat?) throws -> Document {
        let edit = WorkingProfileEdit(transform: transform, extended: (destinationFormat?.bitDepth ?? bitDepth) == .thirtyTwo,
                                      destinationFormat: destinationFormat, documentFormat: pixelFormat)
        var result = self
        for id in allLayers.map(\.id) {
            try Task.checkCancellation()
            try result.updateLayer(id) { try edit.layer(&$0) }
        }
        try Task.checkCancellation()
        return result
    }
}

private struct WorkingProfileEdit {
    let transform: Exact16ColorConversion.Transform
    let extended: Bool
    let destinationFormat: PixelFormat?
    let documentFormat: PixelFormat
    var inputs: Int { transform.inputChannels }
    var outputs: Int { transform.outputChannels }

    private func sourceColor<T>(_ r: T, _ g: T, _ b: T) -> [T] { inputs == 1 ? [r] : [r, g, b] }

    func layer(_ layer: inout Layer) throws {
        try layer.withRaster { try raster(&$0.surface) }
        switch layer.content {
        case .solidColor(let fill): layer.content = .solidColor(try color(fill))
        case .gradientFill(let fill): layer.content = .gradientFill(try fill.mappingColors(color))
        case .patternFill(let fill):
            layer.content = .patternFill(try patternFill(fill))
        case .text(let text, let rendered):
            layer.content = .text(try text.mappingColors(color), rendered: rendered)
        case .shape(var shape, let rendered):
            shape.fill = try shape.fill.map(color)
            shape.stroke = try shape.stroke.map(color)
            layer.content = .shape(shape, rendered: rendered)
        case .adjustment(let value):
            layer.content = .adjustment(try value.mappingColors(color))
        default: break
        }
        if var board = layer.artboard, board.background != .transparent {
            let converted = try color(board.background.color)
            if converted != board.background.color {
                board.background = .color(converted)
                layer.artboard = board
            }
        }
        layer.style = try layer.style?.mappingColors(color)
        if let overlay = layer.style?.patternOverlay {
            layer.style?.patternOverlay?.fill = try patternFill(overlay.fill)
        }
    }

    private func color(_ value: RGBA) throws -> RGBA {
        let rgb: [Float]
        switch transform {
        case .device(let conversion):
            rgb = try conversion.convert(sourceColor(value.r, value.g, value.b))
        case .lab(let projection):
            let sample = try projection.convert(SIMD4<Double>(value.simd))
            rgb = [Float(sample.x), Float(sample.y), Float(sample.z)]
        }
        func channel(_ i: Int) -> Float { extended ? rgb[i] : clamp(rgb[i], 0, 1) }
        return RGBA(r: channel(0), g: channel(outputs == 1 ? 0 : 1), b: channel(outputs - 1), a: value.a)
    }

    /// The pattern is a contiguous pixel plane. Process it in tile-sized batches through
    /// the same packed device-code conversion as a raster, without changing its period.
    private func patternFill(_ fill: PatternFill) throws -> PatternFill {
        guard fill.isValid else { return fill }
        let pattern = fill.pattern
        let input = pattern.rgba32f ?? pattern.rgba16 ?? pattern.rgba8
        let format = pattern.fillFormat
        let target = destinationFormat ?? documentFormat
        let tilePixels = Tile.size * Tile.size
        let pixels = pattern.width * pattern.height
        let stride = format.bytesPerPixel
        var output = Data(capacity: pixels * target.bytesPerPixel)
        for start in Swift.stride(from: 0, to: pixels, by: tilePixels) {
            try Task.checkCancellation()
            let count = min(tilePixels, pixels - start)
            let offset = input.startIndex + start * stride
            var bytes = Data(input[offset..<(offset + count * stride)])
            if count < tilePixels { bytes.append(Data(count: (tilePixels - count) * stride)) }
            let tile = bytes.withUnsafeBytes { Tile(format: format, bytes: $0) }
            var surface = TiledSurface(format: format)
            let origin = TileCoord(x: 0, y: 0)
            surface.setTile(tile, at: origin)
            // An authored pattern can have a deeper source plane than the document.
            let edit = format == target || destinationFormat != nil ? self
                : WorkingProfileEdit(transform: transform, extended: extended, destinationFormat: target, documentFormat: target)
            try edit.raster(&surface)
            if let converted = surface.tiles[origin] {
                converted.withUnsafeBytes { output.append(contentsOf: $0.prefix(count * target.bytesPerPixel)) }
            } else {
                output.append(Data(count: count * target.bytesPerPixel))
            }
        }
        var converted: Pattern
        switch target {
        case .rgba8:
            converted = Pattern(id: pattern.id, name: pattern.name, width: pattern.width,
                                height: pattern.height, rgba8: output)
        case .rgba16u:
            let words = output.withUnsafeBytes { Array($0.bindMemory(to: SIMD4<UInt16>.self)) }
            converted = Pattern(name: pattern.name, size: pattern.size, words: words)
        case .rgba16f, .rgba32f:
            let colors = output.withUnsafeBytes { bytes in
                (0..<pixels).map {
                    target == .rgba32f ? bytes.loadUnaligned(fromByteOffset: $0 * 16, as: SIMD4<Float>.self)
                        : SIMD4<Float>(bytes.loadUnaligned(fromByteOffset: $0 * 8, as: SIMD4<Float16>.self))
                }
            }
            converted = Pattern(name: pattern.name, size: pattern.size, floatPixels: colors)
        }
        converted.id = pattern.id
        return PatternFill(storage: PatternFillPixels(converted), placement: fill.placement)
    }

    private func raster(_ surface: inout TiledSurface) throws {
        let format = surface.format
        if format == .rgba16u || destinationFormat != nil {
            let destination = destinationFormat ?? format
            let edit = Exact16ColorConversion(transform: transform)
            if destination == format {
                for coord in Array(surface.tiles.keys) {
                    try Task.checkCancellation()
                    guard let source = surface.tiles[coord] else { continue }
                    let converted = try edit.convert(source, to: destination)
                    if converted.version != source.version { surface.setTile(converted, at: coord) }
                }
            } else {
                var result = TiledSurface(format: destination)
                for (coord, source) in surface.tiles {
                    try Task.checkCancellation()
                    result.setTile(try edit.convert(source, to: destination), at: coord)
                }
                surface = result
            }
            return
        }
        guard case .device(let conversion) = transform else { return }
        let coordinates = Array(surface.tiles.keys)
        for coord in coordinates {
            try Task.checkCancellation()
            guard let tile = surface.tiles[coord] else { continue }
            let uniform = tile.uniformPixelBits != nil
            let count = uniform ? 1 : Tile.size * Tile.size
            if format == .rgba8 {
                let packed = tile.withUnsafeBytes { raw in
                    let bytes = raw.bindMemory(to: UInt8.self)
                    return [UInt8](unsafeUninitializedCapacity: count * inputs) { target, initialized in
                        for i in 0..<count {
                            for c in 0..<inputs { target[i * inputs + c] = bytes[i * 4 + c] }
                        }
                        initialized = target.count
                    }
                }
                // The straight RGB plane includes hidden color. The original alpha bytes stay in the tile.
                let rgb = try conversion.convert8(packed)
                _ = surface.editTileBytes(at: coord) { raw in
                    let bytes = raw.assumingMemoryBound(to: UInt8.self)
                    for i in 0..<Tile.size * Tile.size {
                        let sample = uniform ? 0 : i * outputs
                        for c in 0..<3 { bytes[i * 4 + c] = rgb[sample + (outputs == 1 ? 0 : c)] }
                    }
                    return true
                }
            } else {
                let packed = tile.withUnsafeBytes { raw in
                    [Float](unsafeUninitializedCapacity: count * inputs) { target, initialized in
                        guard let source = raw.baseAddress else { return }
                        for i in 0..<count {
                            let color = RGBA(premultiplied: PixelConversion.read(source, at: i, format: format))
                            target[i * inputs] = color.r
                            if inputs == 3 {
                                target[i * inputs + 1] = color.g
                                target[i * inputs + 2] = color.b
                            }
                        }
                        initialized = target.count
                    }
                }
                let rgb = try conversion.convert(packed)
                _ = surface.editTileBytes(at: coord) { raw in
                    for i in 0..<Tile.size * Tile.size {
                        let sample = uniform ? 0 : i * outputs
                        let a = PixelConversion.read(raw, at: i, format: format).w
                        guard a != 0 else { continue }
                        var channels = SIMD3(rgb[sample], rgb[sample + (outputs == 1 ? 0 : 1)], rgb[sample + outputs - 1])
                        if !extended { channels = SIMD3(clamp(channels.x, 0, 1), clamp(channels.y, 0, 1), clamp(channels.z, 0, 1)) }
                        PixelConversion.write(SIMD4(channels * a, a), to: raw, at: i, format: format)
                    }
                    return true
                }
            }
        }
    }
}
