import Foundation
import zlib

enum APNGFrames {
    /// ImageIO can return the wrong frame when the default PNG image is separate from the
    /// animation. Make that poster an initial frame that clears the canvas before playback.
    /// The inventory omits the synthetic frame, so selection still indexes the real frames.
    static func withPosterFrame(_ data: Data) throws -> Data? {
        guard data.starts(with: Exact16PNG.signature), data.count >= 33 else { return nil }
        var offset = 8
        var control: Range<Int>?
        while let chunk = try chunk(in: data, at: offset) {
            if chunk.tag == "fcTL" || chunk.tag == "IEND" { return nil }
            if chunk.tag == "acTL" { control = chunk.body }
            if chunk.tag == "IDAT" { break }
            offset = chunk.body.upperBound + 4
        }
        guard let control else { return nil }
        guard control.count == 8 else { throw IOError.corrupt("invalid APNG animation control") }
        let count = RasterICC.number(data, control.lowerBound, 4)
        guard (1...RasterPages.maximumCount).contains(count) else { throw IOError.corrupt("invalid APNG frame count") }
        // The transformed stream has one extra control plus the original encoded data. Bound
        // the backing allocation before constructing it.
        guard data.count <= FileIO.maximumRasterBytes / 4 else { throw IOError.corrupt("APNG poster exceeds the supported allocation size") }

        var result = Exact16PNG.signature
        result.reserveCapacity(data.count + 38)
        var expectedSequence = 0
        var frames = 0
        var inserted = false
        offset = 8
        while let chunk = try chunk(in: data, at: offset) {
            try Task.checkCancellation()
            let end = chunk.body.upperBound + 4
            if chunk.tag == "IDAT", !inserted {
                var frame = Data()
                frame.appendBE(UInt32(0))
                frame.append(data[16..<24])  // canvas width and height
                frame.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0])
                result.append(Exact16PNG.chunk("fcTL", frame))
                inserted = true
            }
            switch chunk.tag {
            case "acTL", "fcTL", "fdAT":
                let check = data.withUnsafeBytes { raw in
                    crc32(0, raw.bindMemory(to: UInt8.self).baseAddress?.advanced(by: offset + 4), UInt32(chunk.body.count + 4))
                }
                guard Int(check) == RasterICC.number(data, chunk.body.upperBound, 4) else {
                    throw IOError.corrupt("bad APNG chunk checksum")
                }
                let value: Int
                if chunk.tag == "acTL" {
                    guard chunk.body == control else { throw IOError.corrupt("duplicate APNG animation control") }
                    value = count + 1
                } else {
                    guard inserted, chunk.body.count >= 4,
                          RasterICC.number(data, chunk.body.lowerBound, 4) == expectedSequence else {
                        throw IOError.corrupt("invalid APNG frame sequence")
                    }
                    expectedSequence += 1
                    if chunk.tag == "fcTL" { frames += 1 }
                    value = expectedSequence
                }
                var body = Data()
                body.appendBE(UInt32(value))
                body.append(data[(chunk.body.lowerBound + 4)..<chunk.body.upperBound])
                result.append(Exact16PNG.chunk(chunk.tag, body))
            default:
                result.append(data[offset..<end])
            }
            if chunk.tag == "IEND" {
                guard inserted, frames == count, end == data.count else { throw IOError.corrupt("invalid APNG frame count") }
                return result
            }
            offset = end
        }
        throw IOError.corrupt("incomplete APNG")
    }

    static func chunk(in data: Data, at offset: Int) throws -> (tag: String, body: Range<Int>)? {
        guard offset < data.count else { return nil }
        guard offset <= data.count - 12 else { throw IOError.corrupt("truncated PNG chunk") }
        let length = RasterICC.number(data, offset, 4)
        guard length <= min(Int(Int32.max), data.count - offset - 12) else { throw IOError.corrupt("invalid PNG chunk size") }
        return (String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self), (offset + 8)..<(offset + 8 + length))
    }
}
