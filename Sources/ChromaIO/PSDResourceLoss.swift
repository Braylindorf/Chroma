/// Document records that the writer omits. An unreadable record cannot prove it is empty.
enum PSDResourceLoss {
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
