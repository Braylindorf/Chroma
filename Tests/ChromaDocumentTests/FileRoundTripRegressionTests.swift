import ChromaCore
import ChromaIO
import ChromaRender
@testable import ChromaUI
import Foundation
import Testing

@Suite struct FileRoundTripRegressionTests {
    private func withFolder(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder)
    }

    @Test func backgroundExportAndReopenBoundGroupNesting() async throws {
        try await Task.detached {
            try self.withFolder { folder in
                let image = PixelBuffer(width: 1, height: 2, fill: .white)
                for format in [ExportFormat.chroma, .psd, .psb] {
                    let url = folder.appending(path: "Nested." + format.fileExtension)
                    for depth in [5, 25, 125, 126, 255, 256] {
                        var layer = Layer.pixels("Ink", buffer: image)
                        for _ in 0..<depth { layer = .group("Group", children: [layer]) }
                        let doc = Document(size: image.size, layers: [layer])
                        let previous = try? Data(contentsOf: url)
                        do {
                            try DocumentActions.exportDocument(doc, format: format, options: .init(), to: url)
                        } catch {
                            guard depth > (format.isPSD ? 255 : 125) else { throw error }
                            #expect(try Data(contentsOf: url) == previous)
                            _ = try DocumentIO.read(from: url)
                            continue
                        }
                        #expect(depth <= (format.isPSD ? 255 : 127))
                        let reopened = try DocumentIO.read(from: url)
                        #expect(reopened.layerTree.map(\.depth) == Array(0...depth))
                        #expect(reopened.allLayers.last?.name == "Ink")
                        let pixels = try Compositor().sample(reopened, in: reopened.bounds)
                        #expect(pixels.pixel(0, 1).w == 1)
                    }
                }
                // Float exports use an independent producer queue even for tiny images.
                var layer = Layer.pixels("Float", buffer: image, format: .rgba32f)
                for _ in 0..<25 { layer = .group("Group", children: [layer]) }
                let doc = Document(size: image.size, pixelFormat: .rgba32f, layers: [layer])
                let url = folder.appending(path: "Float.psd")
                try DocumentActions.exportDocument(doc, format: .psd, options: .init(), to: url)
                let restored = try DocumentIO.read(from: url)
                #expect(restored.allLayers.last?.raster?.pixel(atDocument: .zero).w == 1)
            }
        }.value
    }

    @Test @MainActor func placedWordsKeepExtentOnlyInExactStorage() throws {
        try withFolder { folder in
            let size = IntSize(width: 16, height: 16)
            let image = Document(size: size, pixelFormat: .rgba16u, background: .white)
            var options = ExportOptions()
            options.sixteenBit = true
            for format in [ExportFormat.png, .tiff] {
                let file = folder.appending(path: "image." + format.fileExtension)
                try DocumentActions.exportDocument(image, format: format, options: options, to: file)
                for destination in [PixelFormat.rgba8, .rgba16u, .rgba32f] {
                    for profile in [WorkingColorProfile.sRGB, .adobeRGB] {
                        var doc = Document(size: size, workingProfile: profile, pixelFormat: destination)
                        let source = try DocumentIO.readForPlacement(from: file, into: doc, settings: .init())
                        let placed = try EditorSession.transferredLayer(source, into: doc, origin: .zero,
                                                                        name: "Placed", settings: .init()).0
                        doc.layers.append(placed)
                        #expect((placed.raster?.declaredExtent != nil) == (destination == .rgba16u))
                        let url = folder.appending(path: "placed.chroma")
                        try DocumentIO.writeNative(doc, to: url)
                        let result = try DocumentIO.read(from: url)
                        #expect(result.layers.last?.raster?.surface.format == destination)
                        #expect(result.layers.last?.raster?.pixel(atDocument: .zero).w == 1)
                    }
                }
            }
        }
    }

    @Test func batchFilenamesRemainDistinctAfterCaseFolding() throws {
        try withFolder { folder in
            let rect = IntRect(x: 0, y: 0, width: 16, height: 16)
            let black = Layer.pixels("Black", buffer: PixelBuffer(width: 16, height: 16, fill: .black))
            let origin = IntPoint(x: 16, y: 0)
            let white = Layer.pixels("White", buffer: PixelBuffer(width: 16, height: 16, fill: .white), at: origin)
            var doc = Document(size: IntSize(width: 32, height: 16), layers: [black, white])
            for (a, b) in [("Straße", "Strasse"), ("ος", "οσ"), ("É", "e\u{301}")] {
                doc.slices = [Slice(rect: rect, name: a), Slice(rect: rect.offset(by: origin), name: b)]
                let boards = Document(size: rect.size, layers: [
                    .artboard(a, Artboard(rect: rect, background: .white)),
                    .artboard(b, Artboard(rect: rect, background: .black))
                ])
                let slices = try SliceExport.write(doc, baseName: "Doc", format: .png, to: folder)
                let artboards = try ArtboardExport.write(boards, baseName: "Board", format: .png, to: folder)
                for urls in [slices, artboards] {
                    let names = urls.map { $0.lastPathComponent.folding(options: .caseInsensitive, locale: nil) }
                    #expect(Set(names).count == 2)
                    let colors = try urls.compactMap { try DocumentIO.read(from: $0).activeLayer?.raster?.pixel(atDocument: .zero).x }
                    #expect(colors.sorted() == [0, 1])
                }
            }
        }
    }

    @Test func invalidNativeEditsPreserveTheOriginal() throws {
        try withFolder { folder in
            let url = folder.appending(path: "original.chroma")
            let base = Document(size: IntSize(width: 16, height: 16), pixelFormat: .rgba8, background: .white)
            try DocumentIO.writeNative(base, to: url)
            let original = try Data(contentsOf: url)
            var paths = base
            let path = VectorPath(name: "Path")
            paths.workPath = path
            paths.paths = [path]
            var offset = base
            offset.layers[0].withPixels { $0.offset.x = Int.max / 4 + 1 }
            for changed in [paths, offset] {
                #expect(throws: (any Error).self) { try DocumentIO.writeNative(changed, to: url) }
                #expect(try Data(contentsOf: url) == original)
            }
        }
    }
}
