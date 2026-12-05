import ChromaCore
import ChromaIO
import Foundation

extension AppModel {
    func open(_ inventory: RasterPages, choice: RasterPageChoice) async throws -> EditorSession {
        let selected: Int
        let canvas: IntSize?
        switch choice {
        case .selected(let index): (selected, canvas) = (index, nil)
        case .layers: (selected, canvas) = (0, try inventory.layerCanvasSize())
        }

        profileLibrary.load()
        let eight = assumedRGBProfile(depth: .eight) ?? .sRGB
        let sixteen = assumedRGBProfile(depth: .sixteen) ?? .sRGB
        let settings = colorSettings.conversion
        let document = try await Task.detached(priority: .userInitiated) {
            let reader = RasterPages.Reader(inventory)
            func labProfile(_ depth: BitDepth) -> WorkingColorProfile { depth == .sixteen ? sixteen : eight }
            let decoded = try reader.read(selected, labProfile: labProfile, settings: settings)
            let first = await self.assumingColorSettings(decoded)
            guard let canvas else { return first }
            guard first.size == inventory.pages[0].size else {
                throw IOError.corrupt("picture dimensions do not match the page directory")
            }
            guard var firstLayer = first.activeLayer else { throw IOError.corrupt("the first picture has no pixels") }
            firstLayer.name = inventory.name(for: 0)
            firstLayer.locks = []
            var layers = [firstLayer]
            for page in inventory.pages.dropFirst() {
                try Task.checkCancellation()
                let name = inventory.name(for: page.id)
                var layer = try autoreleasepool {
                    let input = try reader.readForLayer(page.id, into: first, labProfile: labProfile, settings: settings)
                    guard input.size == page.size, let original = input.activeLayer else {
                        throw IOError.corrupt("picture dimensions do not match the page directory")
                    }
                    if input.colorMode == first.colorMode, input.bitDepth == first.bitDepth,
                       input.colorProfile.digest == first.colorProfile.digest, input.cmykProfile == first.cmykProfile {
                        return original
                    }
                    return try EditorSession.transferredLayer(input, into: first, origin: .zero, name: name, settings: settings).0
                }
                layer.name = name
                layer.locks = []
                layer.isVisible = false
                layers.append(layer)
            }
            var result = first
            result.size = canvas
            result.layers = Array(layers.reversed())
            result.setActiveLayer(firstLayer.id)
            return result
        }.value
        return presentOpened(document, from: inventory.url)
    }
}
