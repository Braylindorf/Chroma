import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
import CoreGraphics
import Foundation
import Testing

/// Selection timings run independently of the resource gate so full-size scratch masks do not
/// change its footprint measurements. Run with CHROMA_PLATFORM_BENCH=simple|medium|complex.
@MainActor
@Suite(.serialized) struct BenchPlatform {
    nonisolated static let size = ProcessInfo.processInfo.environment["CHROMA_PLATFORM_BENCH"]

    @Test(.enabled(if: size != nil)) func selection() {
        let size: IntSize = switch Self.size {
        case "complex": IntSize(width: 6000, height: 4000)
        case "medium": IntSize(width: 4000, height: 3000)
        default: IntSize(width: 1920, height: 1080)
        }
        let rect = CGRect(x: size.width / 4, y: size.height / 4, width: size.width / 2, height: size.height / 2)
        let ellipse = SelectionOps.ellipse(rect, canvas: size)
        var colors = PixelBuffer(size: size)
        colors.data.withUnsafeMutableBufferPointer { pixels in
            for y in 0..<size.height {
                let green = Float16(Float(y) / Float(size.height))
                for x in 0..<size.width {
                    let i = (y * size.width + x) * 4
                    let alpha: Float16 = x.isMultiple(of: 5) ? 0.75 : 1
                    pixels[i] = Float16(Float(x) / Float(size.width)) * alpha
                    pixels[i + 1] = green * alpha
                    pixels[i + 2] = 0.25 * alpha
                    pixels[i + 3] = alpha
                }
            }
        }
        let seed = IntPoint(x: size.width / 2, y: size.height / 2)
        let target = colors.color(seed.x, seed.y)
        var result = ellipse
        let operations: [(String, () -> Selection)] = [
            ("feather", { SelectionOps.feather(ellipse, radius: 24) }),
            ("expand", { SelectionOps.expand(ellipse, by: 24) }),
            ("contract", { SelectionOps.contract(ellipse, by: 24) }),
            ("magic_wand", { SelectionOps.magicWand(image: colors, seed: seed, tolerance: 24,
                                                     contiguous: true, antiAlias: true) }),
            ("color_range", { SelectionOps.colorRange(image: colors, color: target, fuzziness: 35) })
        ]
        for (name, operation) in operations {
            let duration = Bench.median { Bench.time { result = operation() } }
            #expect(!result.isEmpty)
            Bench.report("platform_selection_\(name)_ms", duration)
        }
    }
}
