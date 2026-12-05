import ChromaCore
import Foundation

/// Optional parameters after the layer mask's rectangle, outside code and flags.
struct PSDMaskParameters: Sendable {
    var pixel = MaskAdjustments()
    var vector = MaskAdjustments()
    var hasParameters = false

    static func read(_ body: inout ByteReader) throws -> Self {
        let flags = try body.u8()
        func readSettings(density: UInt8, feather: UInt8) throws -> MaskAdjustments {
            let fraction = flags & density == 0 ? 1 : Double(try body.u8()) / 255
            let radius = flags & feather == 0 ? 0 : Double(bitPattern: try body.number(UInt64.self))
            return MaskAdjustments(density: fraction, feather: radius)
        }
        let pixel = try readSettings(density: 1, feather: 2)
        let vector = try readSettings(density: 4, feather: 8)
        return Self(pixel: pixel, vector: vector, hasParameters: flags & 15 != 0)
    }

    var encoded: Data {
        var fields = Data()
        var flags: UInt8 = 0
        func append(_ settings: MaskAdjustments, density: UInt8, feather: UInt8) {
            if settings.density != 1 {
                flags |= density
                fields.append(UInt8((settings.density * 255).rounded()))
            }
            if settings.feather != 0 {
                flags |= feather
                fields.appendBE(settings.feather.bitPattern)
            }
        }
        append(pixel, density: 1, feather: 2)
        append(vector, density: 4, feather: 8)
        return flags == 0 ? Data() : Data([flags]) + fields
    }
}
