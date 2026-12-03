import ChromaCore
import Foundation
import Metal
import Testing
@testable import ChromaRender

@Test func compositorTimesFourKFullAndIncremental() throws {
    let size = IntSize(width: 4_000, height: 3_000)
    let buffer = PixelBuffer(width: size.width, height: size.height, fill: RGBA(r: 0.65, g: 0.4, b: 0.2, a: 0.5))
    let raster = RasterContent(buffer: buffer)
    let layers = (0..<20).map { index -> Layer in
        var layer = Layer(name: "Raster \(index)", content: .pixels(raster))
        layer.blendMode = index.isMultiple(of: 4) ? .multiply : .normal
        return layer
    }
    var document = Document(size: size, layers: layers)
    let context = MetalContext.shared
    let compositor = Compositor(context: context)

    func measure(_ dirty: IntRect?) throws -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        _ = try compositor.render(document, dirty: dirty)
        let fence = try #require(context.queue.makeCommandBuffer())
        fence.commit()
        fence.waitUntilCompleted()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    let full = try measure(nil)
    let tile = IntRect(x: 1024, y: 1024, width: 256, height: 256)
    var samples: [Double] = []
    for _ in 0..<5 {
        document.updateLayer(layers[10].id) {
            $0.withRaster { $0.write(PixelBuffer(width: 1, height: 1, fill: .white), atDocument: tile.origin) }
        }
        samples.append(try measure(tile))
    }
    samples.sort()
    let summary = String(format: "4,000 × 3,000 × 20 rasters: full %.1f ms, one tile %.2f ms median (%.2f–%.2f ms)",
                         full, samples[2], samples[0], samples[4])
    print(summary)
}
