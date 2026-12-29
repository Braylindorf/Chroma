import CoreGraphics
import Foundation
import PrismColorCore

public extension ColorMode {
    /// The ImageIO color space for Bitmap or Grayscale channels.
    var channelColorSpace: CGColorSpace? {
        switch self {
        case .bitmap, .grayscale: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)
        case .cmyk: nil
        case .lab: nil
        case .rgb: nil
        }
    }

    /// Projects an RGB working color into the document mode, preserving coverage.
    func constrained(_ color: RGBA, in workingSpace: CGColorSpace) -> RGBA {
        constrained(color)
    }

    fileprivate func constrained(_ color: RGBA) -> RGBA {
        switch self {
        case .rgb, .cmyk: return color
        case .grayscale, .bitmap:
            let luma = color.r == color.g && color.g == color.b ? color.r : color.luma
            let value = self == .bitmap ? (luma >= 0.5 ? Float(1) : 0) : luma
            return RGBA(r: value, g: value, b: value, a: color.a)
        case .lab:
            return RGBA(r: clamp(color.r, 0, 1), g: clamp(color.g, 0, 1), b: clamp(color.b, 0, 1), a: color.a)
        }
    }
}

extension Document {
    /// Projects a working-space color into the document's mode. Existing gray codes pass through.
    public func constrainColor(_ color: RGBA) -> RGBA {
        colorProfile.graySpace?.constrain(color) ?? colorMode.constrained(color, in: colorSpace)
    }

    /// Encodes a picker color for immediate paint use.
    public func constrainInterfaceColor(_ color: RGBA) -> RGBA {
        colorProfile.graySpace?.chromeColor(color) ?? constrainColor(color)
    }

    /// Encodes entering sRGB in managed Grayscale. Other modes keep their working-space input.
    package func grayCodeFromInterface(_ color: RGBA) -> RGBA { colorProfile.graySpace?.chromeColor(color) ?? color }

    /// Presents an already encoded document color in the sRGB interface.
    package func previewInterfaceColor(_ color: RGBA) -> RGBA {
        colorProfile.graySpace?.previewInChrome(color) ?? color
    }

    /// Converts RGB-backed raster storage and mode-specific colors, preserving the editable layer tree.
    /// Use `convertedFromInks(toRGBAt:)` before projecting a native ink document into one of these modes.
    public mutating func convertColorMode(to mode: ColorMode, depth: BitDepth) {
        // The throwing, profile-aware convertedInks API owns transitions into native ink storage.
        guard mode != .cmyk, colorMode != .cmyk else { return }
        let depth = mode.clampedDepth(depth)
        if mode == .lab || colorMode == .lab {
            if let converted = try? convertingLabMode(to: mode, depth: depth) { self = converted }
            return
        }
        if exact16BitEditingUnavailableReason != nil, Self.projectsExact16ToLegacy(mode, depth: depth) {
            if let converted = try? convertingExact16ToLegacy(mode, depth: depth) { self = converted }
            return
        }
        if usesGrayProfile || (mode == .grayscale && depth != .thirtyTwo) {
            if let converted = try? convertingGrayMode(to: mode, depth: depth) { self = converted }
            return
        }
        if exact16BitEditingUnavailableReason != nil, mode == .rgb, colorMode == .rgb, depth != bitDepth {
            convertPixelFormat(to: depth.pixelFormat)
            return
        }
        convertLegacyColorMode(to: mode, depth: depth)
    }

    package static func projectsExact16ToLegacy(_ mode: ColorMode, depth: BitDepth) -> Bool {
        mode == .bitmap || (mode == .grayscale && depth == .thirtyTwo)
    }

    /// Projects the native associated Float32 samples before quantizing to a legacy mode's storage.
    package func convertingExact16ToLegacy(_ mode: ColorMode, depth: BitDepth, intent: RenderingIntent = .relativeColorimetric,
                                           compensateBlack: Bool = true) throws -> Document {
        guard exact16BitEditingUnavailableReason != nil, Self.projectsExact16ToLegacy(mode, depth: depth) else {
            throw ColorError("This projection requires exact 16-bit RGB or Grayscale samples.")
        }
        try Task.checkCancellation()
        var result = self
        if usesGrayProfile {
            if mode == .grayscale {
                // The legacy Float32 representation uses the matching encoded RGB carrier.
                result.colorProfile = colorProfile.rgbRepresentation
                result.convertPixelFormat(to: .rgba32f)
                return result
            }
            result.colorProfile = try grayModeDestination(to: mode, depth: depth, profile: nil).assigned()
            result = try result.applyingProfileConversion(from: colorProfile, intent: intent,
                                                          compensateBlack: compensateBlack, destinationFormat: .rgba32f)
        }
        let format = mode.pixelFormat(for: depth)
        let projection = ModeProjection(mode: mode)
        for i in result.layers.indices {
            try Task.checkCancellation()
            if format == .rgba8 { result.layers[i].narrowLayerMasks() }
            result.layers[i].constrain(projection, format: format, previous: nil, projectsExactSource: true)
        }
        result.colorMode = mode
        result.pixelFormat = format
        result.bitDepth = depth
        return result
    }

