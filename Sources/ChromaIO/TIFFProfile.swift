import Foundation

/// ImageIO can normalize the ICC header when bridging an ICC file through CGColorSpace.
/// Preserve the source characterization directly in the primary classic TIFF directory.
enum TIFFProfile {
    private struct Entry {
        let field: Int
        let range: Range<Int>
        let little: Bool
    }

    private static func entry(in data: Data) throws -> Entry? {
        guard data.count >= 8 else { throw IOError.corrupt("truncated TIFF header") }
        let little = data.starts(with: [0x49,0x49])
        guard little || data.starts(with: [0x4d,0x4d]) else { throw IOError.corrupt("invalid TIFF byte order") }
        func value(_ offset: Int, _ bytes: Int) -> Int {
            (0..<bytes).reduce(0) { $0 | Int(data[offset+$1]) << (8*(little ? $1 : bytes-1-$1)) }
        }
        guard value(2,2) == 42 else { throw IOError.unsupportedFormat("this CMYK TIFF directory version") }
        let directory = value(4,4)
        guard directory >= 8, directory <= data.count-2 else { throw IOError.corrupt("invalid TIFF directory") }
        let count = value(directory,2)
        guard count <= (data.count-directory-2)/12 else { throw IOError.corrupt("truncated TIFF fields") }
        var icc: Entry?
        var photometric: Int?, samples = 1, inkSet = 1, inks = 4, extra: Int?
        for i in 0..<count {
            let field = directory+2+12*i
            let tag = value(field,2)
            if [262, 277, 332, 334, 338].contains(tag) {
                guard value(field+2,2) == 3, value(field+4,4) == 1 else {
                    throw IOError.unsupportedFormat("this CMYK TIFF channel description")
                }
                let scalar = value(field+8,2)
                switch tag {
                case 262: photometric = scalar
                case 277: samples = scalar
                case 332: inkSet = scalar
                case 334: inks = scalar
                default: extra = scalar
                }
            }
            guard tag == 34675 else { continue }
            let start = value(field+8,4), size = value(field+4,4)
            guard value(field+2,2) == 7, size >= 128, start <= data.count, size <= data.count-start
            else { throw IOError.corrupt("invalid TIFF ICC payload") }
            guard icc == nil else { throw IOError.corrupt("duplicate TIFF ICC profiles") }
            icc = Entry(field: field, range: start..<start+size, little: little)
        }
        guard photometric == 5, inkSet == 1, inks == 4,
              samples == 4 && extra == nil || samples == 5 && (extra == 1 || extra == 2) else {
            throw IOError.unsupportedFormat("CMYK TIFF with spot inks or an unidentified extra channel")
        }
        return icc
    }

    static func read(_ data: Data) throws -> Data? {
        try entry(in: data).map { data.subdata(in: $0.range) }
    }

    static func restore(_ profile: Data, into data: inout Data) throws {
        guard let field = try entry(in: data) else { throw IOError.writeFailed("ImageIO omitted the CMYK ICC tag") }
        if field.range.count == profile.count {
            data.replaceSubrange(field.range, with: profile)
            return
        }
        if !data.count.isMultiple(of: 2) { data.append(0) }
        guard let offset = UInt32(exactly: data.count), let count = UInt32(exactly: profile.count) else {
            throw IOError.writeFailed("CMYK ICC data exceeds classic TIFF limits")
        }
        for (index, value) in [(field.field+4, count), (field.field+8, offset)] {
            var encoded = field.little ? value.littleEndian : value.bigEndian
            withUnsafeBytes(of: &encoded) { data.replaceSubrange(index..<index+4, with: $0) }
        }
        data.append(profile)
    }
}
