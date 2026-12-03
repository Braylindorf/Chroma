import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaUI
import Foundation
import ImageIO
import PrismColorCore
import Testing

@MainActor @Suite(.serialized) struct Exact16TransferTests {
    struct Route: Sendable {
        let from: PixelFormat
        let to: PixelFormat
        static let all = PixelFormat.allCases.map { Self(from: $0, to: .rgba16u) }
            + PixelFormat.allCases.filter { $0 != .rgba16u }.map { Self(from: .rgba16u, to: $0) }
    }

    private let words: [SIMD4<UInt16>] = [
        .zero, SIMD4(61997, 14439, 12309, 0), SIMD4(50789, 40697, 30031, 13833), SIMD4(33777, 45559, 54337, 65535)
    ]

    @Test(arguments: Route.all, [false, true])
    func directPlacementUsesTheFinalFormatAndProfile(_ route: Route, differentProfile: Bool) async throws {
        let source = source(format: route.from)
        let destination: WorkingColorProfile = differentProfile ? .adobeRGB : .sRGB
        let target = EditorSession(document: Document(size: source.size, workingProfile: destination, pixelFormat: route.to),
                                   name: "Destination", app: AppModel())
        let reference = try ICCConversion(from: source.colorProfile.icc, to: destination.icc,
                                          intent: target.app.colorSettings.conversion.intent, policy: .chroma,
                                          compensateBlack: target.app.colorSettings.conversion.compensateBlack)
        await target.placeImage(source, named: "Placed", centeredAt: CGPoint(x: 8, y: 8))?.value
        let placed = try #require(target.document.activeLayer?.raster)
        let original = try #require(source.activeLayer?.raster)
        #expect(placed.surface.format == route.to)
        for i in words.indices {
            let point = IntPoint(x: i, y: 0)
            let straight = raw(original, at: point)
            let converted = !differentProfile || straight == .zero ? straight : reference.convert(straight)
            let actual = raw(placed, at: point)
            if route.to.isPremultiplied {
                let premultiplied = placed.pixel(atDocument: point)
                let a = straight.w
                let expected = SIMD4(converted.x * a, converted.y * a, converted.z * a, a)
                for c in 0..<4 {
                    if route.to == .rgba16f {
                        let found = Int(Float16(premultiplied[c]).bitPattern)
                        let wanted = Int(Float16(min(max(expected[c], 0), 1)).bitPattern)
                        #expect(abs(found - wanted) <= 1)
                    } else {
                        #expect(abs(Double(premultiplied[c]) - expected[c]) <= 2e-6)
                    }
                }
            } else {
                let maximum = route.to == .rgba16u ? 65535.0 : 255.0
                for c in 0..<4 {
                    let expected = c == 3 ? straight.w : converted[c]
                    #expect(abs(actual[c] * maximum - (min(max(expected, 0), 1) * maximum).rounded()) <= 1.00001)
                }
            }
        }
        target.undo()
        #expect(target.document.layers.count == 1)
        target.redo()
        #expect(target.document.layers.count == 2)
    }

    @Test(arguments: [ExportFormat.png, .tiff], [false, true])
    func external16BitClipboardRetainsAvailableDeviceCodes(format: ExportFormat, changeProfile: Bool) async throws {
        let source = source(format: .rgba16u)
        let destination: WorkingColorProfile = changeProfile ? .adobeRGB : .sRGB
        let target = EditorSession(document: Document(size: source.size, workingProfile: destination, pixelFormat: .rgba16u),
                                   name: "Destination", app: AppModel())
        let settings = target.app.colorSettings.conversion
        let reference = try ICCConversion(from: source.colorProfile.icc, to: destination.icc, intent: settings.intent,
                                          policy: .chroma, compensateBlack: settings.compensateBlack)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("external-\(UUID()).\(format.fileExtension)")
        defer { try? FileManager.default.removeItem(at: url) }
        var options = ExportOptions()
        options.sixteenBit = true
        try DocumentIO.exportExact16(source, format: format, options: options, to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.setData(try Data(contentsOf: url), forType: format == .png ? .png : .tiff))
        #expect(board.string(forType: EditorSession.exact16ClipboardType) == nil)
        #expect(target.inkReason(.paste) == nil)
        let history = target.history.current.id
        await target.paste(from: board)?.value
        let pasted = try #require(target.document.activeLayer?.raster)
        #expect(pasted.surface.format == .rgba16u)
        for (x, word) in words.enumerated() {
            let actual = try #require(pasted.exact16Pixel(at: pasted.offset + IntPoint(x: x, y: 0)))
            let values = SIMD4<Double>(word) / 65535
            let expected = changeProfile && word != .zero ? reference.convert(values) : values
            for c in 0..<3 {
                let code = Int((min(max(expected[c], 0), 1) * 65535).rounded())
                #expect(abs(Int(actual[c]) - code) <= (changeProfile ? 1 : 0))
            }
            #expect(actual.w == word.w)
        }
        #expect(target.history.current.id != history)
        target.undo()
        #expect(target.history.current.id == history)
    }

    @Test func external8BitClipboardExpandsByteCodesAndPreservesExistingTile() async throws {
        let bytes = Data([17, 131, 240, 255])
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let image = try #require(CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
                                        space: WorkingColorProfile.sRGB.cgColorSpace,
                                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let png = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        try #require(CGImageDestinationFinalize(encoder))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.setData(png as Data, forType: .png))
        let target = EditorSession(document: source(format: .rgba16u), name: "Destination", app: AppModel())
        let id = try #require(target.document.activeLayerID)
        let coord = TileCoord(x: 0, y: 0)
        let tile = try #require(target.document.activeLayer?.raster?.surface.tiles[coord])
        await target.paste(from: board)?.value
        let pasted = try #require(target.document.activeLayer?.raster)
        #expect(pasted.exact16Pixel(at: pasted.offset) == SIMD4<UInt16>(17 * 257, 131 * 257, 240 * 257, .max))
        let kept = try #require(target.document.layer(id)?.raster?.surface.tiles[coord])
        #expect(tile.storage === kept.storage && tile.version == kept.version)
    }

    private func source(format: PixelFormat) -> Document {
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(x: 0, y: 0, width: words.count, height: 1)) { p, _ in words[p.x] }
        var document = Document(size: IntSize(width: 16, height: 16), pixelFormat: .rgba16u,
                                layers: [Layer(name: "Source", content: .pixels(raster))])
        document.convertPixelFormat(to: format)
        return document
    }

    private func raw(_ raster: RasterContent, at point: IntPoint) -> SIMD4<Double> {
        if let bits = raster.exact16Pixel(at: point) { return SIMD4<Double>(bits) / 65535 }
        if raster.surface.format == .rgba8, let tile = raster.surface.tiles[TileCoord(x: 0, y: 0)] {
            return tile.withUnsafeBytes {
                SIMD4<Double>($0.load(fromByteOffset: point.x * 4, as: SIMD4<UInt8>.self)) / 255
            }
        }
        let p = SIMD4<Double>(raster.pixel(atDocument: point))
        return p.w == 0 ? .zero : SIMD4(p.x / p.w, p.y / p.w, p.z / p.w, p.w)
    }
}
