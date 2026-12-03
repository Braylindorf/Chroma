import ChromaCore
import Foundation
import Metal

extension FilterEngine {
    func applyExact16Offset(to raster: inout RasterContent, dx: Int, dy: Int, wrap: Bool, canvas: IntRect,
                            affected: IntRect, selection: Selection?, gray: Bool) throws {
        let shift = Self.filterOffset(dx: dx, dy: dy, wrap: wrap, canvas: canvas)
        guard shift != .zero else { return }
        let baseline = raster
        try editExact16Bands(&raster, source: affected, affected: affected, filter: .offset(dx: dx, dy: dy, wrap: wrap),
                             generatesPixels: true) { frame, words, _, band in
            try renderExact16Offset(frame: frame, words: words, band: band, shift: shift, wrap: wrap,
                                    canvas: canvas, selection: selection, gray: gray) { area, address, stride in
                _ = baseline.copyExact16Words(in: area, to: address, pixelsPerRow: stride)
            }
        }
    }

    static func filterOffset(dx: Int, dy: Int, wrap: Bool, canvas: IntRect) -> IntPoint {
        let shift: IntPoint
        if wrap {
            func positiveRemainder(_ coordinate: Int, _ length: Int) -> Int {
                let remainder = coordinate % length
                return remainder < 0 ? remainder + length : remainder
            }
            shift = IntPoint(x: positiveRemainder(dx, canvas.width), y: positiveRemainder(dy, canvas.height))
        } else {
            shift = IntPoint(x: clamp(dx, -1_000_000_000, 1_000_000_000), y: clamp(dy, -1_000_000_000, 1_000_000_000))
        }
        return shift
    }

    func renderExact16Offset(frame: FilterFrame, words: any MTLBuffer, band: IntRect, shift: IntPoint,
                             wrap: Bool, canvas: IntRect, selection: Selection?, gray: Bool,
                             read: (IntRect, UnsafeMutableRawPointer, Int) -> Void) throws -> any MTLBuffer {
        let result = try frame.textures.exactOffsetWords(for: band, context: context)
        let address = result.contents()
        if wrap {
            address.copyMemory(from: words.contents(), byteCount: band.area * MemoryLayout<SIMD4<UInt16>>.stride)
            let wrappedArea = band.intersection(canvas)
            if !wrappedArea.isEmpty {
                let cutX = clamp(shift.x, wrappedArea.minX, wrappedArea.maxX)
                let cutY = clamp(shift.y, wrappedArea.minY, wrappedArea.maxY)
                let columns = [wrappedArea.minX..<cutX, cutX..<wrappedArea.maxX]
                let rows = [wrappedArea.minY..<cutY, cutY..<wrappedArea.maxY]
                for row in rows where !row.isEmpty {
                    for column in columns where !column.isEmpty {
                        let x = column.lowerBound, y = row.lowerBound
                        let fromX = x - shift.x + (x < shift.x ? canvas.width : 0)
                        let fromY = y - shift.y + (y < shift.y ? canvas.height : 0)
                        let source = IntRect(x: fromX, y: fromY, width: column.count, height: row.count)
                        let pixelOffset = (y - band.y) * band.width + x - band.x
                        read(source, address + pixelOffset * MemoryLayout<SIMD4<UInt16>>.stride, band.width)
                    }
                }
            }
        } else {
            read(band.offset(by: .zero - shift), address, band.width)
        }
        let texture = try frame.texture(band.size, slot: .input)
        try frame.decodeExact16(result, into: texture)
        return try frame.encodeExact16(texture, baseline: words, in: band,
                                      relativeTo: band.origin, selection: selection, gray: gray)
    }

    func applyExact16(to raster: inout RasterContent, source: IntRect, affected: IntRect, selection: Selection?,
                      padding: Int = 0, scale: Int = 1, gridOrigin: IntPoint = .zero, filter: Filter? = nil,
                      generatesPixels: Bool = false,
                      gray: Bool = false,
                      render: (FilterFrame, any MTLTexture, IntRect) throws -> any MTLTexture) throws {
        try editExact16Bands(&raster, source: source, affected: affected, padding: padding,
                             scale: scale, gridOrigin: gridOrigin, filter: filter, generatesPixels: generatesPixels) { frame, words, input, output in
            try renderExact16Filter(frame: frame, words: words, input: input, output: output,
                                    selection: selection, gray: gray, render: render)
        }
    }

    func renderExact16Filter(frame: FilterFrame, words: any MTLBuffer, input: IntRect, output: IntRect,
                             selection: Selection?, gray: Bool,
                             render: (FilterFrame, any MTLTexture, IntRect) throws -> any MTLTexture) throws -> (any MTLBuffer)? {
        let texture = try frame.texture(input.size, slot: .input)
        try frame.decodeExact16(words, into: texture)
        let filtered = try render(frame, texture, input)
        guard filtered !== texture else { return nil }
        return try frame.encodeExact16(filtered, baseline: words, in: output,
                                       relativeTo: input.origin, selection: selection, gray: gray)
    }

