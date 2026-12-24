import ChromaCore
import Foundation
import Metal

extension FilterKind {
    /// Color Halftone screens each color channel at a different angle.
    package var maskUnavailableReason: String? {
        self == .colorHalftone ? FilterEngine.maskRequiresColorReason : nil
    }
}

extension AdjustmentKind {
    package var maskUnavailableReason: String? {
        switch self {
        case .brightnessContrast, .levels, .curves, .exposure, .invert, .posterize, .threshold: nil
        case .vibrance, .hueSaturation, .colorBalance, .blackAndWhite, .photoFilter, .channelMixer,
             .selectiveColor, .gradientMap, .desaturate: FilterEngine.maskRequiresColorReason
        }
    }
}

extension FilterEngine {
    fileprivate static let maskRequiresColorReason = "This command requires color pixels."

    /// Treats the mask as opaque neutral pixels, with coverage supplied by its outside default beyond storage.
    @discardableResult
    package func apply(_ filter: Filter, to mask: inout LayerMask, canvas: IntSize, selection: Selection?) throws -> Bool {
        if let reason = filter.kind.maskUnavailableReason { throw FilterError.notEditable(reason) }
        let filter = filter.validatedSampling.forMask(outside: mask.defaultValue)
        let bounds = IntRect(size: canvas)
        guard !bounds.isEmpty else { return false }
        let domain = bounds.union(mask.bounds.offset(by: mask.origin))
        let area = try Self.maskArea(mask, canvas: bounds, domain: domain, selection: selection)
        guard !area.isEmpty else { return false }
        let padding = mask.is16Bit ? filter.exactSampleRadius(domain: domain.size) : max(0, filter.sampleRadius)
        let source = filter.sourceRect(affected: area, domain: domain, padding: padding)
        let tiled = !filterTiles.fits(source.size)
        let gathers = tiled && filter.needsGather(in: source)
        var result = mask
        let defaultCode = Float(mask.defaultValue) / 255
        let outside = mask.is16Bit ? defaultCode : Float(Float16(defaultCode))
        let wordOffset = mask.is16Bit && filter.kind == .offset
        if !wordOffset, let sampling = splitSampling(filter, source: source, canvas: canvas,
                                                     exact: mask.is16Bit, outside: SIMD4(outside, outside, outside, 1)),
           try withSplitOperation({
               try splitMask(sampling, mask: mask, result: &result, source: source, area: area,
                             selection: selection, fallback: filter.kind == .offset ? defaultCode : nil)
           }) {
            return mask.acceptFiltered(result)
        }
        if mask.is16Bit {
            if let effect = GatheredFilter(filter, canvas: canvas),
               gathers || [.radialBlur, .twirl, .pinch, .spherize].contains(filter.kind) {
                try Self.filterMaskTiles(mask, into: &result, domain: domain, area: area, selection: selection) {
                    source, p, original in
                    effect.pixel(SIMD2(Double(p.x) + 0.5, Double(p.y) + 0.5), original, in: &source)
                }
                return mask.acceptFiltered(result)
            }
            switch filter {
            case .radialBlur, .twirl, .pinch, .spherize:
                return false
            case .median, .oilPaint:
                guard let effect = Exact16RankFilter(filter) else { return false }
                try Self.filterMaskTiles(mask, into: &result, domain: domain, area: area, selection: selection) {
                    source, p, _ in effect.pixel(p, in: &source)
                }
            case .offset(let dx, let dy, let wrap):
                let shift = Self.filterOffset(dx: dx, dy: dy, wrap: wrap, canvas: bounds)
                guard shift != .zero else { return false }
                try renderMaskBands(mask, into: &result, source: area, area: area, filter: filter) { frame, words, _, band in
                    try renderExact16Offset(frame: frame, words: words, band: band, shift: shift, wrap: wrap,
                                            canvas: bounds, selection: selection, gray: true) {
                        mask.copyFilterWords(in: $0, to: $1, stride: $2)
                    }
                }
            default:
                try renderMaskBands(mask, into: &result, source: source, area: area, padding: padding,
                                    scale: filter.gaussianScale, gridOrigin: domain.origin, filter: filter) { frame, words, input, output in
                    try renderExact16Filter(frame: frame, words: words, input: input, output: output,
                                            selection: selection, gray: true) { frame, texture, rect in
                        try frame.run(filter, input: texture, origin: rect.origin, canvas: canvas,
                                      domain: domain.size, precise: true)
                    }
                }
            }
        } else {
            let fallback: Float?
            if case .offset = filter { fallback = Float(mask.defaultValue) / 255 }
            else { fallback = nil }
            let gather = gathers ? FilterGather(filter, canvas: canvas, domain: source) : nil
            if gathers, gather == nil { return false }
            let reader = ByteMaskGatherSource(mask)
            let tileSource = gathers ? area : source
            let tiles = gathers ? filterTiles.gathered : filterTiles
            try tiles.forEach(in: area, source: tileSource, halo: gathers ? .zero : filter.tileHalo,
                                    grid: filter.textureGrid) { input, output in
                let candidate = try gather?.halfPixels(in: output, source: reader)
                try renderByteMask(mask, into: &result, source: input, area: output,
                                   selection: selection, fallback: fallback, candidate: candidate) { frame, texture in
                    try frame.run(filter, input: texture, origin: input.origin, canvas: canvas, domain: domain.size)
                }
            }
        }
        return mask.acceptFiltered(result)
    }

