import Accelerate
import ChromaCore

/// Select and Mask's edge detection and global refinements.
public struct SelectionRefinement: Sendable, Equatable, Hashable {
    /// Smooths a jagged outline: the radius, in document pixels, of the majority filter.
    public var smooth: Double
    /// Gaussian feather radius in document pixels.
    public var feather: Double
    /// 0…1. Steepens soft edges around 50% coverage; 1 makes them hard.
    public var contrast: Double
    /// −1…1. Moves soft edges inward (negative) or outward (positive) by remapping coverage.
    public var shiftEdge: Double

    /// Distance from the selection edge to search for image detail, in document pixels. Zero turns it off.
    public var radius: Double
    /// Narrows the detection band locally along hard edges.
    public var smartRadius: Bool

    public init(smooth: Double = 0, feather: Double = 0, contrast: Double = 0, shiftEdge: Double = 0,
                radius: Double = 0, smartRadius: Bool = false) {
        self.smooth = smooth
        self.feather = feather
        self.contrast = contrast
        self.shiftEdge = shiftEdge
        self.radius = radius
        self.smartRadius = smartRadius
    }

    public var isIdentity: Bool { edgeRadius == 0 && globalsAreIdentity }
    fileprivate var globalsAreIdentity: Bool { smoothRadius == 0 && !(feather > 0) && !(contrast > 0) && shiftEdge == 0 }
    var edgeRadius: Int { radius.isFinite ? Int(clamp(radius, 0, 250).rounded(.up)) : 0 }

    /// The same refinement for a mask scaled by `factor` (a preview of a smaller copy).
    public func scaled(by factor: Double) -> SelectionRefinement {
        var r = self
        r.smooth = smooth * factor
        r.feather = feather * factor
        r.radius = clamp(radius, 0, 250) * factor
        return r
    }

    var smoothRadius: Int { smooth.isFinite ? max(0, Int(smooth.rounded())) : 0 }
}

extension SelectionOps {
    /// Applies Select and Mask's global refinements. Fully unselected pixels stay unselected and fully
    /// selected pixels stay selected unless Smooth or Feather moves the edge over them.
    public static func refine(_ s: Selection, _ r: SelectionRefinement) -> Selection {
        guard !s.isEmpty, !r.globalsAreIdentity else { return s }
        var out = s
        if r.smoothRadius > 0 { out = smooth(out, radius: r.smoothRadius) }
        if r.feather.isFinite, r.feather > 0 { out = feather(out, radius: r.feather) }
        let table = edgeCurve(contrast: r.contrast, shiftEdge: r.shiftEdge)
        if let bounds = out.bounds, table.enumerated().contains(where: { Int($1) != $0 }) {
            out.modifyMask(in: bounds, grows: false) { mask in
                let width = mask.width
                table.withUnsafeBufferPointer { lut in
                    mask.data.withUnsafeMutableBufferPointer { px in
                        for y in bounds.minY..<bounds.maxY {
                            let row = y * width
                            for x in (row + bounds.minX)..<(row + bounds.maxX) { px[x] = lut[Int(px[x])] }
                        }
                    }
                }
            }
        }
        return out.isEmpty ? Selection(size: s.size) : out
    }

    /// The coverage curve for Shift Edge then Contrast. It keeps 0 at 0 and 255 at 255.
    public static func edgeCurve(contrast: Double, shiftEdge: Double) -> [UInt8] {
        let shift = shiftEdge.isFinite ? clamp(shiftEdge, -1, 1) : 0
        let c = contrast.isFinite ? clamp(contrast, 0, 1) : 0
        // Shift Edge moves the coverage that maps to 50% from 0.5 toward 0 (outward) or 1 (inward).
        let pivot = clamp(0.5 * (1 - shift), 1.0 / 255, 254.0 / 255)
        return (0...255).map { i in
            let v = Double(i) / 255
            var u = v < pivot ? 0.5 * v / pivot : 0.5 + 0.5 * (v - pivot) / (1 - pivot)
            if c >= 1 {
                u = i == 0 ? 0 : (u >= 0.5 ? 1 : 0)
            } else if c > 0 {
                u = (u - 0.5) / (1 - c) + 0.5
            }
            return i == 0 ? 0 : (i == 255 ? 255 : coverageByte(Float(u)))
        }
    }

    /// A copy of the selection's mask no larger than `maxSide` on its longer side (area-averaged), and the
    /// scale from document pixels to it.
    public static func downsampledMask(_ s: Selection, maxSide: Int) -> (mask: GrayBuffer, scale: Double) {
        let size = s.size
        let longest = max(size.width, size.height)
        guard maxSide > 0, longest > maxSide else { return (s.mask, 1) }
        let scale = Double(maxSide) / Double(longest)
        let target = IntSize(width: max(1, Int((Double(size.width) * scale).rounded())),
                             height: max(1, Int((Double(size.height) * scale).rounded())))
        var output = GrayBuffer(size: target)
        let result = s.mask.data.withUnsafeBytes { src in
            output.data.withUnsafeMutableBytes { dst in
                var a = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress),
                                      height: vImagePixelCount(size.height), width: vImagePixelCount(size.width),
                                      rowBytes: size.width)
                var b = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(target.height),
                                      width: vImagePixelCount(target.width), rowBytes: target.width)
                return vImageScale_Planar8(&a, &b, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        return result == kvImageNoError ? (output, scale) : (s.mask, 1)
    }

    /// The selection on a grid of `factor` × `factor` blocks that starts at the canvas origin, each holding its average.
    public static func reduced(_ s: Selection, by factor: Int) -> Selection {
        guard factor > 1 else { return s }
        let width = s.size.width, height = s.size.height
        var output = GrayBuffer(width: (width + factor - 1) / factor, height: (height + factor - 1) / factor)
        let columns = output.width
        var sums = [UInt32](repeating: 0, count: columns)
        s.mask.data.withUnsafeBufferPointer { source in
            for row in 0..<output.height {
                for i in sums.indices { sums[i] = 0 }
                let rows = row * factor..<min(row * factor + factor, height)
                for y in rows {
                    for x in 0..<width { sums[x / factor] += UInt32(source[y * width + x]) }
                }
                for x in 0..<columns {
                    let count = UInt32(rows.count * (min(x * factor + factor, width) - x * factor))
                    output.data[row * columns + x] = UInt8((sums[x] + count / 2) / count)
                }
            }
        }
        return Selection(mask: output)
    }
}
