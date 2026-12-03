import ChromaCore
@testable import ChromaRender
import Metal
import simd
import Testing

@Test func transformPreviewResamplesLinkedMaskAtWordPrecision() throws {
    let context = MetalContext.shared
    let region = IntRect(x: 0, y: 0, width: 12, height: 8)
    var raster = RasterContent(format: .rgba16u)
    raster.editExact16(in: region) { _, _ in SIMD4(37611, 25143, 42109, 65535) }
    var layer = Layer(name: "Exact", content: .pixels(raster))
    var mask = LayerMask(size: .zero, fill: 31, origin: .init(x: 2, y: 2))
    mask.setWordBuffer(GrayMask16(size: .init(width: 3, height: 3), data: Array(repeating: [52411, 57337, 8117], count: 3).flatMap { $0 }))
    layer.mask = mask
    let source = TransformPreview.Source(layerID: layer.id, raster: raster, bounds: region, remainder: nil, selection: nil)
    let destination = IntRect(x: 2, y: 2, width: 4, height: 3)
    let inverse = simd_double3x3(columns: (SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(-0.5, 0, 1)))
    let preview = TransformPreview(source: source, quad: [], inverse: inverse, bounds: region,
                                   linkedMaskBounds: destination, nearest: false, isIdentity: false)
    let cache = LayerTextureCache()
    let command = try context.makeFrameCommand(label: "Chroma transform mask reference")
    try TransformPreviewRenderer().prepare(preview, layer: layer, content: region, region: region,
                                           cache: cache, context: context, command: command, pyramid: LayerPyramid())
    let binding = try #require(cache.masks[layer.id])
    let texture = try #require(binding.texture)
    #expect(binding.is16Bit && texture.pixelFormat == .r16Unorm)
    let readback = try context.makeTexture(width: texture.width, height: texture.height, format: texture.pixelFormat)
    try ViewportComposite.copy(IntRect(origin: .zero, size: destination.size),
                               from: CompositePlane(texture: texture, origin: .zero, residency: binding.residency),
                               to: CompositePlane(texture: readback, origin: .zero), command: command)
    try command.complete()
    var words = [UInt16](repeating: 0, count: destination.area)
    words.withUnsafeMutableBytes { bytes in
        if let base = bytes.baseAddress {
            readback.getBytes(base, bytesPerRow: destination.width * 2,
                              from: MTLRegionMake2D(0, 0, destination.width, destination.height), mipmapLevel: 0)
        }
    }
    let interior = Int(((52411.0 + 57337.0) / 2).rounded())
    let edge = Int(((52411.0 + 31.0 * 257) / 2).rounded())
    #expect(abs(Int(words[5]) - interior) <= 1)
    #expect(abs(Int(words[4]) - edge) <= 1)
}
