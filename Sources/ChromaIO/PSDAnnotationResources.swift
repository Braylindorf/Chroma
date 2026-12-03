import ChromaCore
import CoreGraphics
import Foundation

/// Document-level Color Sampler and Slice tool data in PSD and PSB.
enum PSDAnnotationResources {
    static let slicesID = 1050
    static let legacySamplersID = 1038
    static let samplersID = 1073

    static func readSamplers(_ body: inout ByteReader, legacy: Bool, canvas: CGRect) throws -> [ColorSampler] {
        let version = try body.u32()
        let count = try body.u32()
        let depth: Bool
        switch version {
        case 1: depth = false
        case 2 where !legacy: depth = true
        case 3 where !legacy:
            // Some v3 records include the depth field even with fixed-point coordinates.
            depth = body.remaining == count * 16
        default: throw IOError.corrupt("unsupported PSD color sampler version")
        }
        let stride = (version == 3 ? 14 : 10) + (depth ? 2 : 0)
        guard body.remaining == count * stride else { throw IOError.corrupt("invalid PSD color sampler length") }

        var samplers: [ColorSampler] = []
        for _ in 0..<count {
            let recordVersion = version == 3 ? try body.u32() : version
            let y: Double
            let x: Double
            switch recordVersion {
            case 1:
                y = Double(try body.i32()) / 16
                x = Double(try body.i32()) / 16
            case 2:
                y = Double(Float(bitPattern: try body.number(UInt32.self)))
                x = Double(Float(bitPattern: try body.number(UInt32.self)))
            default: throw IOError.corrupt("unsupported PSD color sampler record version")
            }
            try body.skip(depth ? 4 : 2) // Info readout color space and optional depth.
            let point = CGPoint(x: x, y: y)
            if x.isFinite, y.isFinite, canvas.contains(point) {
                samplers.append(ColorSampler(at: point))
                if samplers.count == ColorSampler.limit { break }
            }
        }
        return samplers
    }

    static func writeSamplers(_ document: Document, layout: PSDColorLayout) -> Data {
        let canvas = document.bounds.cgRect
        let samplers = document.colorSamplers.lazy
            .filter { $0.x.isFinite && $0.y.isFinite && canvas.contains($0.location) }
            .prefix(ColorSampler.limit)
        guard !samplers.isEmpty else { return Data() }
        let colorSpace: Int16
        switch layout.mode {
        case .rgb: colorSpace = layout.depth == 32 ? 18 : 0
        case .cmyk: colorSpace = 2
        case .lab: colorSpace = 7
        case .grayscale, .bitmap: colorSpace = layout.depth == 32 ? 17 : 8
        }
        var body = Data()
        body.appendBE(UInt32(3))
        body.appendBE(UInt32(samplers.count))
        for sampler in samplers {
            if let y = Int32(exactly: sampler.y * 16), let x = Int32(exactly: sampler.x * 16) {
                body.appendBE(UInt32(1))
                body.appendBE(y)
                body.appendBE(x)
            } else {
                body.appendBE(UInt32(2))
                body.appendBE(Float(sampler.y).bitPattern)
                body.appendBE(Float(sampler.x).bitPattern)
            }
            body.appendBE(colorSpace)
            body.appendBE(UInt16(1)) // Point sample.
        }
        return body
    }

    static func readSlices(_ body: inout ByteReader) throws -> [Slice] {
        switch try body.u32() {
        case 6: return try readLegacySlices(&body)
        case 7, 8:
            return try PSDDescriptor.readVersioned(&body).objects("slices").compactMap { entry in
                guard entry.enumeration("origin") == "userGenerated", let bounds = entry.object("bounds"),
                      let left = edge(bounds, "Left"), let top = edge(bounds, "Top "),
                      let right = edge(bounds, "Rght"), let bottom = edge(bounds, "Btom") else { return nil }
                return slice(left, top, right, bottom, name: entry.text("Nm  ") ?? "")
            }
        default: throw IOError.corrupt("unsupported PSD slices version")
        }
    }

