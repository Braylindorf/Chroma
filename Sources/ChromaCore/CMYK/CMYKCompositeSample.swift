import Foundation
import simd

/// Associated Float32 process color for merged sampling and interchange.
public struct AssociatedInks: Sendable {
    public var ink = SIMD4<Float>.zero
    public var alpha: Float = 0
    public init() {}

    public init(_ sample: CMYKSample, format: CMYKFormat) {
        let scale = 1 / Float(format.maximum)
        alpha = Float(sample.alpha) * scale
        ink = SIMD4<Float>(sample.ink) * (scale * alpha)
    }

    public var straight: SIMD4<Float> { alpha > 0 ? ink / alpha : .zero }

    public func quantized(to format: CMYKFormat) -> CMYKSample {
        let maximum = Float(format.maximum)
        let values = simd_clamp(straight, .zero, .one) * maximum
        return CMYKSample(ink: SIMD4<UInt16>(values.rounded(.toNearestOrAwayFromZero)), alpha: UInt16((clamp(alpha, 0, 1)*maximum).rounded()))
    }

    public mutating func composite(_ source: Self, opacity: Float) {
        let a = source.alpha * opacity
        ink = source.ink * opacity + ink * (1-a)
        alpha = a + alpha * (1-a)
    }

    /// Blend into the base's straight plate colors, keeping the result associated
    /// with the base's coverage. Multiplying through by alpha avoids unassociation.
    fileprivate mutating func compositeClip(_ source: Self, opacity: Float) {
        let a = source.alpha * opacity
        ink = source.ink * (opacity * alpha) + ink * (1-a)
    }
}

public enum CMYKDocumentError: LocalizedError {
    case missingProfile, mixedStorage, unsupportedLayer(String)
    case invalidMergeLayers, lockedMaskApplication
    public var errorDescription: String? {
        switch self {
        case .missingProfile: "The CMYK document requires an ICC profile and an 8- or 16-bit depth."
        case .mixedStorage: "The layer storage does not match the document's process channels."
        case .invalidMergeLayers: "Choose layers from the same group or the top-level stack."
        case .lockedMaskApplication: "Unlock pixels and transparency to apply the layer mask."
        case .unsupportedLayer(let name): "“\(name)” uses a layer feature unavailable in native CMYK."
        }
    }
}

public extension Document {
    /// Validate once per render/export plan, including hidden layers which must survive layered save.
    func validateInkStack() throws {
        guard let format = inkFormat, cmykProfile != nil else { throw CMYKDocumentError.missingProfile }
        for value in [foregroundInk, backgroundInk].compactMap({ $0 }) {
            guard value.alpha <= format.maximum, value.ink.max() <= format.maximum else { throw CMYKDocumentError.mixedStorage }
        }
        for layer in allLayers {
            guard layer.artboard == nil, layer.style?.isEmpty != false,
                  layer.opacity.isFinite, (0...1).contains(layer.opacity),
                  layer.fillOpacity.isFinite, (0...1).contains(layer.fillOpacity)
            else { throw CMYKDocumentError.unsupportedLayer(layer.name) }
            switch layer.content {
            case .inks(let r):
                guard r.format == format else { throw CMYKDocumentError.mixedStorage }
                guard layer.blendMode == .normal else { throw CMYKDocumentError.unsupportedLayer(layer.name) }
            case .group where layer.blendMode == .normal || layer.blendMode == .passThrough: break
            default: throw CMYKDocumentError.unsupportedLayer(layer.name)
            }
        }
    }

    /// Sample a validated Normal stack before any display transform.
    func mergedInks(at point: IntPoint) -> AssociatedInks {
        mergedInkRow(at: point, width: 1)[0]
    }

    /// Composites a scanline of a validated native stack. Each sparse tile is looked up once
    /// per intersecting span, including for a layer placed at a non-tile-aligned offset.
    func mergedInkRow(at origin: IntPoint, width: Int) -> [AssociatedInks] {
        Self.inkRow(layers, at: origin, width: width, word: bitDepth == .sixteen)
    }

    internal static func inkRow(_ layers: [Layer], at origin: IntPoint, width: Int, word: Bool) -> [AssociatedInks] {
        guard width > 0 else { return [] }
        func row(_ layers: [Layer]) -> [AssociatedInks] {
            var output = Array(repeating: AssociatedInks(), count: width)
            var start = 0
            while start < layers.count {
                let run = Layer.clippingRun(in: layers, startingAt: start)
                start = run.upperBound
                let base = layers[run.lowerBound]
                guard base.contributesInks else { continue }
                let clips = layers[run.dropFirst()].filter(\.contributesInks)
                if clips.isEmpty {
                    draw(base, into: &output, clipped: false)
                } else {
                    var chain = Array(repeating: AssociatedInks(), count: width)
                    draw(base, into: &chain, clipped: false)
                    for clip in clips { draw(clip, into: &chain, clipped: true) }
                    for x in 0..<width { output[x].composite(chain[x], opacity: 1) }
                }
            }
            return output
        }

        func draw(_ layer: Layer, into output: inout [AssociatedInks], clipped: Bool) {
            let opacity = layer.opacity * layer.fillOpacity
            let coverage = LayerCoverage(layer)
            func blend(_ source: AssociatedInks, at x: Int) {
                let strength = opacity * coverage.value(at: IntPoint(x: origin.x+x, y: origin.y), word: word)
                if clipped { output[x].compositeClip(source, opacity: strength) }
                else { output[x].composite(source, opacity: strength) }
            }
            if let group = layer.children {
                // Normal source-over is associative, so pass-through ink groups can isolate too.
                let source = row(group)
                for x in 0..<width { blend(source[x], at: x) }
            } else if let raster = layer.inkRaster {
                let local = origin - raster.offset
                let tileY = floorDiv(local.y, Tile.size)
                let rowIndex = (local.y - tileY * Tile.size) * Tile.size
                var x = 0
                while x < width {
                    let tileX = floorDiv(local.x+x, Tile.size)
                    let column = local.x+x - tileX*Tile.size
                    let count = min(Tile.size-column, width-x)
                    if let tile = raster.tiles[TileCoord(x: tileX, y: tileY)] {
                        for i in 0..<count {
                            if !clipped || output[x+i].alpha > 0 {
                                blend(AssociatedInks(tile.sample(at: rowIndex+column+i), format: raster.format), at: x+i)
                            }
                        }
                    }
                    x += count
                }
            }
        }
        return row(layers)
    }
}

package extension Layer {
    /// The bottom sibling is a base even when it carries a clipping flag. Visibility
    /// is evaluated after finding the run, so a hidden base never exposes its clips.
    static func clippingRun(in siblings: [Layer], startingAt base: Int) -> Range<Int> {
        var end = base + 1
        while end < siblings.count && siblings[end].isClippingMask { end += 1 }
        return base..<end
    }

    static func clippingRun(in siblings: [Layer], containing index: Int) -> Range<Int> {
        var base = index
        while base > 0 && siblings[base].isClippingMask { base -= 1 }
        return clippingRun(in: siblings, startingAt: base)
    }

    var contributesInks: Bool { isVisible && opacity > 0 && fillOpacity > 0 }
}
