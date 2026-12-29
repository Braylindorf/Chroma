import ChromaCore
import ChromaIO
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

@Suite struct FloatGrayExportTests {
    @Test func streamedSliceAndArtboardKeepTheWorkingCurve() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bytes = try #require(CGColorSpace(name: CGColorSpace.acescgLinear)?.copyICCData())
        let pixels = PixelBuffer(width: 16, height: 16, fill: RGBA(r: 0.25, g: 0.25, b: 0.25))
        let layer = Layer.pixels("Gray", buffer: pixels, format: .rgba32f)
        var document = Document(size: pixels.size, pixelFormat: .rgba32f, layers: [layer])
        document.colorProfile = try WorkingColorProfile(bytes: bytes as Data, origin: .assigned)
        document.convertColorMode(to: .grayscale, depth: .thirtyTwo)
        let full = folder.appendingPathComponent("full.png")
        try DocumentActions.exportDocument(document, format: .png, options: .init(), to: full)
        let rect = IntRect(x: 2, y: 2, width: 8, height: 8)
        document.slices = [Slice(rect: rect)]
        let slices = try SliceExport.write(document, baseName: "Slice", format: .png, to: folder)
        document.layers = [.artboard("Board", Artboard(rect: rect), children: document.layers)]
        let boards = try ArtboardExport.write(document, baseName: "Artboard", format: .jpeg, to: folder)
        #expect(slices.count == 1 && boards.count == 1)
        for url in [full] + slices + boards {
            let image = try DocumentIO.read(from: url)
            #expect(image.colorMode == .grayscale)
            let code = try #require(image.activeLayer?.raster?.pixel(atDocument: .zero).x)
            #expect(abs(code - 0.25) < 0.005)
            #expect(abs(image.colorProfile.toneGamma - 1) < 0.001)
        }
    }
}
