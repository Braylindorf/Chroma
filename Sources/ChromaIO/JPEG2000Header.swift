import Foundation

/// Data that ImageIO does not reliably surface from JPEG 2000 headers.
struct JPEG2000Header {
    private let boxes: [ICCBoxes.Box]
    let depth: Int?

    init(_ data: Data) throws {
        if data.starts(with: [0xff, 0x4f]) {
            // A raw codestream starts with SOC and SIZ. The component descriptors
            // in SIZ carry each component's precision and sampling.
            boxes = []
            guard data.count >= 42, data[2] == 0xff, data[3] == 0x51 else {
                throw IOError.corrupt("incomplete JPEG 2000 size marker")
            }
            let count = RasterICC.number(data, 40, 2)
            let length = RasterICC.number(data, 4, 2)
            guard count > 0, length == 38 + 3 * count, length <= data.count - 4 else {
                throw IOError.corrupt("invalid JPEG 2000 component descriptors")
            }
            depth = (0..<count).map { Int(data[42 + 3 * $0] & 0x7f) + 1 }.max()
        } else {
            let header = try ICCBoxes.children(data, in: 0..<data.count).first { $0.type == "jp2h" }
            boxes = try header.map { try ICCBoxes.children(data, in: $0.body) } ?? []
            if let image = boxes.first(where: { $0.type == "ihdr" }), image.body.count >= 14 {
                let precision = data[image.body.lowerBound + 10]
                if precision != 0xff {
                    depth = Int(precision & 0x7f) + 1
                } else if let components = boxes.first(where: { $0.type == "bpcc" }) {
                    depth = data[components.body].map { Int($0 & 0x7f) + 1 }.max()
                } else {
                    depth = nil
                }
            } else {
                depth = nil
            }
        }
    }

    func profile(in data: Data) throws -> Data? {
        for box in boxes where box.type == "colr" && box.body.count > 3 {
            if [2, 3].contains(data[box.body.lowerBound]) {
                return try RasterICC.payload(data, box.body.lowerBound + 3..<box.body.upperBound)
            }
        }
        return nil
    }

    func resolution(in data: Data) throws -> Double? {
        guard let resolution = boxes.first(where: { $0.type == "res " }) else { return nil }
        let fields = try ICCBoxes.children(data, in: resolution.body)
        // Display resolution governs rendering. Capture resolution is a fallback.
        for name in ["resd", "resc"] {
            guard let field = fields.first(where: { $0.type == name }), field.body.count == 10 else { continue }
            let start = field.body.lowerBound
            for (offset, exponent) in [(4, 9), (0, 8)] {
                let numerator = RasterICC.number(data, start + offset, 2)
                let denominator = RasterICC.number(data, start + offset + 2, 2)
                if numerator > 0, denominator > 0 {
                    let power = Double(Int8(bitPattern: data[start + exponent]))
                    return Double(numerator) / Double(denominator) * pow(10, power) * 0.0254
                }
            }
        }
        return nil
    }
}
