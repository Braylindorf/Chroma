import ChromaCore
import Foundation

/// PSD complements the four process planes and uses big-endian integers. Layer transparency
/// remains a positive coverage code. All translations are exact integer operations.
enum PSDInkChannels {
    static func raster(planes: [Int: Data], bounds: IntRect, depth: Int) throws -> CMYKRaster {
        let format: CMYKFormat = depth == 8 ? .cmyk8 : .cmyk16
        var result = CMYKRaster(format: format, at: bounds.origin)
        guard !bounds.isEmpty else { return result }
        let count = try FileIO.rasterByteCount(width: bounds.width, height: bounds.height, stride: format.sampleBytes)
        guard (0..<4).allSatisfy({ planes[$0]?.count == count }),
              planes[-1].map({ $0.count == count }) ?? true else { throw IOError.corrupt("missing CMYK layer channels") }
        let buffers = (0..<4).compactMap { planes[$0] } + (planes[-1].map { [$0] } ?? [])
        result.edit(bounds) { p, _ in
            let i = ((p.y-bounds.y)*bounds.width+p.x-bounds.x)*format.sampleBytes
            func code(_ c: Int) -> UInt16 {
                let plane = buffers[c], index = plane.startIndex + i
                if format == .cmyk8 { return UInt16(plane[index]) }
                return UInt16(plane[index]) << 8 | UInt16(plane[index+1])
            }
            let inks = SIMD4<UInt16>(repeating: format.maximum) &- SIMD4(code(0),code(1),code(2),code(3))
            return CMYKSample(ink: inks, alpha: buffers.count == 5 ? code(4) : format.maximum)
        }
        return result
    }

    static func row(width: Int, component: Int, format: CMYKFormat, depth: Int,
                    into output: UnsafeMutableRawBufferPointer, sample: (Int) -> CMYKSample) {
        for x in 0..<width {
            let p = sample(x)
            let value = component == 4 ? p.alpha : format.maximum-p.ink[component]
            if depth == 8 { output[x] = UInt8(value) }
            else {
                let full = format == .cmyk8 ? value*257 : value
                output.storeBytes(of: full.bigEndian, toByteOffset: 2*x, as: UInt16.self)
            }
        }
    }
}
