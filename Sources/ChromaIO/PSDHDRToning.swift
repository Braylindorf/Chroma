import Foundation

/// Float documents carry version 3 tone settings in the color-mode section, before image resources.
/// The published format defines the section framing. The two default presets are observed layouts.
enum PSDHDRToning {
    private static let neutralAdjustment: [Float] = [0, 0, 0, 0, 0, 1, 0]

    static func neutral(large: Bool) -> Data {
        var data = Data("hdrt".utf8)
        data.appendBE(UInt32(3))
        data.appendBE(Float(0.5).bitPattern)
        data.appendBE(UInt32(2))
        data.appendUnicode("Default\0")
        data.append(identity)
        if large {
            data.appendTag("hdra")
            data.appendBE(UInt32(6))
            for value in neutralAdjustment { data.appendBE(value.bitPattern) }
            data.appendBE(UInt16(0))
        }
        return data
    }

    private static let identity: Data = {
        var data = Data()
        data.appendBE(UInt16(2)) // Curve version and point count.
        data.appendBE(UInt16(2))
        for coordinate: UInt16 in [0, 0, 255, 255] { data.appendBE(coordinate) }
        data.append(contentsOf: [1, 1])
        for value: Float in [0, 0, 16] { data.appendBE(value.bitPattern) }
        data.appendBE(UInt32(1))
        data.appendBE(Float(0).bitPattern) // Exposure
        data.appendBE(Float(1).bitPattern) // Gamma
        return data
    }()

    /// Compare settings, ignoring the localized preset label. Some files append a version 6
    /// adjustment record. Any unrecognized fields must survive in the original.
    static func isDefault(_ section: ByteReader) throws -> Bool {
        if section.remaining == 0 { return true }
        var bytes = section
        guard try bytes.tag() == "hdrt", try bytes.u32() == 3 else { return false }
        let strength = Float(bitPattern: try bytes.number(UInt32.self))
        guard try bytes.u32() == 2 else { return false }
        try bytes.skip(bytes.u32() * 2)
        guard try bytes.bytes(identity.count) == identity else { return false }
        if bytes.remaining == 0 { return strength == 0.5 }
        guard try bytes.tag() == "hdra", try bytes.u32() == 6 else { return false }
        let settings: [Float]
        switch strength {
        case 0.5: settings = neutralAdjustment
        case 0.23: settings = [0, 20, 30, 0, 0, 1, 0]
        default: return false
        }
        for value in settings where try bytes.number(UInt32.self) != value.bitPattern { return false }
        return try bytes.u16() == 0 && bytes.remaining == 0
    }
}