    // Bands meet at native tile rows. The halo is aligned to the whole-image Gaussian pyramid.
    func editExact16Bands(_ raster: inout RasterContent, source: IntRect, affected: IntRect,
                          padding: Int = 0, scale: Int = 1, gridOrigin: IntPoint = .zero, filter: Filter? = nil,
                          generatesPixels: Bool = false,
                          render: (FilterFrame, any MTLBuffer, IntRect, IntRect) throws -> (any MTLBuffer)?) throws {
        let baseline = raster
        var edited = raster
        try renderExact16Bands(source: source, affected: affected, padding: padding, scale: scale,
                               gridOrigin: gridOrigin, bandOriginY: baseline.offset.y, filter: filter,
                               generatesPixels: generatesPixels,
                               read: { baseline.copyExact16Words(in: $0, to: $1) },
                               write: { edited.writeExact16Words(in: $0, from: $1) }, render: render)
        raster = edited
    }

    func renderExact16Bands(source: IntRect, affected: IntRect, padding: Int = 0, scale: Int = 1,
                            gridOrigin: IntPoint = .zero, bandOriginY: Int = 0, filter: Filter? = nil,
                            generatesPixels: Bool = false,
                            read: (IntRect, UnsafeMutableRawPointer) -> Bool,
                            write: (IntRect, UnsafeRawPointer) throws -> Void,
                            render: (FilterFrame, any MTLBuffer, IntRect, IntRect) throws -> (any MTLBuffer)?) throws {
        guard !affected.isEmpty else { throw FilterError.notEditable("The selection misses the layer.") }
        var visible = false
        func run(_ input: IntRect, _ output: IntRect) throws {
            try withFilterFrame(format: .rgba32Float) { frame in
                let words = try frame.textures.exactWords(for: input, context: context)
                let hasAlpha = read(input, words.contents())
                guard hasAlpha || generatesPixels else { return }
                visible = true
                guard let result = try render(frame, words, input, output) else { return }
                try frame.complete()
                try write(output, result.contents())
            }
        }
        let targetHeight = max(Tile.size * 2, padding * 4)
        var y = affected.minY
        while y < affected.maxY {
            try Task.checkCancellation()
            let nextTileRow = floorDiv(y - bandOriginY + targetHeight, Tile.size) * Tile.size + bandOriginY
            let end = min(affected.maxY, nextTileRow)
            let output = IntRect(x: affected.x, y: y, width: affected.width, height: end - y)
            let lo = max(source.minY, gridOrigin.y + floorDiv(y - padding - gridOrigin.y, scale) * scale)
            let hi = min(source.maxY, end + padding)
            let input = IntRect(x: source.x, y: lo, width: source.width, height: hi - lo)
            if let filter, !filterTiles.fits(input.size) {
                // Keep the whole filter source as the outer boundary. A sub-tile near
                // this band's edge can read its halo from the adjacent band.
                try filterTiles.forEach(in: output, source: source, halo: filter.tileHalo,
                                        grid: filter.textureGrid, run)
            } else {
                try run(input, output)
            }
            y = end
        }
        guard visible else { throw FilterError.notEditable("There are no layer pixels in the filter area.") }
    }
}

extension FilterFrame {
    func exactSelectionBuffer(_ selection: Selection?, in output: IntRect) throws -> (any MTLBuffer)? {
        guard let selection else { return nil }
        let coverage = selection.mask.cropped(to: output)
        let mask = coverage.data.withUnsafeBytes { bytes in
            bytes.baseAddress.flatMap { context.device.makeBuffer(bytes: $0, length: bytes.count, options: .storageModeShared) }
        }
        guard let mask else { throw FilterError.gpu("Couldn’t allocate filter selection coverage.") }
        return mask
    }

    fileprivate func decodeExact16(_ words: any MTLBuffer, into texture: any MTLTexture) throws {
        try context.encodeFilterGrid("chroma_decode_exact16_filter", on: command,
                                     width: texture.width, height: texture.height) {
            $0.setTexture(texture, index: 0)
            $0.setBuffer(words, offset: 0, index: 0)
        }
    }

    fileprivate func encodeExact16(_ filtered: any MTLTexture, baseline: any MTLBuffer, in output: IntRect,
                       relativeTo origin: IntPoint, selection: Selection?, gray: Bool) throws -> any MTLBuffer {
        let result = try textures.exactWords(for: output, context: context, result: true)
        let mask = try exactSelectionBuffer(selection, in: output)
        let local = output.origin - origin
        let flags: UInt32 = (mask == nil ? 0 : 1) | (gray ? 2 : 0)
        var args = SIMD4(UInt32(local.x), UInt32(local.y), UInt32(output.width), flags)
        try context.encodeFilterGrid("chroma_encode_exact16_filter", on: command, width: output.width, height: output.height) {
            $0.setTexture(filtered, index: 0)
            $0.setBuffer(baseline, offset: 0, index: 0)
            $0.setBuffer(result, offset: 0, index: 1)
            $0.setBuffer(mask ?? baseline, offset: 0, index: 2)
            $0.setBytes(&args, length: MemoryLayout.size(ofValue: args), index: 3)
        }
        return result
    }
}