    package mutating func convertLegacyColorMode(to mode: ColorMode, depth: BitDepth) {
        if mode == .lab || colorMode == .lab {
            if let converted = try? convertingLabMode(to: mode, depth: depth) { self = converted }
            return
        }
        guard exact16BitEditingUnavailableReason == nil else { return }
        let format = mode.pixelFormat(for: depth)
        if mode == colorMode || mode == .rgb {
            colorMode = mode
            convertPixelFormat(to: format)
        } else {
            let color = ModeProjection(mode: mode)
            for i in layers.indices {
                layers[i].constrain(color, format: format, previous: nil)
                if format == .rgba16u { layers[i].convertRasters(to: format) }
                if format == .rgba8 { layers[i].narrowLayerMasks() }
            }
        }
        pixelFormat = format
        colorMode = mode
        bitDepth = depth
    }

    /// Constrains newly edited pixels while preserving the storage of every untouched tile.
    package mutating func constrainEdits(since previous: Document) -> Bool {
        guard colorMode == previous.colorMode, colorMode == .grayscale || colorMode == .bitmap else { return false }
        // A profile command already projects its converted samples off the main actor.
        if usesGrayProfile, colorProfile.digest != previous.colorProfile.digest { return false }
        let color = ModeProjection(mode: colorMode, gray: colorProfile.graySpace)
        let before = Dictionary(uniqueKeysWithValues: previous.allLayers.map { ($0.id, $0) })
        var changed = false
        for i in layers.indices {
            if layers[i].constrain(color, format: pixelFormat, previous: before) { changed = true }
        }
        return changed
    }

    /// Projects imported or pasted content before it enters the document.
    package func constrainedLayer(_ source: Layer) -> Layer {
        guard colorMode != .rgb else { return source }
        var layer = source
        if colorMode == .lab {
            layer.convertRasters(to: pixelFormat)
        } else {
            layer.constrain(ModeProjection(mode: colorMode, gray: colorProfile.graySpace), format: pixelFormat, previous: nil)
        }
        return layer
    }

    /// `fill` with its pattern in this document's colors and depth, as Fill with Pattern paints it.
    package func constrainPatternFill(_ fill: PatternFill) -> PatternFill {
        var layer = Layer(name: "", content: .patternFill(fill))
        layer.convertRasters(to: pixelFormat)
        guard case .patternFill(let result) = constrainedLayer(layer).content else { return fill }
        return result
    }
}

private struct ModeProjection: @unchecked Sendable {
    let mode: ColorMode
    let gray: GrayWorkingSpace?

    init(mode: ColorMode, gray: GrayWorkingSpace? = nil) {
        self.mode = mode
        self.gray = gray
    }

    func color(_ rgba: RGBA) -> RGBA {
        if let gray { return gray.constrain(rgba) }
        return mode.constrained(rgba)
    }

    func skips(_ tile: Tile) -> Bool {
        if tile.format == .rgba16u {
            if let bits = tile.uniformPixelBits { return keepsExactWord(bits) }
            return tile.withUnsafeBytes { bytes in
                // Check eight packed pixels at a time. Only the two color comparisons matter.
                bytes.bindMemory(to: SIMD8<UInt64>.self).allSatisfy { words in
                    ((words ^ (words &>> 16)) & 0xffff_ffff) == .zero
                }
            }
        }
        guard gray != nil, let bits = tile.uniformPixelBits else { return false }
        switch tile.format {
        case .rgba8: return (bits ^ (bits >> 8)) & 0xffff == 0
        case .rgba16f: return (bits ^ (bits >> 16)) & 0xffff_ffff == 0
        case .rgba16u, .rgba32f: return false
        }
    }

    private func keepsExactWord(_ word: UInt64) -> Bool {
        (word ^ (word >> 16)) & 0xffff_ffff == 0
    }

    func tile(_ bytes: UnsafeMutableRawPointer, format: PixelFormat) -> Bool {
        if format == .rgba16u {
            let words = bytes.assumingMemoryBound(to: SIMD4<UInt16>.self)
            var modified = false
            for i in 0..<(Tile.size * Tile.size) {
                let pixel = words[i]
                if pixel.x == pixel.y, pixel.y == pixel.z { continue }
                let color = RGBA(r: Float(pixel.x) / 65535, g: Float(pixel.y) / 65535, b: Float(pixel.z) / 65535)
                let code = Exact16.quantize(self.color(color).r)
                words[i] = SIMD4(code, code, code, pixel.w)
                modified = true
            }
            return modified
        }
        if format == .rgba8, let gray {
            let rgba = bytes.assumingMemoryBound(to: UInt8.self)
            var modified = false
            for i in stride(from: 0, to: Tile.size * Tile.size * 4, by: 4) {
                let r = rgba[i], g = rgba[i + 1], b = rgba[i + 2]
                if r == g, g == b { continue }
                let code = gray.constrain(RGBA(r: Float(r) / 255, g: Float(g) / 255, b: Float(b) / 255, a: 1)).r
                let value = UInt8((code * 255).rounded())
                rgba[i] = value
                rgba[i + 1] = value
                rgba[i + 2] = value
                modified = true
            }
            return modified
        }
        var modified = false
        for i in 0..<(Tile.size * Tile.size) {
            let current = PixelConversion.read(bytes, at: i, format: format)
            let converted = pixel(current)
            if converted != current {
                PixelConversion.write(converted, to: bytes, at: i, format: format)
                modified = true
            }
        }
        return modified
    }

