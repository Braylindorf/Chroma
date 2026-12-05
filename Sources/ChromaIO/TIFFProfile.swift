import Foundation

/// Validates the process-ink layout and preserves the ICC payload without bridging it through CGColorSpace.
enum TIFFProfile {
    static func read(_ data: Data, page: TIFFDirectory? = nil) throws -> Data? {
        let directory = try page ?? TIFFDirectory(data)
        let width = directory.width
        func value(_ offset: Int, _ bytes: Int) -> Int {
            RasterICC.number(data, offset, bytes, little: directory.little)
        }
        var photometric: Int?, samples = 1, inkSet = 1, inks = 4, extra: Int?
        for field in directory.fields {
            let tag = value(field, 2)
            guard [262, 277, 332, 334, 338].contains(tag) else { continue }
            guard value(field + 2, 2) == 3, value(field + 4, width) == 1 else {
                throw IOError.unsupportedFormat("this CMYK TIFF channel description")
            }
            let scalar = value(field + 4 + width, 2)
            switch tag {
            case 262: photometric = scalar
            case 277: samples = scalar
            case 332: inkSet = scalar
            case 334: inks = scalar
            default: extra = scalar
            }
        }
        guard photometric == 5, inkSet == 1, inks == 4,
              samples == 4 && extra == nil || samples == 5 && (extra == 1 || extra == 2) else {
            throw IOError.unsupportedFormat("CMYK TIFF with spot inks or an unidentified extra channel")
        }
        let profile = try TIFFRGBProfile.entry(in: data, page: directory).map { data.subdata(in: $0.payload) }
        if let profile, profile.count < 128 { throw IOError.corrupt("invalid TIFF ICC payload") }
        return profile
    }
}
