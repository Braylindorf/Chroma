import Foundation

/// PSD descriptor values used by adjustment layers, fills, and layer effects.
struct PSDDescriptor {
    indirect enum Value: Sendable {
        case number(Double)
        case double(Double)
        case unit(String, Double)
        case enumeration(String, String)
        case text(String)
        case list([Value])
        case boolean(Bool)
        case object(PSDDescriptor)
        case reference([Reference])
        case ignored
    }

    enum Reference {
        case named(type: String, name: String)
        case property(type: String, key: String)
        case enumerated(type: String, kind: String, id: String)
    }

    let type: String
    let entries: [(String, Value)]

    func number(_ key: String) -> Float? {
        guard let number = scalar(key), abs(number) <= Double(Float.greatestFiniteMagnitude) else { return nil }
        return Float(number)
    }

    func scalar(_ key: String) -> Double? {
        let number: Double
        switch value(key) {
        case .number(let value), .double(let value), .unit(_, let value): number = value
        default: return nil
        }
        return number.isFinite ? number : nil
    }

    func enumeration(_ key: String) -> String? {
        guard case .enumeration(_, let id)? = value(key) else { return nil }
        return id
    }

    func text(_ key: String) -> String? {
        guard case .text(let string)? = value(key) else { return nil }
        return string.last == "\0" ? String(string.dropLast()) : string
    }

    /// Count entries before filtering unsupported list items or selecting the first duplicate.
    var itemCounts: [String: Int] {
        var counts: [String: Int] = [:]
        for (key, value) in entries {
            if case .list(let items) = value { counts[key, default: 0] += items.count }
            else { counts[key, default: 0] += 1 }
        }
        return counts
    }

    func objects(_ key: String) -> [PSDDescriptor] {
        guard case .list(let items)? = value(key) else { return [] }
        return items.compactMap {
            guard case .object(let descriptor) = $0 else { return nil }
            return descriptor
        }
    }

    func boolean(_ key: String) -> Bool? {
        guard case .boolean(let result)? = value(key) else { return nil }
        return result
    }

    func object(_ key: String) -> PSDDescriptor? {
        guard case .object(let result)? = value(key) else { return nil }
        return result
    }

    func references(_ key: String) -> [Reference] {
        guard case .reference(let references)? = value(key) else { return [] }
        return references
    }

    private func value(_ key: String) -> Value? { entries.first { $0.0 == key }?.1 }

    static func readVersioned(_ bytes: inout ByteReader) throws -> PSDDescriptor {
        guard try bytes.u32() == 16 else { throw IOError.corrupt("unsupported PSD descriptor version") }
        return try read(&bytes, depth: 0)
    }

    /// Whether the document's layer comps resource lists any. Photoshop can write an empty one.
    static func listsLayerComps(_ resource: inout ByteReader) throws -> Bool {
        guard case .list(let comps)? = try readVersioned(&resource).value("list") else { return false }
        return !comps.isEmpty
    }

    /// Whether a layer's metadata record holds nothing but the time Photoshop last changed the layer.
    /// The same record can hold animation frames or a plug-in's data.
    static func holdsOnlyLayerTime(_ record: inout ByteReader) throws -> Bool {
        for _ in 0..<(try record.u32()) {
            guard try record.tag() == "8BIM", try record.tag() == "cust" else { return false }
            try record.skip(4)
            var item = try record.section(record.u32())
            let metadata = try readVersioned(&item)
            guard metadata.type == "metadata", metadata.entries.allSatisfy({ $0.0 == "layerTime" }) else { return false }
        }
        return true
    }

    private static func read(_ bytes: inout ByteReader, depth: Int) throws -> PSDDescriptor {
        guard depth < 24 else { throw IOError.corrupt("PSD descriptor nesting exceeds limit") }
        _ = try bytes.unicode()
        let type = try id(&bytes)
        let count = try bytes.u32()
        guard count <= bytes.remaining / 8 else { throw IOError.corrupt("truncated PSD descriptor") }
        var entries: [(String, Value)] = []
        for _ in 0..<count {
            let key = try id(&bytes)
            entries.append((key, try readValue(&bytes, depth: depth)))
        }
        return PSDDescriptor(type: type, entries: entries)
    }

    private static func readValue(_ bytes: inout ByteReader, depth: Int) throws -> Value {
        guard depth < 24 else { throw IOError.corrupt("PSD descriptor nesting exceeds limit") }
        switch try bytes.tag() {
        case "Objc", "GlbO": return .object(try read(&bytes, depth: depth + 1))
        case "obj ": return .reference(try readReferences(&bytes))
        case "long": return .number(Double(try bytes.i32()))
        case "doub": return .number(Double(bitPattern: try bytes.number(UInt64.self)))
        case "UntF":
            let unit = try bytes.tag()
            return .unit(unit, Double(bitPattern: try bytes.number(UInt64.self)))
        case "UnFl":
            let unit = try bytes.tag()
            return .unit(unit, Double(Float(bitPattern: try bytes.number(UInt32.self))))
        case "bool": return .boolean(try bytes.u8() != 0)
        case "TEXT": return .text(try bytes.unicode())
        case "enum":
            let type = try id(&bytes)
            return .enumeration(type, try id(&bytes))
        case "type", "GlbC":
            _ = try bytes.unicode()
            _ = try id(&bytes)
        case "tdta", "alis": try bytes.skip(bytes.u32())
        case "comp": try bytes.skip(8)
        case "VlLs":
            let count = try bytes.u32()
            guard count <= bytes.remaining / 4 else { throw IOError.corrupt("truncated PSD descriptor list") }
            return .list(try (0..<count).map { _ in try readValue(&bytes, depth: depth + 1) })
        default: throw IOError.corrupt("unsupported PSD descriptor item type")
        }
        return .ignored
    }