    /// Mask exposure uses the standard gray working response, independent of the document's color profile.
    @discardableResult
    package func applyAdjustment(_ adjustment: Adjustment, to mask: inout LayerMask,
                                 canvas: IntSize, selection: Selection?) throws -> Bool {
        if let reason = adjustment.kind.maskUnavailableReason { throw FilterError.notEditable(reason) }
        let bounds = IntRect(size: canvas)
        guard !bounds.isEmpty else { return false }
        let domain = bounds.union(mask.bounds.offset(by: mask.origin))
        let area = try Self.maskArea(mask, canvas: bounds, domain: domain, selection: selection)
        guard !area.isEmpty else { return false }
        let adjustment = adjustment.resolved(for: .genericGray())
        var result = mask
        if mask.is16Bit {
            try renderMaskBands(mask, into: &result, source: area, area: area) { frame, words, _, band in
                try adjustments.encodeExact16(adjustment, baseline: words, in: band,
                                              selection: selection, gray: true, frame: frame)
            }
        } else {
            try filterTiles.pointwise.forEach(in: area, source: area) { _, tile in
                try renderByteMask(mask, into: &result, source: tile, area: tile, selection: selection) { frame, input in
                    let output = try frame.texture(tile.size, slot: .output)
                    try adjustments.encode(adjustment, input: input, output: output, origin: tile.origin, commandBuffer: frame.command)
                    return output
                }
            }
        }
        return mask.acceptFiltered(result)
    }

    private static func maskArea(_ mask: LayerMask, canvas: IntRect, domain: IntRect, selection: Selection?) throws -> IntRect {
        let area = selection.map { ($0.bounds ?? .zero).intersection(canvas) } ?? domain
        guard mask.canContainPaintArea(area) else {
            throw FilterError.notEditable("Move the layer mask closer to the canvas before painting.")
        }
        return area
    }

    private func renderMaskBands(_ mask: LayerMask, into result: inout LayerMask, source: IntRect, area: IntRect,
                                 padding: Int = 0, scale: Int = 1, gridOrigin: IntPoint = .zero, filter: Filter? = nil,
                                 render: (FilterFrame, any MTLBuffer, IntRect, IntRect) throws -> (any MTLBuffer)?) throws {
        try renderExact16Bands(source: source, affected: area, padding: padding, scale: scale, gridOrigin: gridOrigin, filter: filter,
                               read: { rect, address in
                                   mask.copyFilterWords(in: rect, to: address, stride: rect.width)
                                   return true
                               }, write: { rect, address in
                                   let words = address.assumingMemoryBound(to: SIMD4<UInt16>.self)
                                   result.writeFilterCodes(in: rect, baseline: mask) { words[$0].x }
                               }, render: render)
    }

