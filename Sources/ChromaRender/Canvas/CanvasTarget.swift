import ChromaCore
import CoreGraphics

/// Maps a bounded texture to a document-aligned sampling grid. The viewport may move within
/// the padded region without a composite. A new region can reuse overlapping texels.
struct CanvasTarget: Equatable, Sendable {
    let rect: IntRect
    let size: IntSize
    let grid: DisplayGrid

    init(rect: IntRect, size: IntSize, grid: DisplayGrid = .full) {
        self.rect = rect
        self.size = size
        self.grid = grid
    }

    init(rect: IntRect, grid: DisplayGrid) {
        self.init(rect: rect, size: grid.covering(rect).size, grid: grid)
    }

    var samplingRect: IntRect { grid.documentRect(grid.covering(rect)) }

    var coarser: Self {
        Self(rect: rect, grid: DisplayGrid(factor: min(grid.factor * 2, Tile.size)))
    }

    /// Keep the whole transformed stack in one frame when many layers cover the viewport.
    /// Each layer still goes through its normal compositor pass at the shared display level.
    func forTransform(layerCount: Int) -> Self {
        guard layerCount > 1 else { return self }
        let texelBudget = 7_500_000
        var target = self
        while target.grid.factor < Tile.size && target.size.area > texelBudget / layerCount {
            target = target.coarser
        }
        return target
    }

    /// A first frame for large visible areas. Keep the document grid so the next
    /// frame can refine it in place on screen.
    var initialFrame: Self {
        guard rect.area > 4_194_304, size.area > 750_000, grid.factor < Tile.size else { return self }
        return coarser
    }

    static func overview(_ canvas: IntRect, maxSide: Int) -> Self {
        var grid = DisplayGrid.full
        while max(grid.covering(canvas).width, grid.covering(canvas).height) > maxSide && grid.factor < Tile.size {
            grid = DisplayGrid(factor: grid.factor * 2)
        }
        return Self(rect: canvas, grid: grid)
    }

    static func covering(_ canvas: IntRect, viewport: Viewport, viewSize: CGSize, drawableSize: CGSize) -> Self {
        let view = CGRect(origin: .zero, size: viewSize)
        let inDocument = view.applying(viewport.transform(viewSize: viewSize).inverted())
        let visible = IntRect(enclosing: inDocument).intersection(canvas)
        guard !visible.isEmpty else { return overview(canvas, maxSide: 1024) }
        let backingScale = max(drawableSize.width / max(viewSize.width, 1),
                               drawableSize.height / max(viewSize.height, 1), 1)
        let projected = viewport.zoom * max(1, viewport.pixelAspect) * backingScale
        var factor = 1
        // Leave modest minification to the presentation mipmaps to retain source detail.
        while projected * CGFloat(factor) < 2.0 / 3.0 && factor < Tile.size { factor *= 2 }

        let padding = max(96, factor * 2)
        let step = max(128, factor * 8)
        let x = floorDiv(visible.minX - padding, step) * step
        let y = floorDiv(visible.minY - padding, step) * step
        let right = -floorDiv(-visible.maxX - padding, step) * step
        let bottom = -floorDiv(-visible.maxY - padding, step) * step
        let region = IntRect(x: x, y: y, width: right - x, height: bottom - y).intersection(canvas)
        while (DisplayGrid(factor: factor).covering(region).area > 4_194_304
               || max(region.width, region.height) > Compositor.textureLimit * factor) && factor < Tile.size {
            factor *= 2
        }
        return Self(rect: region, grid: DisplayGrid(factor: factor))
    }
}