    private static func readLegacySlices(_ body: inout ByteReader) throws -> [Slice] {
        try body.skip(16) // Combined bounds.
        try skipUnicode(&body) // Group name.
        let count = try body.u32()
        guard count <= body.remaining / 69 else { throw IOError.corrupt("truncated PSD slices") }
        var slices: [Slice] = []
        for index in 0..<count {
            try body.skip(8) // Slice and group IDs.
            let origin = try body.u32()
            if origin == 1 { try body.skip(4) } // Associated layer ID.
            let wireName = try body.unicode()
            let name = wireName.last == "\0" ? String(wireName.dropLast()) : wireName
            try body.skip(4) // Type.
            let left = try body.i32(), top = try body.i32(), right = try body.i32(), bottom = try body.i32()
            for _ in 0..<4 { try skipUnicode(&body) } // URL, target, message and alt tag.
            try body.skip(1)
            try skipUnicode(&body) // Cell text.
            try body.skip(12) // Two alignments and background color.
            if origin == 2, let item = slice(left, top, right, bottom, name: name) { slices.append(item) }

            // Some v6 files include a versioned descriptor between records. A slice ID can also be 16,
            // so require a valid descriptor class and room for the remaining entries before advancing.
            if index + 1 < count {
                var extensionBody = body
                if let descriptor = try? PSDDescriptor.readVersioned(&extensionBody),
                   descriptor.type == "null" || descriptor.type == "slice",
                   count - index - 1 <= extensionBody.remaining / 69 {
                    body = extensionBody
                }
            }
        }
        return slices
    }

    private static func skipUnicode(_ body: inout ByteReader) throws {
        try body.skip(body.u32() * 2)
    }

    private static func edge(_ descriptor: PSDDescriptor, _ key: String) -> Int? {
        descriptor.scalar(key).flatMap { Int32(exactly: $0) }.map(Int.init)
    }

    private static func slice(_ left: Int, _ top: Int, _ right: Int, _ bottom: Int, name: String) -> Slice? {
        guard right > left, bottom > top else { return nil }
        return Slice(rect: IntRect(x: left, y: top, width: right - left, height: bottom - top),
                     name: name.isEmpty ? nil : name)
    }

    static func writeSlices(_ slices: [Slice], canvas: IntRect) throws -> Data {
        guard !slices.isEmpty else { return Data() }
        let valid: [(Slice, IntRect)] = try slices.compactMap { item in
            let rect = item.rect
            let (right, overflowX) = rect.x.addingReportingOverflow(rect.width)
            let (bottom, overflowY) = rect.y.addingReportingOverflow(rect.height)
            guard !overflowX, !overflowY else { throw IOError.writeFailed("invalid PSD slice bounds") }
            let left = max(canvas.minX, rect.minX), top = max(canvas.minY, rect.minY)
            let clippedRight = min(canvas.maxX, right), clippedBottom = min(canvas.maxY, bottom)
            guard clippedRight > left, clippedBottom > top else { return nil }
            return (item, IntRect(x: left, y: top, width: clippedRight - left, height: clippedBottom - top))
        }
        guard !valid.isEmpty else { return Data() }
        var body = Data()
        body.appendBE(UInt32(6))
        try PSDStructure.appendRect(valid.reduce(.zero) { $0.union($1.1) }, to: &body)
        body.appendUnicode("") // Default slice group.
        guard let count = UInt32(exactly: valid.count) else { throw IOError.writeFailed("too many PSD slices") }
        body.appendBE(count)
        for (index, (item, rect)) in valid.enumerated() {
            body.appendBE(UInt32(index + 1))
            body.appendBE(UInt32(0)) // Default group.
            body.appendBE(UInt32(2)) // User-created.
            body.appendUnicode(item.name ?? "")
            body.appendBE(UInt32(1)) // Image slice.
            for edge in [rect.minX, rect.minY, rect.maxX, rect.maxY] { body.appendBE(Int32(edge)) }
            body.append(Data(count: 33)) // Empty links, cell text, default alignments, transparent background.
        }
        return body
    }
}
