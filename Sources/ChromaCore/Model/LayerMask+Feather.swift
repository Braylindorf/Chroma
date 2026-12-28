extension LayerMask {
    /// At a canvas edge, repeat the last stored sample before blurring. A mask that ends
    /// inside the canvas still feathers into its default. Never change the stored samples.
    func extendEdges(of canvas: IntSize, in cells: IntRect, step: Int, values: inout [Double]) {
        let stored = bounds.offset(by: origin)
        guard !stored.isEmpty, !adjustments.boxWidths.isEmpty else { return }
        let left = stored.minX == 0 && cells.minX < 0
        let top = stored.minY == 0 && cells.minY < 0
        let right = stored.maxX == canvas.width && cells.maxX * step > canvas.width
        let bottom = stored.maxY == canvas.height && cells.maxY * step > canvas.height
        guard left || top || right || bottom else { return }

        // The grid already contains the default for each missing pixel. Replace its
        // contribution, including partial cells where a row or column ends mid-cell.
        let outside = Int(defaultValue) * 257
        let scale = 1 / Double(65535 * step * step)
        for y in cells.minY..<cells.maxY {
            let py = y * step
            let rows = top && py < 0 ? step : bottom ? clamp(py + step - canvas.height, 0, step) : 0
            let edgeY = py < 0 ? 0 : canvas.height - 1
            for x in cells.minX..<cells.maxX {
                let px = x * step
                let columns = left && px < 0 ? step : right ? clamp(px + step - canvas.width, 0, step) : 0
                guard columns > 0 || rows > 0 else { continue }
                let edgeX = px < 0 ? 0 : canvas.width - 1
                var delta = 0
                if columns > 0 {
                    for row in py..<(py + step - rows) {
                        delta += (Int(code(atDocument: IntPoint(x: edgeX, y: row))) - outside) * columns
                    }
                }
                if rows > 0 {
                    for column in px..<(px + step) {
                        let sample = columns > 0 && column >= px + step - columns ? edgeX : column
                        delta += (Int(code(atDocument: IntPoint(x: sample, y: edgeY))) - outside) * rows
                    }
                }
                values[(y - cells.y) * cells.width + x - cells.x] += Double(delta) * scale
            }
        }
    }
}
