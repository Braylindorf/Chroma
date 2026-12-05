import ChromaCore
import CoreGraphics

/// Geometry and command dispatch shared by the Artboard tool and options bar.
public enum ArtboardTools {
    @MainActor
    static func make(_ id: ToolID) -> (any Tool)? { id == .artboard ? ArtboardTool() : nil }

    /// Finds the active board, including when one of its descendants is active.
    public static func active(in document: Document) -> Layer? {
        guard let id = document.activeLayerID, let root = document.indexPath(of: id)?.first else { return nil }
        let layer = document.layers[root]
        return layer.artboard == nil ? nil : layer
    }

    /// Adds a board at the configured size next to the active board, where space allows.
    @MainActor
    public static func add(in document: inout Document, size: IntSize, background: Artboard.Background) {
        guard document.colorMode != .cmyk, !document.bounds.isEmpty else { return }
        let bounds = document.bounds
        let width = clamp(size.width, 1, bounds.width), height = clamp(size.height, 1, bounds.height)
        let previous = active(in: document)?.artboard?.rect.intersection(bounds)
        var rect = IntRect(x: 0, y: 0, width: width, height: height)
        if let previous, !previous.isEmpty {
            if width <= bounds.maxX - previous.maxX {
                rect.x = previous.maxX
                rect.y = min(previous.y, bounds.maxY - height)
            } else if height <= bounds.maxY - previous.maxY {
                rect.x = min(previous.x, bounds.maxX - width)
                rect.y = previous.maxY
            }
        }
        insert(in: &document, rect: rect, background: background, adoptingSelection: false)
    }

    /// Clamps the new size to the canvas, preserving the top-left when there is room.
    public static func resized(_ rect: IntRect, to size: IntSize, within canvas: IntRect) -> IntRect {
        guard !canvas.isEmpty else { return rect }
        let width = clamp(size.width, 1, canvas.width), height = clamp(size.height, 1, canvas.height)
        return IntRect(x: clamp(rect.x, canvas.minX, canvas.maxX - width),
                       y: clamp(rect.y, canvas.minY, canvas.maxY - height), width: width, height: height)
    }

    /// Projects a custom background to the document's working color mode.
    public static func background(_ background: Artboard.Background, in document: Document) -> Artboard.Background {
        if case .color(let color) = background { return .color(document.constrainColor(color)) }
        return background
    }

    /// Encodes a custom color from the shared tool options for managed Grayscale.
    package static func backgroundFromInterface(_ background: Artboard.Background, in document: Document) -> Artboard.Background {
        if case .color(let color) = background { return .color(document.grayCodeFromInterface(color)) }
        return background
    }

    @MainActor
    static func insert(in document: inout Document, rect: IntRect, background: Artboard.Background,
                       adoptingSelection: Bool) {
        guard document.colorMode != .cmyk else { return }
        let rect = rect.intersection(document.bounds)
        guard !rect.isEmpty else { return }
        let name = document.nextLayerName(prefix: "Artboard")
        let board = Artboard(rect: rect, background: self.background(background, in: document))
        let selected = document.selectedLayerIDs
        let bounds = document.bounds
        var children: [Layer] = []
        if adoptingSelection, !selected.isEmpty {
            document.layers.removeAll { layer in
                guard selected.contains(layer.id), layer.artboard == nil, overlaps(layer, rect, canvas: bounds) else {
                    return false
                }
                children.append(layer)
                return true
            }
        }
        let layer = Layer.artboard(name, board, children: children)
        document.layers.append(layer)
        document.setActiveLayer(layer.id)
    }

    private static func overlaps(_ layer: Layer, _ rect: IntRect, canvas: IntRect) -> Bool {
        if let clip = LayerCoverage(layer).vector, clip.effectiveOutside == 0, !clip.effectiveBounds.intersects(rect) { return false }
        if let raster = layer.raster {
            let local = rect.offset(by: .zero - raster.offset)
            guard raster.surface.allocatedBounds?.intersects(local) == true else { return false }
            // Inspect intersecting tiles and stop as soon as one has content in the board's bounds.
            for (coord, tile) in raster.surface.tiles {
                let tileRect = TiledSurface.tileRect(coord)
                if tileRect.intersects(local),
                   tile.opaqueBounds()?.offset(by: tileRect.origin).intersects(local) == true { return true }
            }
            return false
        }
        if let children = layer.children { return children.contains { overlaps($0, rect, canvas: canvas) } }
        switch layer.content {
        case .adjustment, .solidColor, .gradientFill, .patternFill:
            guard let mask = layer.mask, mask.isEnabled, mask.defaultValue == 0 else { return canvas.intersects(rect) }
            return mask.bounds.offset(by: mask.origin).intersects(rect)
        default:
            return false
        }
    }

    /// Where a board's top left corner can go: anywhere that keeps the board inside the canvas. If a crop leaves a
    /// board partly outside, movement can bring it back in without pushing any edge further out.
    public static func positions(for rect: IntRect, in canvas: IntRect) -> (x: ClosedRange<Int>, y: ClosedRange<Int>) {
        (min(rect.x, canvas.minX)...max(rect.x, canvas.maxX - rect.width), min(rect.y, canvas.minY)...max(rect.y, canvas.maxY - rect.height))
    }

    /// The part of a move that keeps the board at one of its `positions`.
    static func travel(_ delta: IntPoint, for rect: IntRect, in canvas: IntRect) -> IntPoint {
        let allowed = positions(for: rect, in: canvas)
        return IntPoint(x: clamp(delta.x, allowed.x.lowerBound - rect.x, allowed.x.upperBound - rect.x),
                        y: clamp(delta.y, allowed.y.lowerBound - rect.y, allowed.y.upperBound - rect.y))
    }

    /// Moving the board moves its entire local layer stack by changing offsets and editable vector coordinates.
    package static func translate(_ layer: inout Layer, by delta: IntPoint) {
        guard delta != .zero else { return }
        // A whole-pixel move reuses raster tiles and vector caches at the shifted origin.
        let translation = CGAffineTransform(translationX: Double(delta.x), y: Double(delta.y))
        _ = layer.mapPatternFill(by: translation, linkedOnly: true)
        _ = layer.mapPatternOverlay(by: translation, linkedOnly: true)
        VectorMaskGeometry.translate(&layer, by: delta)
        layer.withRaster { $0.offset = $0.offset + delta }
        switch layer.content {
        case .text(var text, let rendered):
            text.origin = text.origin + delta.cgPoint
            layer.content = .text(text, rendered: rendered)
        case .shape(var shape, let rendered):
            shape.transform = shape.transform.concatenating(CGAffineTransform(translationX: Double(delta.x), y: Double(delta.y)))
            layer.content = .shape(shape, rendered: rendered)
        case .group:
            if var board = layer.artboard {
                board.rect = board.rect.offset(by: delta)
                layer.artboard = board
            }
        default:
            break
        }
        if var mask = layer.mask {
            mask.origin = mask.origin + delta
            mask.touch()
            layer.mask = mask
        }
        layer.withChildren { children in
            for index in children.indices { translate(&children[index], by: delta) }
        }
    }
}
