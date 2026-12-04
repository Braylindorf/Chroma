import ChromaCore
import Foundation
import PrismColorCore

/// Test-only CMYK profiles: macOS's Generic CMYK with a different ICC description, so a catalog press entry that
/// is matched by description can be "installed" or "located" without shipping anyone's press profile.
enum ProfileFixtures {
    static func cmyk(description: String) throws -> Data {
        try rewritingDescription(CMYKProfile.generic().bytes, to: description)
    }

    /// Writes `cmyk(description:)` to a new temporary file and returns its URL.
    static func cmykFile(description: String, name: String = "Fixture.icc") throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-profiles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try cmyk(description: description).write(to: url)
        return url
    }

    /// Scales a profile's media white and clears the ID. Only the absolute intent reads that white, and not for a
    /// display, so the result is an input profile.
    static func scalingWhite(_ data: Data, by scale: Double) throws -> Data {
        var bytes = [UInt8](data)
        func u32(_ o: Int) -> UInt32 { bytes[o..<o + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        let tag = (0..<Int(u32(128))).map { 132 + $0 * 12 }.first { Array(bytes[$0..<$0 + 4]) == Array("wtpt".utf8) }
        guard let tag else { throw ColorError("The profile has no media white.") }
        for o in stride(from: Int(u32(tag + 4)) + 8, to: Int(u32(tag + 4)) + 20, by: 4) {
            let value = Int32((Double(Int32(bitPattern: u32(o))) * scale).rounded())
            for i in 0..<4 { bytes[o + i] = UInt8(truncatingIfNeeded: value >> (24 - 8 * i)) }
        }
        bytes.replaceSubrange(12..<16, with: Array("scnr".utf8))
        for i in 84..<100 { bytes[i] = 0 }
        return Data(bytes)
    }

    /// Replaces a v2 profile's `desc` tag and drops its localized `dscm` tag, then fixes the size and clears the ID.
    static func rewritingDescription(_ data: Data, to text: String) throws -> Data {
        var bytes = [UInt8](data)
        func u32(_ o: Int) -> Int { bytes[o..<o + 4].reduce(0) { $0 << 8 | Int($1) } }
        func be32(_ v: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8((v >> $0) & 0xFF) } }
        func put(_ o: Int, _ v: Int) { bytes.replaceSubrange(o..<o + 4, with: be32(v)) }
        let ascii = Array(text.utf8) + [0]
        var tag = Array("desc".utf8) + [0, 0, 0, 0] + be32(ascii.count) + ascii
        tag += [0, 0, 0, 0, 0, 0, 0, 0] + [0, 0, 0] + [UInt8](repeating: 0, count: 67)
        while tag.count % 4 != 0 { tag.append(0) }
        while bytes.count % 4 != 0 { bytes.append(0) }
        let offset = bytes.count
        bytes += tag
        var count = u32(128)
        var i = 0
        while i < count {
            let entry = 132 + i * 12
            let signature = String(decoding: bytes[entry..<entry + 4], as: UTF8.self)
            if signature == "desc" {
                put(entry + 4, offset)
                put(entry + 8, tag.count)
            } else if signature == "dscm" {
                bytes.removeSubrange(entry..<entry + 12)
                count -= 1
                // Keep later offsets valid: the table shrank by 12 bytes.
                for j in 0..<count {
                    let e = 132 + j * 12
                    put(e + 4, u32(e + 4) - 12)
                }
                put(128, count)
                continue
            }
            i += 1
        }
        put(0, bytes.count)
        bytes.replaceSubrange(84..<100, with: [UInt8](repeating: 0, count: 16))
        return Data(bytes)
    }
}
