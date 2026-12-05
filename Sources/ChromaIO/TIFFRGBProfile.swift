import Foundation

/// The ICC field in a classic TIFF or BigTIFF image file directory.
enum TIFFRGBProfile {
    struct Entry {
        let field: Int
        let payload: Range<Int>
        let little: Bool
        let width: Int
    }

    static func entry(in data: Data, page: TIFFDirectory? = nil) throws -> Entry? {
        let directory = try page ?? TIFFDirectory(data)
        let width = directory.width
        let little = directory.little
        func value(_ start: Int, _ count: Int) -> Int { RasterICC.number(data, start, count, little: little) }
        var profile: Entry?
        for field in directory.fields {
            guard value(field, 2) == 34675 else { continue }
            let size = value(field + 4, width)
            let start = size <= width ? field + 4 + width : value(field + 4 + width, width)
            guard profile == nil, value(field + 2, 2) == 7, size >= 0, size <= RasterICC.maximumSize,
                  start >= 0, start <= data.count, size <= data.count - start else {
                throw IOError.corrupt("invalid TIFF ICC field")
            }
            profile = Entry(field: field, payload: start..<start + size, little: little, width: width)
        }
        return profile
    }
}
