import ChromaCore
import Foundation

/// Optional parameters after the layer mask's rectangle, outside code and flags.
struct PSDMaskParameters: Sendable {
    var pixel = MaskAdjustments()
    var vector = MaskAdjustments()
    var requiresSaveAs = false

    /// PSD has no switch for a mask's feather boundary. In a Chroma export the usual
    /// rule is the mask's outside code. Mark the layers that keep PSD edge sampling.
    static let edgeMetadata: Data = {
        let entry = PSDDescriptor(type: "metadata", entries: [("chromaFeatherAtCanvas", .boolean(true))]).versionedBytes()
        var data = Data()
        data.appendBE(UInt32(1))
        data.appendTag("8BIMcust")
        data.appendBE(UInt32(0))
        data.appendBE(UInt32(entry.count))
        data.append(entry)
        return data
    }()

    // PSD feather describes Gaussian sigma. The native blur takes twice that value.
    private static let radiusPerSigma = 2.0

    static func read(_ body: inout ByteReader, legacyRadius: Bool = false) throws -> Self {
        let flags = try body.u8()
        var loss = flags & ~15 != 0
        func readSettings(density: UInt8, feather: UInt8) throws -> MaskAdjustments {
            let fraction = flags & density == 0 ? 1 : Double(try body.u8()) / 255
            let stored = flags & feather == 0 ? 0 : Double(bitPattern: try body.number(UInt64.self))
            let radius = legacyRadius ? stored : stored * radiusPerSigma
            let settings = MaskAdjustments(density: fraction, feather: radius)
            if settings.feather != radius { loss = true }
            return settings
        }
        let pixel = try readSettings(density: 1, feather: 2)
        let vector = try readSettings(density: 4, feather: 8)
        return Self(pixel: pixel, vector: vector, requiresSaveAs: loss)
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
                fields.appendBE((settings.feather / Self.radiusPerSigma).bitPattern)
            }
        }
        append(pixel, density: 1, feather: 2)
        append(vector, density: 4, feather: 8)
        return flags == 0 ? Data() : Data([flags]) + fields
    }
}
