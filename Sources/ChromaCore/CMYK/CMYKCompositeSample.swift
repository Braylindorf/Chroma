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
            guard layer.artboard == nil, layer.style?.isEmpty != false, layer.knockout == .none,
                  layer.transparencyShapesLayer, layer.blendsClippedLayersAsGroup, !layer.blendsInteriorEffectsAsGroup,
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
        // A channel encoder can ask for a row on any dispatch thread. Keep unfinished
        // group rows here instead of retaining a pair of call frames for each ancestor.
        struct Row {
            let layers: [Layer]
            var output: [AssociatedInks]
            var chain: [AssociatedInks] = []
            var run = 0..<0
            var index = 0
        }
        let clear = Array(repeating: AssociatedInks(), count: width)
        var row = Row(layers: layers, output: clear)
        var parents: [Row] = []
        while true {
            let group: [AssociatedInks]?
            if row.index == row.layers.count {
                guard let parent = parents.popLast() else { return row.output }
                group = row.output
                row = parent
            } else {
                if row.index == row.run.upperBound {
                    row.run = Layer.clippingRun(in: row.layers, startingAt: row.index)
                    guard row.layers[row.index].contributesInks else {
                        row.index = row.run.upperBound
                        continue
                    }
                    if row.run.count > 1 { row.chain = clear }
                }
                if row.layers[row.index].contributesInks, let children = row.layers[row.index].children {
                    parents.append(row)
                    row = Row(layers: children, output: clear)
                    continue
                }
                group = nil
            }
            let layer = row.layers[row.index]
            if layer.contributesInks {
                if row.chain.isEmpty {
                    draw(layer, group: group, into: &row.output, clipped: false)
                } else {
                    draw(layer, group: group, into: &row.chain, clipped: row.index != row.run.lowerBound)
                }
            }
            row.index += 1
            if row.index == row.run.upperBound, !row.chain.isEmpty {
                for x in 0..<width { row.output[x].composite(row.chain[x], opacity: 1) }
                row.chain = []
            }
        }

        func draw(_ layer: Layer, group: [AssociatedInks]?, into output: inout [AssociatedInks], clipped: Bool) {
            let opacity = layer.opacity * layer.fillOpacity
            let coverage = LayerCoverage(layer)
            func blend(_ source: AssociatedInks, at x: Int) {
                let strength = opacity * coverage.value(at: IntPoint(x: origin.x+x, y: origin.y), word: word)
                if clipped { output[x].compositeClip(source, opacity: strength) }
                else { output[x].composite(source, opacity: strength) }
            }
            if let source = group {
                // Normal source-over is associative, so pass-through ink groups can isolate too.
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