    func pixel(_ pixel: SIMD4<Float>) -> SIMD4<Float> {
        guard pixel.w > 0 else { return .zero }
        if mode == .grayscale, pixel.x == pixel.y, pixel.y == pixel.z { return pixel }
        if mode == .bitmap, pixel.x == pixel.y, pixel.y == pixel.z, pixel.x == 0 || pixel.x == pixel.w { return pixel }
        return color(RGBA(premultiplied: pixel)).premultiplied
    }
}

private extension Layer {
    @discardableResult
    mutating func constrain(_ projection: ModeProjection, format destination: PixelFormat, previous: [LayerID: Layer]?,
                            projectsExactSource: Bool = false) -> Bool {
        var changed = false
        editTree { layer in
            if layer.constrainLayer(projection, format: destination, previous: previous, projectsExactSource: projectsExactSource) {
                changed = true
            }
        }
        return changed
    }

    private mutating func constrainLayer(_ projection: ModeProjection, format destination: PixelFormat,
                                         previous: [LayerID: Layer]?, projectsExactSource: Bool) -> Bool {
        let baseline = previous?[id]
        var changed = false
        if let style, style != baseline?.style {
            var projected = style.mappingColors(projection.color)
            if let overlay = style.patternOverlay {
                projected.patternOverlay?.fill = overlay.fill.mappingColors(to: destination, projection.color)
            }
            if projected != style {
                self.style = projected
                changed = true
            }
        }
        if var board = artboard, case .color(let color) = board.background,
           board.background != baseline?.artboard?.background {
            let projected = projection.color(color)
            if projected != color {
                board.background = .color(projected)
                artboard = board
                changed = true
            }
        }
        if children != nil { return changed }

        let old = baseline?.raster?.surface
        withRaster { raster in
            let source = raster.surface.format
            let format = destination == .rgba16u || (source == .rgba16u && !projectsExactSource && projection.mode == .grayscale)
                ? source : destination
            if previous == nil, projection.gray == nil, format != .rgba16u {
                raster.surface = raster.surface.mapPixels(to: format, projection.pixel)
                if projectsExactSource { raster.declaredExtent = nil }
                changed = true
                return
            }
            if raster.surface.format == format, raster.surface.storageRevision == old?.storageRevision { return }
            if raster.surface.format != format {
                raster.surface = raster.surface.converted(to: format)
                changed = true
            }
            let coordinates = raster.surface.tiles.compactMap { coordinate, tile in
                tile.version == old?.tiles[coordinate]?.version || projection.skips(tile) ? nil : coordinate
            }
            let lanes = max(1, min(ProcessInfo.processInfo.activeProcessorCount, coordinates.count / 4))
            let edits = raster.surface.editIndependentTiles(at: coordinates, lanes: lanes) { _, bytes in
                projection.tile(bytes, format: format)
            }
            changed = changed || !edits.isEmpty
        }
        switch content {
        case .solidColor(let color):
            let value = projection.color(color)
            if value != color { content = .solidColor(value); changed = true }
        case .gradientFill(let fill):
            let value = fill.mappingColors(projection.color)
            if value != fill { content = .gradientFill(value); changed = true }
        case .patternFill(let fill):
            if case .patternFill(let old)? = baseline?.content, old.storage == fill.storage { break }
            let value = fill.mappingColors(to: destination, projection.color)
            if value != fill { content = .patternFill(value); changed = true }
        case .adjustment(let adjustment):
            if case .adjustment(let old)? = baseline?.content, old == adjustment { break }
            let value = adjustment.mappingColors(projection.color)
            if value != adjustment { content = .adjustment(value); changed = true }
        case .text(let text, let raster):
            let value = text.mappingColors(projection.color)
            if value != text {
                content = .text(value, rendered: raster)
                changed = true
            }
        case .shape(var shape, let raster):
            let fill = shape.fill.map(projection.color), stroke = shape.stroke.map(projection.color)
            if fill != shape.fill || stroke != shape.stroke {
                shape.fill = fill
                shape.stroke = stroke
                content = .shape(shape, rendered: raster)
                changed = true
            }
        default: break
        }
        return changed
    }
}
