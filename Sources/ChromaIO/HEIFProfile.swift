import Foundation

enum ICCBoxes {
    struct Box {
        let type: String
        let range: Range<Int>
        let body: Range<Int>
    }

    static func children(_ data: Data, in range: Range<Int>) throws -> [Box] {
        var start = range.lowerBound
        var boxes: [Box] = []
        while start < range.upperBound {
            let remaining = range.upperBound - start
            guard remaining >= 8 else { throw IOError.corrupt("incomplete image container box") }
            let shortSize = RasterICC.number(data, start, 4)
            let header = shortSize == 1 ? 16 : 8
            guard remaining >= header else { throw IOError.corrupt("incomplete extended box header") }
            let size = switch shortSize {
            case 0: remaining
            case 1: RasterICC.number(data, start + 8, 8)
            default: shortSize
            }
            guard size >= header, size <= remaining else { throw IOError.corrupt("invalid image container box size") }
            let type = String(decoding: data[start + 4..<start + 8], as: UTF8.self)
            boxes.append(Box(type: type, range: start..<start + size, body: start + header..<start + size))
            start += size
        }
        return boxes
    }
}

/// `colr` is an item property. Only the ICC associated with the primary image characterizes its pixels.
enum HEIFProfile {
    struct Entry {
        let payload: Range<Int>?
        let color: ICCBoxes.Box
        let properties: ICCBoxes.Box
        let itemProperties: ICCBoxes.Box
        let metadata: ICCBoxes.Box
    }

    static func profile(in data: Data, includeCodedColor: Bool = false) throws -> Entry? {
        guard let metadata = try ICCBoxes.children(data, in: 0..<data.count).first(where: { $0.type == "meta" }),
              metadata.body.count >= 4 else { return nil }
        let boxes = try ICCBoxes.children(data, in: metadata.body.lowerBound + 4..<metadata.body.upperBound)
        guard let primary = boxes.first(where: { $0.type == "pitm" }),
              let itemProperties = boxes.first(where: { $0.type == "iprp" }) else { return nil }
        guard primary.body.count >= 6 else { throw IOError.corrupt("incomplete HEIF primary item") }
        let idWidth = data[primary.body.lowerBound] == 0 ? 2 : 4
        guard primary.body.count >= 4 + idWidth else { throw IOError.corrupt("invalid HEIF primary item ID") }
        let id = RasterICC.number(data, primary.body.lowerBound + 4, idWidth)
        let propertyBoxes = try ICCBoxes.children(data, in: itemProperties.body)
        guard let properties = propertyBoxes.first(where: { $0.type == "ipco" }) else { return nil }
        let definitions = try ICCBoxes.children(data, in: properties.body)
        var profile: Entry?
        var codedColor: Entry?
        for box in propertyBoxes where box.type == "ipma" {
            var cursor = box.body.lowerBound
            func next(_ width: Int) throws -> Int {
                guard width <= box.body.upperBound - cursor else { throw IOError.corrupt("incomplete HEIF item association") }
                defer { cursor += width }
                return RasterICC.number(data, cursor, width)
            }
            let version = try next(1)
            let flags = try next(3)
            let count = try next(4)
            let width = flags & 1 == 0 ? 1 : 2
            for _ in 0..<count {
                let item = try next(version == 0 ? 2 : 4)
                let associations = try next(1)
                for _ in 0..<associations {
                    let index = try next(width) & (width == 1 ? 0x7f : 0x7fff)
                    guard item == id, index != 0 else { continue }
                    guard index <= definitions.count else { throw IOError.corrupt("invalid HEIF item property index") }
                    let color = definitions[index - 1]
                    guard color.type == "colr", color.body.count >= 4 else { continue }
                    let start = color.body.lowerBound
                    let isICC = RasterICC.tag(data, start, "prof") || RasterICC.tag(data, start, "rICC")
                    if isICC {
                        guard profile == nil, color.body.count - 4 <= RasterICC.maximumSize else {
                            throw IOError.corrupt("duplicate or oversized HEIF ICC profile")
                        }
                    } else if !includeCodedColor || !RasterICC.tag(data, start, "nclx") {
                        continue
                    }
                    let entry = Entry(payload: isICC ? start + 4..<color.body.upperBound : nil,
                                      color: color, properties: properties, itemProperties: itemProperties, metadata: metadata)
                    if isICC { profile = entry } else { codedColor = entry }
                }
            }
        }
        return profile ?? codedColor
    }
}
