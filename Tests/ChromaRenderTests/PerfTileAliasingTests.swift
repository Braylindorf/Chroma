import ChromaCore
import Metal
import Testing
@testable import ChromaRender

@Test(arguments: PixelFormat.allCases) func perfAliasedTileRetainsOriginalBytesAcrossMutation(_ format: PixelFormat) throws {
    let context = MetalContext.shared
    var raster = RasterContent(format: format)
    let point = IntPoint(x: 80, y: 80)
    raster.write(PixelBuffer(width: 1, height: 1, fill: RGBA(r: 1, g: 0.25, b: 0, a: 0.5)), atDocument: point)
    let coord = TileCoord(x: 0, y: 0)
    let texture: any MTLTexture
    do {
        let tile = try #require(raster.surface.tiles[coord])
        texture = try context.layerTextures.texture(for: tile, context: context)
        let alias = try #require(texture.buffer)
        #expect(alias.contents() == tile.storage.baseAddress)
        let expected: MTLPixelFormat = switch format {
        case .rgba8: .rgba8Unorm
        case .rgba16f: .rgba16Float
        case .rgba16u: .rgba16Unorm
        case .rgba32f: .rgba32Float
        }
        #expect(texture.pixelFormat == expected)
    }

    // The Metal texture is now the only owner of the old bytes besides the raster.
    context.layerTextures.removeAll()
    raster.write(PixelBuffer(width: 1, height: 1, fill: .white), atDocument: point)
    let next = try #require(raster.surface.tiles[coord])
    let retained = try #require(texture.buffer)
    #expect(retained.contents() != next.storage.baseAddress)

    let canvas = IntSize(width: Tile.size, height: Tile.size)
    let compositor = Compositor()
    let current = Document(size: canvas, pixelFormat: format, layers: [Layer(name: "Current", content: .pixels(raster))])
    let region = IntRect(x: point.x, y: point.y, width: 1, height: 1)
    #expect(try compositor.sample(current, in: region).color(0, 0) == .white)
    let original = try context.makeCompositeTexture(region.size, storage: .shared)
    let command = try compositor.makeCompositeCommand()
    let pass = try CompositePass(context: context, command: .legacy(command),
                                 cache: LayerTextureCache(), styles: LayerStyleCache())
    try pass.encode([], into: CompositePlane(texture: original, origin: region.origin), region: region,
                    backdrop: CompositePlane(texture: texture, origin: .zero, tileFormat: format))
    pass.finish()
    try compositor.complete(command)
    let pixel = context.readback(original).color(0, 0)
    #expect(abs(pixel.a - 0.5) < 0.003 && abs(pixel.g - 0.25) < 0.003 && pixel.r == 1)
    let index = (point.y * Tile.size + point.x) * format.bytesPerPixel
    switch format {
    case .rgba8:
        let bytes = retained.contents().advanced(by: index).assumingMemoryBound(to: UInt8.self)
        #expect(bytes[0] == 255 && bytes[1] == 64 && bytes[3] == 128)
    case .rgba16f:
        let values = retained.contents().advanced(by: index).assumingMemoryBound(to: Float16.self)
        #expect(values[0] == 0.5 && values[1] == 0.125 && values[3] == 0.5)
    case .rgba16u:
        let words = retained.contents().advanced(by: index).assumingMemoryBound(to: UInt16.self)
        #expect(words[0] == 65535 && words[1] == 16384 && words[3] == 32768)
    case .rgba32f:
        let values = retained.contents().advanced(by: index).assumingMemoryBound(to: Float.self)
        #expect(values[0] == 0.5 && values[1] == 0.125 && values[3] == 0.5)
    }
}

@Test(arguments: ["legacy", "metal4"], [false, true])
func exact16UploadRetainsPrecisionThroughFullResolutionComposition(backend: String, aliasStorage: Bool) throws {
    guard backend == "legacy" || MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true else { return }
    let codes: [SIMD4<UInt16>] = [
        SIMD4(65533, 65534, 65535, 65535),
        SIMD4(32767, 32768, 32769, 1),
        SIMD4(65535, 0, 1, 0),
        SIMD4(32767, 10101, 61471, 12001)
    ]
    var words = Array(repeating: SIMD4<UInt16>.zero, count: Tile.size * Tile.size)
    words.replaceSubrange(codes.indices, with: codes)
    let tile = words.withUnsafeBytes { Tile(format: .rgba16u, bytes: $0) }
    let context = try MetalContext(frameBackend: backend)
    let source = try context.layerTextures.makeTexture(for: tile, context: context, aliasStorage: aliasStorage)
    #expect(source.buffer?.contents() == (aliasStorage ? tile.storage.baseAddress : nil))
    let binding = LayerTextureStore.Binding(source, context: context, backing: source.buffer, tileFormat: tile.format)
    let region = IntRect(x: 0, y: 0, width: codes.count, height: 1)
    let texture = try context.makeCompositeTexture(region.size, storage: .shared, format: .rgba32Float)
    let command = try context.makeFrameCommand(label: "Exact UInt16 composition")
    let pass = try CompositePass(context: context, command: command, cache: LayerTextureCache(), styles: LayerStyleCache())
    let backdrop = CompositePlane(texture: source, origin: .zero, tileFormat: binding.tileFormat, residency: binding.residency)
    try pass.encode([], into: CompositePlane(texture: texture, origin: .zero), region: region, backdrop: backdrop)
    pass.finish()
    try command.complete()

    var actual = Array(repeating: SIMD4<Float>.zero, count: codes.count)
    actual.withUnsafeMutableBytes { bytes in
        texture.getBytes(bytes.baseAddress!, bytesPerRow: bytes.count,
                         from: MTLRegionMake2D(0, 0, codes.count, 1), mipmapLevel: 0)
    }
    for (pixel, code) in zip(actual, codes) {
        let a = Float(code.w) / 65535
        #expect(abs(pixel.w - a) < 2e-7)
        if code.w == 0 { #expect(pixel == .zero); continue }
        for c in 0..<3 {
            #expect(abs(pixel[c] / pixel.w - Float(code[c]) / 65535) < 2e-7)
        }
    }
}