    private static func filterMaskTiles(
        _ mask: LayerMask, into result: inout LayerMask, domain: IntRect, area: IntRect, selection: Selection?,
        render: @Sendable (inout Exact16FilterSource, IntPoint, SIMD4<Float>) -> SIMD4<Float>
    ) throws {
        guard let plane = mask.wordBuffer else { return }
        let tiles = FilterTiles(limit: 2048, areaLimit: 2048 * Tile.size)
        try tiles.forEach(in: area, source: area) { _, band in
            let words = [UInt16](unsafeUninitializedCapacity: band.area) { buffer, initialized in
                nonisolated(unsafe) let output = buffer.baseAddress!
                forFilterRows(in: band) { rows in
                    plane.data.withUnsafeBufferPointer { words in
                        var source = Exact16FilterSource(mask: mask, words: words, domain: domain)
                        for y in rows {
                            let row = y - band.y
                            for x in 0..<band.width {
                                let p = IntPoint(x: band.x + x, y: y)
                                let original = source.words(p.x, p.y)
                                let coverage = selection?.mask[p.x, p.y] ?? 255
                                let code = coverage == 0 ? original.x : exactTileResult(original, p: p, coverage: coverage,
                                                                                      gray: true, source: &source, render: render).x
                                (output + row * band.width + x).initialize(to: code)
                            }
                        }
                    }
                }
                initialized = band.area
            }
            words.withUnsafeBufferPointer { codes in
                result.writeFilterCodes(in: band, baseline: mask) { codes[$0] }
            }
        }
    }

    private func renderByteMask(_ mask: LayerMask, into result: inout LayerMask, source: IntRect, area: IntRect,
                                selection: Selection?, fallback: Float? = nil, candidate: PixelBuffer? = nil,
                                render: (FilterFrame, any MTLTexture) throws -> any MTLTexture) throws {
        try withFilterFrame(format: .rgba16Float) { frame in
            let original = try byteMaskBaseline(mask, source: source, frame: frame)
            let input = try frame.texture(source.size, slot: .input)
            let filtered: any MTLTexture
            if let candidate {
                context.upload(candidate, to: input, at: .zero)
                filtered = input
            } else {
                try context.encodeFilterGrid("chroma_decode_filter_mask8", on: frame.command, width: source.width, height: source.height) {
                    $0.setBuffer(original, offset: 0, index: 0)
                    $0.setTexture(input, index: 0)
                }
                filtered = try render(frame, input)
                guard filtered !== input else { return }
            }
            try finishByteMask(mask, into: &result, original: original, filtered: filtered,
                               source: source, area: area, selection: selection, fallback: fallback, frame: frame)
        }
    }

    private func byteMaskBaseline(_ mask: LayerMask, source: IntRect, frame: FilterFrame) throws -> any MTLBuffer {
        let stored = mask.bounds.offset(by: mask.origin)
        let coverage: GrayBuffer
        if source == stored { coverage = mask.buffer }
        else {
            var region = GrayBuffer(size: source.size, value: mask.defaultValue)
            region.paste(mask.buffer, at: mask.origin - source.origin)
            coverage = region
        }

        let original = try frame.textures.maskBytes(for: source, context: context)
        coverage.data.withUnsafeBytes { bytes in
            original.contents().copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        }
        return original
    }

