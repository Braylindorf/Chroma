import ChromaCore
import ChromaIO
@testable import ChromaUI
import Foundation
import Testing

@Suite(.serialized) struct DeepSliceExportTests {
    @Test(arguments: [100, 255, 256])
    func cropOnWorker(depth: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pixels = PixelBuffer(width: 8, height: 8, fill: .white)
        var layers = [Layer.pixels("Leaf", buffer: pixels)]
        for _ in 0..<depth { layers = [.group("Group", children: layers)] }
        var document = Document(size: pixels.size, layers: layers)
        let rect = IntRect(x: 2, y: 3, width: 4, height: 3)
        document.slices = [Slice(rect: rect)]
        let result = await Task.detached { [document] in
            Result { try SliceExport.write(document, baseName: "Deep", format: .png, to: directory) }
        }.value
        if depth > 255 {
            guard case .failure(let error) = result else { Issue.record("Expected refusal"); return }
            #expect(error.localizedDescription.contains("255"))
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        } else {
            let url = try #require(result.get().first)
            let image = try DocumentIO.read(from: url)
            #expect(image.size == rect.size)
            #expect(image.activeLayer?.raster?.pixel(atDocument: .zero) == RGBA.white.premultiplied)
        }
    }
}
