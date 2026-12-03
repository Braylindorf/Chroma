import ChromaCore
import Metal

/// Two texture views of one immutable snapshot. The backing buffer outlives cache eviction.
struct CMYKTileBinding {
    let ink: LayerTextureStore.Binding
    let alpha: LayerTextureStore.Binding

    init(_ tile: CMYKTile, context: MetalContext) throws {
        let storage = tile.storage
        let format = tile.format
        let buffer = context.device.makeBuffer(bytesNoCopy: storage.address, length: format.byteCount,
                                              options: .storageModeShared) { [storage] _, _ in
            withExtendedLifetime(storage) {}
        }
        func view(_ metal: MTLPixelFormat, offset: Int, stride: Int) throws -> LayerTextureStore.Binding {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: metal, width: Tile.size,
                                                                      height: Tile.size, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            let alignment = context.device.minimumLinearTextureAlignment(for: metal)
            if let buffer, offset.isMultiple(of: alignment), stride.isMultiple(of: alignment),
               let texture = buffer.makeTexture(descriptor: descriptor, offset: offset, bytesPerRow: stride) {
                return LayerTextureStore.Binding(texture, context: context, backing: buffer)
            }
            let texture = try context.makeTexture(width: Tile.size, height: Tile.size, format: metal, usage: .shaderRead)
            texture.replace(region: MTLRegionMake2D(0, 0, Tile.size, Tile.size), mipmapLevel: 0,
                            withBytes: storage.address + offset, bytesPerRow: stride)
            return LayerTextureStore.Binding(texture, context: context)
        }
        ink = try view(format == .cmyk8 ? .rgba8Unorm : .rgba16Unorm, offset: 0, stride: format.inkRowBytes)
        alpha = try view(format == .cmyk8 ? .r8Unorm : .r16Unorm, offset: format.alphaOffset, stride: format.alphaRowBytes)
    }
}
