import Foundation

/// Layout of the first image file directory in a classic TIFF or BigTIFF.
struct TIFFDirectory {
    let little: Bool
    let width: Int
    let nextOffset: Int
    let fields: StrideTo<Int>

    init(_ data: Data) throws {
        guard data.count >= 8 else { throw IOError.corrupt("incomplete TIFF header") }
        let little = data.starts(with: [0x49, 0x49])
        guard little || data.starts(with: [0x4d, 0x4d]) else { throw IOError.corrupt("invalid TIFF byte order") }
        func value(_ start: Int, _ count: Int) -> Int { RasterICC.number(data, start, count, little: little) }
        let width: Int
        let countWidth: Int
        let directory: Int
        switch value(2, 2) {
        case 42: width = 4; countWidth = 2; directory = value(4, 4)
        case 43:
            guard data.count >= 16, value(4, 2) == 8, value(6, 2) == 0 else {
                throw IOError.corrupt("invalid BigTIFF header")
            }
            width = 8; countWidth = 8; directory = value(8, 8)
        default: throw IOError.unsupportedFormat("this TIFF directory version")
        }
        guard directory >= (width == 4 ? 8 : 16), directory <= data.count - countWidth else {
            throw IOError.corrupt("invalid TIFF directory")
        }
        let count = value(directory, countWidth)
        let entryWidth = 4 + 2 * width
        guard count >= 0, count <= 65_536,
              directory + countWidth + count * entryWidth <= data.count - width else {
            throw IOError.corrupt("incomplete TIFF directory")
        }
        self.little = little
        self.width = width
        let start = directory + countWidth
        nextOffset = start + count * entryWidth
        self.fields = stride(from: start, to: nextOffset, by: entryWidth)
    }

    func short(_ tag: Int, in data: Data) -> Int? {
        func value(_ start: Int, _ count: Int) -> Int { RasterICC.number(data, start, count, little: little) }
        guard let field = fields.first(where: { value($0, 2) == tag }),
              value(field + 2, 2) == 3, value(field + 4, width) == 1 else { return nil }
        return value(field + 4 + width, 2)
    }

}
