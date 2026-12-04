import ChromaCore
@testable import ChromaRender
import CoreGraphics
import Foundation
import Metal
import Testing

@Suite struct CMYKDisplayTests {
    @Test(arguments: CMYKFormat.allCases)
    func genericProfileDisplay(format: CMYKFormat) throws {
        try validate(.generic(), format: format)
    }

    @Test(arguments: PressFixtures.names)
    func pressProfileDisplay(name: String) throws {
        try validate(PressFixtures.profile(name), format: .cmyk16)
    }

    private func validate(_ profile: CMYKProfile, format: CMYKFormat) throws {
        let context = try MetalContext()
        let display = try #require(try ProfileDisplayKernel(profile: profile, device: context.device))
        let reference = try #require(try ProfileDisplayKernel.preview(profile).ownedReference())
        let count = Tile.size * Tile.size
        var seed: UInt32 = 330
        let maxCode = format.maximum
        var tile = CMYKTile(format: format)
        var referenceInput = [Float]()
        referenceInput.reserveCapacity(count * 4)
        tile.editPlanes { inks, coverage in
            for i in 0..<count {
                var sample = SIMD4<UInt16>.zero
                for channel in 0..<4 {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let random = UInt16(seed >> 16)
                    let normalized = Double(random) / 65535
                    let ink: Double
                    switch i / 8192 {
                    case 4: ink = channel == (i / 2048) % 4 ? normalized : 0
                    case 5: ink = 0.75 + 0.25 * normalized
                    case 6: ink = abs(((i >> channel) & 1 == 0 ? 0 : 1) - 0.002 * normalized)
                    case 7: ink = Double((i >> (channel * 3)) & 7) / 7
                    default: ink = normalized
                    }
                    sample[channel] = UInt16((ink * Double(maxCode)).rounded())
                    referenceInput.append(Float(sample[channel]) / Float(maxCode))
                }
                switch format {
                case .cmyk8:
                    inks.storeBytes(of: SIMD4<UInt8>(clamping: sample), toByteOffset: 4*i, as: SIMD4<UInt8>.self)
                    coverage[i] = 255
                case .cmyk16:
                    inks.storeBytes(of: sample, toByteOffset: 8*i, as: SIMD4<UInt16>.self)
                    coverage.storeBytes(of: maxCode, toByteOffset: 2*i, as: UInt16.self)
                }
            }
        }

        let size = IntSize(width: Tile.size, height: Tile.size)
        let composite = try CMYKComposite(size: size, context: context)
        let output = try context.makeTexture(width: Tile.size, height: Tile.size)
        let command = try context.makeFrameCommand(label: "Validate CMYK display")
        try composite.composite(CMYKTileBinding(tile, context: context), opacity: 1, first: true, command: command)
        try display.encode(ink: composite.ink, alpha: composite.alpha, into: output, command: command)
        // Drop the source binding and replace the live tile before submission.
        tile.editPlanes { $0.initializeMemory(as: UInt8.self, repeating: 0); $1.initializeMemory(as: UInt8.self, repeating: 0) }
        try command.complete()
        let result = context.readback(output)
        var errors = [Double]()
        for i in 0..<count {
            let j = i * 4
            let inputs = SIMD4<Double>(Double(referenceInput[j]), Double(referenceInput[j+1]),
                                       Double(referenceInput[j+2]), Double(referenceInput[j+3]))
            let expected = try reference.linearRGB(inputs)
            let actual = SIMD3<Double>(Double(result.data[j]), Double(result.data[j+1]), Double(result.data[j+2]))
            errors.append(CIEDE2000.distance(CIEDE2000.lab(linearP3: actual), CIEDE2000.lab(linearP3: expected)))
        }
        for (label, range) in [("random", 0..<32768), ("structured", 32768..<count)] {
            let sorted = errors[range].sorted()
            let p99 = sorted[Int(Double(sorted.count)*0.99)]
            let maximum = try #require(sorted.last)
            print("CMYK display \(profile.name) \(format) \(label) p99 \(p99) max \(maximum) ΔE00")
            #expect(p99 <= 0.07)
            #expect(maximum <= 0.12)
        }
    }
}

extension CMYKDisplayTests {
    @Test(arguments: CMYKFormat.allCases)
    func mergedInkTilesKeepTheMetalCanvasProof(format: CMYKFormat) throws {
        let context = try MetalContext()
        let size = IntSize(width: 261, height: 3)
        var doc = Document(size: size, inkFormat: format, profile: try .generic())
        let step = format.maximum / 15
        let backdrop = CMYKSample(ink: SIMD4(3, 12, 6, 0) &* step, alpha: format.maximum)
        let foreground = CMYKSample(ink: SIMD4(12, 3, 9, 3) &* step, alpha: format.maximum / 3)
        var back = CMYKRaster(format: format)
        back.fill(doc.bounds, with: backdrop)
        var front = CMYKRaster(format: format, at: IntPoint(x: 3, y: -1))
        front.fill(IntRect(x: 254, y: -1, width: 5, height: 3), with: foreground)
        let bottom = Layer(name: "Backdrop", content: .inks(back))
        let top = Layer(name: "Foreground", content: .inks(front))
        doc.layers = [bottom, top]

        let compositor = Compositor(context: context)
        let before = context.readback(try compositor.render(doc))
        let result = try doc.rasterizingInks(only: [bottom.id, top.id])
        doc.layers = [Layer(name: "Merged", content: .inks(result))]
        let after = context.readback(try compositor.render(doc))
        var maximum: Float = 0
        for y in 0..<size.height {
            for x in 0..<size.width {
                let a = before.pixel(x, y), b = after.pixel(x, y)
                for c in 0..<4 { maximum = max(maximum, abs(a[c] - b[c])) }
            }
        }
        #expect(maximum <= 1 / Float(format.maximum))
    }
}
