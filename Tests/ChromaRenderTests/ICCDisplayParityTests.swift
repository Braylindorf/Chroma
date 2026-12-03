import ChromaCore
@testable import ChromaRender
import Foundation
import Metal
import Testing

@Suite struct ICCDisplayParityTests {
    @Test func genericCMYK() throws {
        try validate(.generic())
    }

    @Test func pressProfile() throws {
        try validate(PressFixtures.profile())
    }

    private func validate(_ profile: CMYKProfile) throws {
        let context = try MetalContext()
        let display = try #require(try ProfileDisplayKernel(profile: profile, device: context.device))
        let patches: [SIMD4<UInt16>] = [
            .zero, [0, 0, 0, 65535], [0, 0, 0, 32768], [26319, 26319, 26319, 9092],
            [65535, 0, 0, 0], [0, 65535, 0, 0], [0, 0, 65535, 0], [49151, 9828, 14321, 32147],
        ]
        let coverages: [UInt16] = [65535, 43217, 16384, 0]
        let size = IntSize(width: Tile.size, height: Tile.size)
        var tile = CMYKTile(format: .cmyk16)
        tile.editPlanes { inks, alpha in
            let codes = inks.bindMemory(to: SIMD4<UInt16>.self)
            let coverage = alpha.bindMemory(to: UInt16.self)
            for y in 0..<size.height {
                for x in 0..<size.width {
                    let i = y * size.width + x
                    codes[i] = patches[x % patches.count]
                    coverage[i] = coverages[y % coverages.count]
                }
            }
        }
        let composite = try CMYKComposite(size: size, context: context)
        let output = try context.makeTexture(width: size.width, height: size.height)
        let command = try context.makeFrameCommand(label: "Check ICC display parity")
        try composite.composite(CMYKTileBinding(tile, context: context), opacity: 1, first: true, command: command)
        try display.encode(ink: composite.ink, alpha: composite.alpha, into: output, command: command)
        try command.complete()
        let result = context.readback(output)
        let reference = try #require(try ProfileDisplayKernel.preview(profile).ownedReference())
        #expect(result.pixel(0, 0) == .one)
        var errors = [Double]()
        for (y, code) in coverages.enumerated() {
            let alpha = Double(code) / 65535
            for (x, patch) in patches.enumerated() {
                let actual = SIMD4<Double>(result.pixel(x, y))
                // Float-to-half texture stores can choose the adjacent representable coverage.
                #expect(abs(actual.w - alpha) <= Double(Float16(alpha).ulp))
                if code == UInt16.max { #expect(actual.w == 1) }
                if alpha == 0 {
                    #expect(actual == .zero)
                    continue
                }
                let linear = try reference.linearRGB(SIMD4<Double>(patch) / 65535)
                let actualLab = CIEDE2000.lab(linearP3: SIMD3(actual.x, actual.y, actual.z) / alpha)
                errors.append(CIEDE2000.distance(actualLab, CIEDE2000.lab(linearP3: linear)))
            }
        }
        let maximum = try #require(errors.max())
        print("Associated display \(profile.name), maximum ΔE00 \(maximum)")
        // Includes Float32 stage arithmetic, association and the canvas's final Float16 rounding.
        #expect(maximum <= 0.12)
    }
}
