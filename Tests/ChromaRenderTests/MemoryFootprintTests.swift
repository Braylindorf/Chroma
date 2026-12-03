import ChromaCore
import CoreGraphics
import Darwin
import Foundation
import Metal
import Testing
@testable import ChromaRender

// Run each case in a fresh process with CHROMA_MEMORY_CASE=photo, layers or white:
// scripts/bench-lock.sh env CHROMA_MEMORY_CASE=photo \
//     swift test -c release -Xswiftc -enable-testing --filter memoryFootprint
@Test func memoryFootprint() throws {
    guard let scene = ProcessInfo.processInfo.environment["CHROMA_MEMORY_CASE"] else { return }
    let context = MetalContext.shared
    let size = IntSize(width: 6016, height: 6016)
    func report(_ stage: String) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        #expect(status == KERN_SUCCESS)
        print("MEMORY \(scene) | \(stage) | footprint \(info.phys_footprint / 1_000_000) MB | peak \(info.ledger_phys_footprint_peak / 1_000_000) MB | Metal \(context.device.currentAllocatedSize / 1_000_000) MB")
    }
    func fence() throws {
        let command = try #require(context.queue.makeCommandBuffer())
        command.commit()
        command.waitUntilCompleted()
    }
    @inline(never) func raster(_ name: String, side: Int, at origin: IntPoint, seed: Int) -> Layer {
        var buffer = PixelBuffer(width: side, height: side, fill: .white)
        if scene != "white" {
            buffer.data.withUnsafeMutableBufferPointer { pixels in
                for y in 0..<side {
                    for x in 0..<side {
                        let i = (y * side + x) * 4
                        pixels[i] = Float16((x + y + seed) & 255) / 255
                        pixels[i + 1] = Float16((x ^ y ^ seed) & 255) / 255
                        pixels[i + 2] = Float16((x - y + seed) & 255) / 255
                    }
                }
            }
        }
        return Layer.pixels(name, buffer: buffer, at: origin)
    }
    report("idle")
    var layers = [raster("Base", side: size.width, at: .zero, seed: 0)]
    if scene == "layers" {
        for i in 0..<10 {
            layers.append(raster("Paint \(i)", side: size.width / 2,
                                 at: IntPoint(x: i * 257, y: i * 317), seed: i))
        }
    }
    let document = Document(size: size, layers: layers)
    let storage = document.allLayers.flatMap { $0.raster?.surface.tiles.values.map(\.pixels) ?? [] }
    let allocations = Set(storage.map { $0.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) } })
    print("MEMORY \(scene) | CPU tile buffers \(allocations.count * Tile.componentCount * 2 / 1_000_000) MB")
    report("CPU tiles")
    let display = Compositor(context: context)
    let viewSize = CGSize(width: 1200, height: 800)
    let target = CanvasTarget.covering(document.bounds, viewport: .fit(size, in: viewSize),
                                       viewSize: viewSize, drawableSize: CGSize(width: 2400, height: 1600))
    func render(_ document: Document, dirty: IntRect? = nil) throws -> any MTLTexture {
        try display.renderForDisplay(document, dirty: dirty, region: target.rect, size: target.size)
    }
    let view = try render(document)
    try fence()
    report("display")
    let session = Compositor(context: context)
    let panel = try session.thumbnail(document, maxDimension: 512)
    _ = FilterEngine(context: context).histogram(of: panel)
    report("panels")
    print("MEMORY \(scene) | display texture \(view.allocatedSize / 1_000_000) MB | panel readback \(panel.data.count * 2 / 1_000_000) MB")
    withExtendedLifetime((document, display, view, session, panel)) {}

    if scene == "photo" {
        var edited = document
        let id = layers[0].id
        let dirty = IntRect(x: 3100, y: 2800, width: 1, height: 1)
        let times = try (0..<7).map { iteration in
            let color: RGBA = iteration.isMultiple(of: 2) ? .white : .black
            let start = ProcessInfo.processInfo.systemUptime
            edited.updateLayer(id) {
                $0.withRaster { $0.write(PixelBuffer(width: 1, height: 1, fill: color), atDocument: dirty.origin) }
            }
            _ = try render(edited, dirty: dirty)
            try fence()
            return (ProcessInfo.processInfo.systemUptime - start) * 1000
        }.sorted()
        print("MEMORY photo | fit-view one-tile edit \(String(format: "%.2f", times[3])) ms median")
    }
}
