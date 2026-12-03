import ChromaCore

struct AreaPaintResult: Sendable {
    let image: PaintImage
    let dirty: IntRect?

    init(destination: PaintDestination, layer: Layer, dirty: IntRect?) {
        if destination.isMask, let mask = layer.mask {
            image = .mask(mask)
        } else if let raster = layer.raster {
            image = .raster(raster)
        } else {
            image = destination.original
        }
        self.dirty = dirty
    }
}

extension PaintDestination {
    /// Renders from the captured base into a worker-owned copy of the initial layer.
    func render(into layer: inout Layer, in region: IntRect, mode: BlendMode, opacity: Float,
                dither: ((Int, Int) -> Float)? = nil, preservingTransparency: Bool = false,
                maskCoverage: ((Int, Int) -> Float)? = nil, maskExtent: IntRect? = nil, color: (Int, Int) -> SIMD4<Float>) -> IntRect? {
        let area = region.intersection(selectionBounds)
        guard !area.isEmpty, opacity > 0 else { return nil }
        var changed = false
        let selected = selection
        let preserve = preserveTransparency || preservingTransparency
        if isMask {
            guard var mask = layer.mask else { return nil }
            layer.mask = nil
            let unexpanded = mask.containPaintArea(area, canvas: maskExtent ?? selectionBounds)
            let origin = mask.origin, stride = mask.size.width
            func paint<T: Equatable>(_ pixels: UnsafeMutableBufferPointer<T>, quantize: (SIMD4<Float>) -> T) -> Bool {
                var changed = false
                for y in area.minY..<area.maxY {
                    for x in area.minX..<area.maxX {
                        let k = (maskCoverage?(x, y) ?? selected?.value(x, y) ?? 1) * opacity
                        if k == 0 { continue }
                        let src = grayPaint(color(x, y))
                        if src.w == 0 { continue }
                        let dst = original.pixel(x, y)
                        let result = quantize(composite(src, dst, x, y, k, mode: mode, preserve: false))
                        let i = (y - origin.y) * stride + x - origin.x
                        if pixels[i] == result { continue }
                        pixels[i] = result
                        changed = true
                    }
                }
                return changed
            }
            if mask.is16Bit {
                changed = mask.wordBuffer?.data.withUnsafeMutableBufferPointer { pixels in
                    paint(pixels) { Exact16.quantize(RGBA(premultiplied: $0).luma) }
                } ?? false
            } else {
                changed = mask.buffer.data.withUnsafeMutableBufferPointer { paint($0, quantize: maskValue) }
            }
            if changed { mask.touch() }
            layer.mask = changed ? mask : unexpanded ?? mask
        } else if case .raster(let base) = original, base.surface.format == .rgba16u {
            layer.withPixels { raster in
                let previousRevision = raster.surface.storageRevision
                raster.editExact16(in: area, allocatedOnly: preserve) { point, previous in
                    let k = (selected?.value(point.x, point.y) ?? 1) * opacity
                    guard k > 0 else { return previous }
                    let source = color(point.x, point.y)
                    let paint = Exact16Paint(source: source, mode: mode, preserveTransparency: preserve, gray: exact16Gray)
                    return paint.pixel(over: previous, coverage: k,
                                       noise: mode == .dissolve ? paintNoise(point.x, point.y) : 0)
                }
                changed = raster.surface.storageRevision != previousRevision
            }
        } else if case .raster(let base) = original {
            layer.withPixels { raster in
                let offset = raster.offset
                let selectionStride = selected?.width ?? 0
                withOptionalBuffer(selected?.data) { selection in
                    for coord in TiledSurface.tileCoords(covering: area.offsetBy(dx: -offset.x, dy: -offset.y)) {
                        let tile = TiledSurface.tileRect(coord).offset(by: offset)
                        let rect = area.intersection(tile)
                        let original = base.surface.tiles[coord]
                        if preserve && original == nil { continue }
                        let tileChanged = raster.editPaintTile(coord) { live in
                            func paint(from initial: PaintTileSource?) -> Bool {
                                var changed = false
                                for y in rect.minY..<rect.maxY {
                                    var i = (y - tile.y) * Tile.size + rect.x - tile.x
                                    var s = y * selectionStride + rect.x
                                    for x in rect.minX..<rect.maxX {
                                        defer { i += 1; s += 1 }
                                        let k = selection.isEmpty ? opacity : Float(selection[s]) * opacity / 255
                                        if k == 0 { continue }
                                        let src = color(x, y)
                                        if src.w == 0 { continue }
                                        let dst = initial?.read(i) ?? .zero
                                        let result = composite(src, dst, x, y, k, mode: mode, preserve: preserve)
                                        let noise = live.format == .rgba8 && result != dst ? dither?(x, y) ?? 0 : 0
                                        if live.write(result, at: i, dither: noise) { changed = true }
                                    }
                                }
                                return changed
                            }
                            return original?.withPaintSource { paint(from: $0) } ?? paint(from: nil)
                        }
                        changed = changed || tileChanged
                    }
                }
            }
        }
        return changed ? area : nil
    }

    @inline(__always)
    private func composite(_ src: SIMD4<Float>, _ dst: SIMD4<Float>, _ x: Int, _ y: Int, _ opacity: Float,
                           mode: BlendMode, preserve: Bool) -> SIMD4<Float> {
        paintComposite(src, over: dst, mode: mode, opacity: opacity,
                       preserveTransparency: preserve, noise: mode == .dissolve ? paintNoise(x, y) : 0)
    }
}
