import ChromaCore
import ChromaIO
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite(.serialized) struct CMYKDocumentFileTests {
    @Test(arguments: [ColorMode.rgb, .cmyk], [BitDepth.eight, .sixteen])
    func layerlessDocumentsReopen(mode: ColorMode, depth: BitDepth) throws {
        let size = IntSize(width: 4, height: 3)
        var document = mode == .cmyk
            ? Document(size: size, inkFormat: depth == .eight ? .cmyk8 : .cmyk16, profile: try .generic())
            : Document(size: size, pixelFormat: mode.pixelFormat(for: depth), background: nil)
        document.layers = []
        document.setActiveLayer(nil)
        for fileType in [ExportFormat.chroma, .psd] {
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + fileType.fileExtension)
            defer { try? FileManager.default.removeItem(at: url) }
            try DocumentActions.exportDocument(document, format: fileType, options: .init(), to: url)
            if fileType == .psd {
                let data = try Data(contentsOf: url)
                func length(at i: Int) -> Int {
                    data[i..<i+4].reduce(0) { $0 * 256 + Int($1) }
                }
                let resources = 30 + length(at: 26)
                let layerSection = resources + 4 + length(at: resources) + 4
                #expect(length(at: layerSection) == 2)
                #expect(data[layerSection+4..<layerSection+6].allSatisfy { $0 == 0 })
                let marker = depth == .sixteen ? "8BIMMt16" : "8BIMMtrn"
                #expect(data[layerSection+10..<layerSection+18] == Data(marker.utf8))
            }
            let restored = try DocumentIO.read(from: url)
            #expect(restored.layers.isEmpty)
            #expect(restored.activeLayerID == nil && restored.selectedLayerIDs.isEmpty)
            #expect(restored.colorMode == mode && restored.bitDepth == depth)
            #expect(restored.cmykProfile?.bytes == document.cmykProfile?.bytes)
        }
    }
}
