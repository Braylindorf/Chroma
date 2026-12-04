import ChromaCore
import Metal

/// A page contains its core pixels and one extra column and row for bilinear taps.
/// Unmapped pages represent a constant (transparent raster or the mask's outside coverage).
struct SplitFilterSource {
    let rect: IntRect
    let texture: any MTLTexture
    let table: any MTLBuffer
    let layout: SIMD4<UInt32> // page shift, table columns, atlas columns, pages per slice

    init?(context: MetalContext, rect: IntRect, storage: [IntRect], pageLimit: Int, format: MTLPixelFormat,
          upload: (IntRect, any MTLTexture, MTLRegion, Int) -> Void) throws {
        let shift = Int.bitWidth - 1 - min(pageLimit, Tile.size).leadingZeroBitCount
        let edge = 1 << shift
        let columns = (rect.width - 1) / edge + 1
        let rows = (rect.height - 1) / edge + 1
        // Put an upper bound on the page table independently of the texel allocations.
        guard rows <= 8_388_608 / columns else { return nil }
        let length = rows * columns * MemoryLayout<UInt16>.stride
        guard let table = context.device.makeBuffer(length: length, options: .storageModeShared) else { return nil }
        let pages = table.contents().assumingMemoryBound(to: UInt16.self)
        memset(pages, 0, length)
        var origins: [IntPoint] = []
        for stored in storage {
            try Task.checkCancellation()
            // A page also owns taps that touch its right or bottom gutter.
            let hit = IntRect(x: stored.x - 1, y: stored.y - 1,
                              width: stored.width + 1, height: stored.height + 1).intersection(rect)
            guard !hit.isEmpty else { continue }
            let first = hit.origin - rect.origin
            let last = IntPoint(x: hit.maxX - 1, y: hit.maxY - 1) - rect.origin
            for y in (first.y >> shift)...(last.y >> shift) {
                for x in (first.x >> shift)...(last.x >> shift) where pages[y * columns + x] == 0 {
                    guard origins.count < Int(UInt16.max) else { return nil }
                    origins.append(rect.origin + IntPoint(x: x * edge, y: y * edge))
                    pages[y * columns + x] = UInt16(origins.count)
                }
            }
        }

        let stride = edge + 1
        let atlasColumns = max(1, min(4, origins.count))
        let atlasRows = max(1, min(4, (origins.count + atlasColumns - 1) / atlasColumns))
        let perSlice = atlasColumns * atlasRows
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray
        descriptor.pixelFormat = format
        descriptor.width = stride * atlasColumns
        descriptor.height = stride * atlasRows
        descriptor.arrayLength = max(1, (origins.count + perSlice - 1) / perSlice)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard descriptor.arrayLength <= 2048 else { return nil }
        // Leave room for the original layer, undo, the new tiles and the display's working set.
        let budget = min(2 * 1024 * 1024 * 1024, context.device.recommendedMaxWorkingSetSize / 3)
        let bytes = context.device.heapTextureSizeAndAlign(descriptor: descriptor).size
        guard bytes <= budget, let texture = context.device.makeTexture(descriptor: descriptor) else { return nil }

        for (index, origin) in origins.enumerated() {
            try Task.checkCancellation()
            let input = IntRect(origin: origin, size: IntSize(width: stride, height: stride)).intersection(rect)
            let slot = index % perSlice
            let region = MTLRegionMake2D((slot % atlasColumns) * stride, (slot / atlasColumns) * stride,
                                         input.width, input.height)
            upload(input, texture, region, index / perSlice)
        }
        self.rect = rect
        self.texture = texture
        self.table = table
        layout = SIMD4(UInt32(shift), UInt32(columns), UInt32(atlasColumns), UInt32(perSlice))
    }

    static func upload<T>(_ pixels: [T], to texture: any MTLTexture, region: MTLRegion, slice: Int, pixelStride: Int) {
        pixels.withUnsafeBytes { bytes in
            texture.replace(region: region, mipmapLevel: 0, slice: slice, withBytes: bytes.baseAddress!,
                            bytesPerRow: region.size.width * pixelStride, bytesPerImage: bytes.count)
        }
    }
}
