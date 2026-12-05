import Foundation

enum ICCBoxes {
    struct Box {
        let type: String
        let range: Range<Int>
        let body: Range<Int>
    }

    static func children(_ data: Data, in range: Range<Int>, limit: Int = 65_536) throws -> [Box] {
        var start = range.lowerBound
        var boxes: [Box] = []
        while start < range.upperBound {
            guard boxes.count < limit else { throw IOError.corrupt("too many image container boxes") }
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

/// A `colr` property describes the associated item, which may be a secondary display image.
enum HEIFProfile {
    struct Entry {
        let payload: Range<Int>?
        let color: ICCBoxes.Box
        let properties: ICCBoxes.Box
        let itemProperties: ICCBoxes.Box
        let metadata: ICCBoxes.Box
    }

    static func profile(in data: Data, includeCodedColor: Bool = false, itemID: Int? = nil) throws -> Entry? {
        guard let metadata = try ICCBoxes.children(data, in: 0..<data.count).first(where: { $0.type == "meta" }),
              metadata.body.count >= 4 else { return nil }
        let boxes = try ICCBoxes.children(data, in: metadata.body.lowerBound + 4..<metadata.body.upperBound)
        guard let primary = boxes.first(where: { $0.type == "pitm" }),
              let itemProperties = boxes.first(where: { $0.type == "iprp" }) else { return nil }
        let id = try itemID ?? primaryID(in: data, box: primary)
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

    /// Item IDs for a still-image collection. The decoder indexes these in ID order.
    /// Require its count and primary index to agree before using the associations.
    static func imageItems(in data: Data, count: Int, primaryIndex: Int) throws -> [Int]? {
        guard let metadata = try ICCBoxes.children(data, in: 0..<data.count).first(where: { $0.type == "meta" }),
              metadata.body.count >= 4 else { return nil }
        let boxes = try ICCBoxes.children(data, in: (metadata.body.lowerBound + 4)..<metadata.body.upperBound)
        guard let information = boxes.first(where: { $0.type == "iinf" }),
              let primary = boxes.first(where: { $0.type == "pitm" }), information.body.count >= 6 else { return nil }
        let start = information.body.lowerBound
        let width = data[start] == 0 ? 2 : 4
        guard information.body.count >= 4 + width else { throw IOError.corrupt("incomplete HEIF item information") }
        let maximumItems = RasterPages.maximumCount * 4
        guard RasterICC.number(data, start + 4, width) <= maximumItems else {
            throw IOError.corrupt("too many HEIF items")
        }
        let entries = try ICCBoxes.children(data, in: (start + 4 + width)..<information.body.upperBound, limit: maximumItems)
        let imageTypes: Set<String> = ["hvc1", "hev1", "av01", "grid", "iden", "iovl", "unci", "jpeg", "j2k1", "vvc1"]
        var items: Set<Int> = []
        for entry in entries where entry.type == "infe" {
            let start = entry.body.lowerBound
            guard entry.body.count >= 12 else { continue }
            let version = data[start]
            guard version == 2 || version == 3, data[start + 3] & 1 == 0 else { continue }
            let width = version == 2 ? 2 : 4
            let typeStart = start + 6 + width
            guard entry.body.upperBound - typeStart >= 4 else { throw IOError.corrupt("incomplete HEIF item type") }
            let type = String(decoding: data[typeStart..<(typeStart + 4)], as: UTF8.self)
            if imageTypes.contains(type) { items.insert(RasterICC.number(data, start + 4, width)) }
        }
        for references in boxes where references.type == "iref" {
            let start = references.body.lowerBound
            guard references.body.count >= 4 else { throw IOError.corrupt("incomplete HEIF item references") }
            let width = data[start] == 0 ? 2 : 4
            for reference in try ICCBoxes.children(data, in: (start + 4)..<references.body.upperBound) {
                guard ["thmb", "auxl", "dimg"].contains(reference.type) else { continue }
                let from = reference.body.lowerBound
                guard reference.body.count >= width + 2 else { throw IOError.corrupt("incomplete HEIF image reference") }
                if reference.type != "dimg" {
                    items.remove(RasterICC.number(data, from, width))
                } else {
                    let targets = RasterICC.number(data, from + width, 2)
                    guard targets <= (reference.body.count - width - 2) / width else {
                        throw IOError.corrupt("incomplete HEIF derived image reference")
                    }
                    for offset in 0..<targets {
                        items.remove(RasterICC.number(data, from + width + 2 + offset * width, width))
                    }
                }
            }
        }
        let sorted = items.sorted()
        guard sorted.count == count, sorted.indices.contains(primaryIndex),
              try sorted[primaryIndex] == primaryID(in: data, box: primary) else { return nil }
        return sorted
    }

    private static func primaryID(in data: Data, box: ICCBoxes.Box) throws -> Int {
        guard box.body.count >= 6 else { throw IOError.corrupt("incomplete HEIF primary item") }
        let width = data[box.body.lowerBound] == 0 ? 2 : 4
        guard box.body.count >= 4 + width else { throw IOError.corrupt("invalid HEIF primary item ID") }
        return RasterICC.number(data, box.body.lowerBound + 4, width)
    }

}
