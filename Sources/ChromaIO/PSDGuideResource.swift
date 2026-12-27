import ChromaCore
import Foundation

/// Image resource 1032, version 1. Guide positions are signed 1/32-pixel values.
enum PSDGuideResource {
    static let id = 1032
    private static let recordBytes = 5

    static func read(_ body: inout ByteReader, onLoss: () -> Void) throws -> [Guide] {
        guard try body.u32() == 1 else { throw IOError.corrupt("unsupported PSD guides version") }
        try body.skip(8) // Grid cycles.
        let count = try body.u32()
        guard count == body.remaining / recordBytes, body.remaining.isMultiple(of: recordBytes) else {
            throw IOError.corrupt("invalid PSD guides length")
        }

        var guides: [Guide] = []
        for _ in 0..<count {
            let position = Double(try body.i32()) / 32
            switch try body.u8() {
            case 0: guides.append(Guide(orientation: .vertical, position: position))
            case 1: guides.append(Guide(orientation: .horizontal, position: position))
            default: onLoss()
            }
        }
        return guides
    }

    static func write(_ guides: [Guide]) throws -> Data {
        guard !guides.isEmpty else { return Data() }

        var records = Data()
        for guide in guides {
            // Unrepresentable positions cannot be recovered by clipping them to the file's range.
            guard let location = Int32(exactly: (guide.position * 32).rounded()) else { continue }
            records.appendBE(location)
            records.append(guide.orientation == .vertical ? 0 : 1)
        }
        guard !records.isEmpty else { return Data() }

        guard let count = UInt32(exactly: records.count / recordBytes) else {
            throw IOError.writeFailed("too many PSD guides")
        }
        var body = Data()
        body.appendBE(UInt32(1))
        body.appendBE(UInt32(576))
        body.appendBE(UInt32(576))
        body.appendBE(count)
        body.append(records)
        return body
    }
}