    private static func readReferences(_ bytes: inout ByteReader) throws -> [Reference] {
        let count = try bytes.u32()
        guard count <= bytes.remaining / 4 else { throw IOError.corrupt("truncated PSD descriptor reference") }
        var references: [Reference] = []
        for _ in 0..<count {
            switch try bytes.tag() {
            case "prop":
                try skipClassName(&bytes)
                references.append(.property(type: try id(&bytes), key: try id(&bytes)))
            case "name":
                try skipClassName(&bytes)
                let type = try id(&bytes)
                let name = try bytes.unicode()
                references.append(.named(type: type, name: name.last == "\0" ? String(name.dropLast()) : name))
            case "Enmr":
                try skipClassName(&bytes)
                references.append(.enumerated(type: try id(&bytes), kind: try id(&bytes), id: try id(&bytes)))
            case "Clss":
                try skipClassName(&bytes)
                _ = try id(&bytes)
            case "rele":
                try skipClassName(&bytes)
                _ = try id(&bytes)
                try bytes.skip(4)
            case "Idnt", "indx":
                try bytes.skip(4)
            default:
                throw IOError.corrupt("unsupported PSD descriptor reference")
            }
        }
        return references
    }

    private static func skipClassName(_ bytes: inout ByteReader) throws {
        try bytes.skip(bytes.u32() * 2)
    }

    private static func id(_ bytes: inout ByteReader) throws -> String {
        let size = try bytes.u32()
        return String(decoding: try bytes.bytes(size == 0 ? 4 : size), as: UTF8.self)
    }

    func versionedBytes() -> Data {
        var data = Data()
        data.appendBE(UInt32(16))
        append(to: &data)
        return data
    }

    private func append(to data: inout Data) {
        data.appendUnicode("\0")
        Self.appendID(type, to: &data)
        data.appendBE(UInt32(entries.count))
        for (key, value) in entries {
            Self.appendID(key, to: &data)
            Self.append(value, key: key, to: &data)
        }
    }

    private static func append(_ value: Value, key: String, to data: inout Data) {
        switch value {
        case .number(let number):
            if let integer = Int32(exactly: number), !["Rd  ", "Grn ", "Bl  ", "Hrzn", "Vrtc", "Intr"].contains(key) {
                data.appendTag("long")
                data.appendBE(integer)
            } else {
                append(.double(number), key: key, to: &data)
            }
        case .double(let number):
            data.appendTag("doub")
            data.appendBE(number.bitPattern)
        case .unit(let unit, let value):
            data.appendTag("UntF")
            data.appendTag(unit)
            data.appendBE(value.bitPattern)
        case .enumeration(let type, let id):
            data.appendTag("enum")
            appendID(type, to: &data)
            appendID(id, to: &data)
        case .text(let string):
            data.appendTag("TEXT")
            data.appendUnicode(string + "\0")
        case .boolean(let value):
            data.appendTag("bool")
            data.append(value ? 1 : 0)
        case .object(let descriptor):
            data.appendTag("Objc")
            descriptor.append(to: &data)
        case .list(let values):
            data.appendTag("VlLs")
            data.appendBE(UInt32(values.count))
            for value in values { append(value, key: key, to: &data) }
        case .reference(let references):
            data.appendTag("obj ")
            data.appendBE(UInt32(references.count))
            for reference in references { append(reference, to: &data) }
        case .ignored:
            data.appendTag("bool")
            data.append(0)
        }
    }

    private static func append(_ reference: Reference, to data: inout Data) {
        let tag: String
        let type: String
        switch reference {
        case .named(let classID, _): (tag, type) = ("name", classID)
        case .property(let classID, _): (tag, type) = ("prop", classID)
        case .enumerated(let classID, _, _): (tag, type) = ("Enmr", classID)
        }
        data.appendTag(tag)
        data.appendUnicode("\0")
        appendID(type, to: &data)
        switch reference {
        case .named(_, let name): data.appendUnicode(name + "\0")
        case .property(_, let key): appendID(key, to: &data)
        case .enumerated(_, let kind, let id):
            appendID(kind, to: &data)
            appendID(id, to: &data)
        }
    }

    private static func appendID(_ key: String, to data: inout Data) {
        data.appendBE(UInt32(key.utf8.count == 4 ? 0 : key.utf8.count))
        data.appendTag(key)
    }
}
