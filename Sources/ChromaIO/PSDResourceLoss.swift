/// Document records that the writer omits. An unreadable record cannot prove it is empty.
enum PSDResourceLoss {
    static func image(_ id: Int, body: ByteReader) -> Bool {
        var body = body
        switch id {
        case 1026:
            // One 16-bit link ID per layer record, including group dividers. Even disabled links
            // retain their membership. Inspect every slot before the tree collapses the dividers.
            return !body.remaining.isMultiple(of: 2) || body.data[body.offset..<body.end].contains { $0 != 0 }
        case 1072:
            // A valid enabled flag alone cannot link a layer with ID zero.
            return body.data[body.offset..<body.end].contains { $0 > 1 }
        case 1054: return body.remaining != 4 || (try? body.u32()) != 0 // URL list.
        case 1065: return (try? PSDDescriptor.listsLayerComps(&body)) != false
        default: return false
        }
    }

    static func global(_ key: String, block: ByteReader) -> Bool {
        switch key {
        case "Anno":
            // Annotation version 2.1, followed by a 32-bit count. Notes have canvas positions.
            var body = block
            return body.remaining != 8 || (try? body.u32()) != 0x00020001 || (try? body.u32()) != 0
        case "lnkD", "lnk2", "lnk3", "lnkE", "Txt2": return true
        default: return false
        }
    }
}
