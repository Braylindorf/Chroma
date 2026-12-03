import ChromaCore
import Foundation
import Testing

@Suite struct ICCConversionTimingTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_INK_PROBE"] == "1"))
    func layeredProfileConversions() throws {
        let generic = try CMYKProfile.generic()
        let press = try PressFixtures.profile()
        for format in CMYKFormat.allCases {
            var doc = Document(size: IntSize(width: 6000, height: 4000), inkFormat: format,
                               profile: generic, background: .paper(format))
            for i in 0..<30 {
                var raster = CMYKRaster(format: format)
                raster.fill(IntRect(x: 2400+i*20, y: 1750+i*7, width: 300, height: 256), with: .black(format))
                var layer = Layer(name: "Ink", content: .inks(raster))
                layer.opacity = 0.25
                doc.layers.append(layer)
            }
            func timed(_ label: String, _ action: () throws -> Document) throws -> Document {
                let start = ProcessInfo.processInfo.systemUptime
                let result = try action()
                print("Profile timing \(format) \(label) \((ProcessInfo.processInfo.systemUptime-start)*1000) ms")
                return result
            }
            let rgb = try timed("CMYK-RGB") { try doc.convertedFromInks(toRGBAt: format.depth) }
            _ = try timed("RGB-CMYK") { try rgb.convertedInks(profile: press, format: format) }
            _ = try timed("CMYK-CMYK") { try doc.convertedInks(profile: press, format: format) }
        }
    }
}