    private func finishByteMask(_ mask: LayerMask, into result: inout LayerMask, original: any MTLBuffer,
                                filtered: any MTLTexture, source: IntRect, area: IntRect, selection: Selection?,
                                fallback: Float?, frame: FilterFrame) throws {
        let stored = mask.bounds.offset(by: mask.origin)
        let output = try frame.textures.maskBytes(for: area, context: context, result: true)
        let weights = try frame.exactSelectionBuffer(selection, in: area)
        let local = area.origin - source.origin
        var layout = SIMD4(UInt32(local.x), UInt32(local.y), UInt32(area.width), weights == nil ? 0 : 1)
        var outside = fallback ?? -1
        try context.encodeFilterGrid("chroma_encode_filter_mask8", on: frame.command, width: area.width, height: area.height) {
            $0.setTexture(filtered, index: 0)
            $0.setBuffer(original, offset: 0, index: 0)
            $0.setBuffer(output, offset: 0, index: 1)
            $0.setBuffer(weights ?? original, offset: 0, index: 2)
            $0.setBytes(&layout, length: MemoryLayout.size(ofValue: layout), index: 3)
            $0.setBytes(&outside, length: MemoryLayout.size(ofValue: outside), index: 4)
        }
        try frame.complete()
        let bytes = output.contents().assumingMemoryBound(to: UInt8.self)
        // An earlier tile can have made the result larger than the mask it came from.
        if area == stored, area == result.bounds.offset(by: result.origin) {
            let same = result.buffer.data.withUnsafeBytes { memcmp($0.baseAddress!, bytes, area.area) == 0 }
            if !same {
                result.buffer = GrayBuffer(width: area.width, height: area.height,
                                           data: Array(UnsafeBufferPointer(start: bytes, count: area.area)))
                result.touch()
            }
        } else {
            result.writeFilterCodes(in: area, baseline: mask) { UInt16(bytes[$0]) * 257 }
        }
    }

    private func splitMask(_ sampling: SplitFilterSampling, mask: LayerMask, result: inout LayerMask,
                           source: IntRect, area: IntRect, selection: Selection?, fallback: Float?) throws -> Bool {
        let format: MTLPixelFormat = mask.is16Bit ? .rgba32Float : .rgba16Float
        let stored = mask.bounds.offset(by: mask.origin)
        guard let atlas = try SplitFilterSource(context: context, rect: source, storage: [stored],
                                                pageLimit: filterTiles.limit, format: format, upload: { rect, texture, region, slice in
            func pixels<T: BinaryFloatingPoint>(_: T.Type) -> [SIMD4<T>] where T: SIMDScalar {
                (0..<rect.area).map { i in
                    let point = IntPoint(x: rect.x + i % rect.width, y: rect.y + i / rect.width)
                    let gray = mask.is16Bit ? Float(mask.code(atDocument: point)) / 65535
                        : Float(mask.value(atDocument: point)) / 255
                    return SIMD4(T(gray), T(gray), T(gray), 1)
                }
            }
            if mask.is16Bit {
                SplitFilterSource.upload(pixels(Float.self), to: texture, region: region, slice: slice, pixelStride: 16)
            } else {
                SplitFilterSource.upload(pixels(Float16.self), to: texture, region: region, slice: slice, pixelStride: 8)
            }
        }) else { return false }

        try filterTiles.gathered.forEach(in: area, source: area) { _, output in
            try withFilterFrame(format: format) { frame in
                let filtered = try sampling.render(atlas, output: output, frame: frame)
                if mask.is16Bit {
                    let original = try frame.textures.exactWords(for: output, context: context)
                    mask.copyFilterWords(in: output, to: original.contents(), stride: output.width)
                    let words = try frame.encodeExact16(filtered, baseline: original, in: output,
                                                        relativeTo: output.origin, selection: selection, gray: true)
                    try frame.complete()
                    let codes = words.contents().assumingMemoryBound(to: SIMD4<UInt16>.self)
                    result.writeFilterCodes(in: output, baseline: mask) { codes[$0].x }
                } else {
                    let original = try byteMaskBaseline(mask, source: output, frame: frame)
                    try finishByteMask(mask, into: &result, original: original, filtered: filtered,
                                       source: output, area: output, selection: selection, fallback: fallback, frame: frame)
                }
            }
            splitRegionRendered?()
        }
        try Task.checkCancellation()
        return true
    }
}

private extension Filter {
    func forMask(outside: UInt8) -> Filter {
        guard case .clouds(let foreground, let background, let seed) = self else { return self }
        let back = Float(outside) / 255
        func coverage(_ color: RGBA) -> RGBA {
            let code = color.luma * color.a + back * (1 - color.a)
            return RGBA(r: code, g: code, b: code)
        }
        return .clouds(foreground: coverage(foreground), background: coverage(background), seed: seed)
    }
}

