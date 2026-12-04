import Foundation
import PrismColorCore

extension Document {
    /// Availability for commands that read or remove native samples from the active layer.
    package func inkClipboardReason(removing: Bool, maskTarget: Bool) -> String? {
        inkClipboardReason(layer: activeLayerID, removing: removing, maskTarget: maskTarget)
    }

    private func inkClipboardReason(layer id: LayerID?, removing: Bool, maskTarget: Bool) -> String? {
        if let reason = InkOperation.clipboard.reason(mode: colorMode, depth: bitDepth) { return reason }
        if maskTarget { return "Select the layer’s pixels to edit its CMYK plates." }
        guard let id, let layer = layer(id), let raster = layer.inkRaster, raster.format == inkFormat else {
            return "Select a CMYK pixel layer first."
        }
        if !isEffectivelyVisible(layer.id) { return "The layer is hidden." }
        if removing {
            if layer.locks.contains(.pixels) { return "The layer’s pixels are locked." }
            if layer.locks.contains(.transparency) { return "Transparency is locked." }
        }
        return nil
    }

    /// Copy the raw active plates or the visible composite. The rectangle is in document coordinates.
    package func copyingInks(merged: Bool, removing: Bool, maskTarget: Bool) throws -> (CMYKRaster, IntRect)? {
        if !merged, let reason = inkClipboardReason(removing: removing, maskTarget: maskTarget) { throw ColorError(reason) }
        try validateInkStack()
        if selection?.isEmpty == true { return nil }
        let region = selection?.bounds ?? bounds
        guard var raster = merged ? try rasterizingInks(in: region) : activeLayer?.inkRaster else { return nil }
        if let selection { raster.applyClipboardSelection(selection, keeping: true) }
        guard let occupied = raster.losslessBounds() else { return nil }
        return (raster, selection?.bounds ?? occupied)
    }

    /// Cut removes the selected part of the layer, including off-canvas samples when no selection exists.
    /// Clear uses the canvas when there is no selection, as it does for additive rasters.
    package mutating func removeClipboardInks(from id: LayerID?, selection: Selection?, maskTarget: Bool,
                                              canvasOnly: Bool) throws -> Bool {
        if let reason = inkClipboardReason(layer: id, removing: true, maskTarget: maskTarget) { throw ColorError(reason) }
        try validateInkStack()
        guard let id else { return false }
        let canvas = bounds
        var changed = false
        updateLayer(id) { layer in
            changed = layer.withInks { raster in
                let revision = raster.revision
                if let selection {
                    raster.applyClipboardSelection(selection, keeping: false)
                } else {
                    raster.clearClipboardInks(in: canvasOnly ? canvas : nil)
                }
                return raster.revision != revision
            } ?? false
        }
        return changed
    }
}

private extension CMYKRaster {
    mutating func applyClipboardSelection(_ selection: Selection, keeping: Bool) {
        guard let bounds = selection.bounds else { return }
        if keeping { clip(to: bounds) }
        let width = selection.mask.width
        selection.mask.data.withUnsafeBufferPointer { data in
            nonisolated(unsafe) let coverage = data
            editClipboardTiles(in: bounds) { point in
                let code = coverage[point.y * width + point.x]
                return keeping ? code : 255 - code
            }
        }
    }

    mutating func clearClipboardInks(in bounds: IntRect?) {
        if let bounds {
            editClipboardTiles(in: bounds, canDropWholeTile: true) { _ in 0 }
        } else if tiles.values.contains(where: \.hasSamples) {
            self = CMYKRaster(format: format, at: offset)
        }
    }

    mutating func editClipboardTiles(in area: IntRect, canDropWholeTile: Bool = false,
                                     weight: @escaping @Sendable (IntPoint) -> UInt8) {
        let offset = offset
        let coords = tiles.keys.filter { area.intersects(TiledSurface.tileRect($0).offset(by: offset)) }
        editIndependentTiles(at: coords) { _, rect, tile in
            guard var edited = tile, edited.hasSamples else { return false }
            tile = nil
            if canDropWholeTile, area.contains(rect) { return true }
            let format = edited.format
            let overlap = area.intersection(rect)
            let changed = edited.editPlanes { inks, alphas in
                func multiply<T: FixedWidthInteger & UnsignedInteger & SIMDScalar>(_: T.Type) -> Bool {
                    let ink = inks.bindMemory(to: SIMD4<T>.self), alpha = alphas.bindMemory(to: T.self)
                    var changed = false
                    for y in overlap.minY..<overlap.maxY {
                        var i = (y - rect.y) * Tile.size + overlap.x - rect.x
                        for x in overlap.minX..<overlap.maxX {
                            let code = weight(IntPoint(x: x, y: y))
                            if code == 0, alpha[i] != 0 || ink[i] != .zero {
                                ink[i] = .zero
                                alpha[i] = 0
                                changed = true
                            } else if code != 255, alpha[i] != 0 {
                                let reduced = T((UInt32(alpha[i]) * UInt32(code) + 127) / 255)
                                if reduced != alpha[i] { alpha[i] = reduced; changed = true }
                            }
                            i += 1
                        }
                    }
                    return changed
                }
                return format == .cmyk16 ? multiply(UInt16.self) : multiply(UInt8.self)
            }
            tile = edited.hasSamples ? edited : nil
            return changed
        }
    }
}