private extension LayerMask {
    func copyFilterWords(in rect: IntRect, to address: UnsafeMutableRawPointer, stride: Int) {
        guard let wordBuffer else { return }
        nonisolated(unsafe) let output = address.assumingMemoryBound(to: SIMD4<UInt16>.self)
        let stored = bounds.offset(by: origin)
        let hit = stored.intersection(rect)
        let outside = UInt16(defaultValue) * 257
        let outsidePixel = SIMD4(outside, outside, outside, .max)
        wordBuffer.data.withUnsafeBufferPointer { plane in
            nonisolated(unsafe) let source = plane
            forFilterRows(in: rect) { rows in
                for y in rows {
                    let row = (y - rect.y) * stride
                    guard !hit.isEmpty, y >= hit.minY, y < hit.maxY else {
                        for x in 0..<rect.width { output[row + x] = outsidePixel }
                        continue
                    }
                    let start = hit.minX - rect.x, end = hit.maxX - rect.x
                    let input = (y - stored.y) * stored.width + hit.minX - stored.x
                    for x in 0..<start { output[row + x] = outsidePixel }
                    for x in start..<end {
                        let code = source[input + x - start]
                        output[row + x] = SIMD4(code, code, code, .max)
                    }
                    for x in end..<rect.width { output[row + x] = outsidePixel }
                }
            }
        }
    }

    /// Find differences before publishing a new plane. Only changed coverage can extend storage.
    mutating func writeFilterCodes(in rect: IntRect, baseline: LayerMask, _ code: (Int) -> UInt16) {
        let stored = bounds.offset(by: origin)
        let fits = stored.contains(rect)
        var changed = rect
        if fits {
            let width = size.width
            func differs<Code>(_ input: UnsafeBufferPointer<Code>, _ encode: (Code) -> UInt16) -> Bool {
                for y in rect.minY..<rect.maxY {
                    let row = (y - rect.y) * rect.width
                    let source = (y - stored.y) * width + rect.x - stored.x
                    for x in 0..<rect.width where code(row + x) != encode(input[source + x]) { return true }
                }
                return false
            }
            let hasChanges = wordBuffer?.data.withUnsafeBufferPointer { differs($0) { $0 } }
                ?? buffer.data.withUnsafeBufferPointer { differs($0) { UInt16($0) * 257 } }
            guard hasChanges else { return }
        } else {
            var left = rect.maxX, top = rect.maxY, right = rect.x, bottom = rect.y
            for y in rect.minY..<rect.maxY {
                let row = (y - rect.y) * rect.width - rect.x
                for x in rect.minX..<rect.maxX where code(row + x) != baseline.code(atDocument: IntPoint(x: x, y: y)) {
                    left = min(left, x); right = max(right, x + 1)
                    top = min(top, y); bottom = y + 1
                }
            }
            guard left < right else { return }
            changed = IntRect(x: left, y: top, width: right - left, height: bottom - top)
        }
        _ = containPaintArea(changed, canvas: changed)
        let origin = self.origin, width = size.width
        func write<Code>(_ output: UnsafeMutableBufferPointer<Code>, _ encode: (UInt16) -> Code) {
            for y in changed.minY..<changed.maxY {
                let row = (y - rect.y) * rect.width - rect.x
                let dest = (y - origin.y) * width - origin.x
                for x in changed.minX..<changed.maxX {
                    output[dest + x] = encode(code(row + x))
                }
            }
        }
        if wordBuffer != nil { wordBuffer?.data.withUnsafeMutableBufferPointer { write($0) { $0 } } }
        else { buffer.data.withUnsafeMutableBufferPointer { write($0) { UInt8($0 / 257) } } }
        touch()
    }

    mutating func acceptFiltered(_ result: LayerMask) -> Bool {
        guard result.revision != revision else { return false }
        self = result
        return true
    }
}
