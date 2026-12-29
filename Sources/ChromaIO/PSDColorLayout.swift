import ChromaCore
import Foundation
import PrismColorApple

/// The channel ordering and file encoding for a PSD color mode.
struct PSDColorLayout: Sendable {
    let fixedResolution: UInt32
    var resolution: Double { Double(fixedResolution) / 65536 }
    let mode: ColorMode
    let depth: Int
    let lab: LabConversion?
    let gray: GrayWorkingSpace?

    init(document: Document, options: ExportOptions) throws {
        let ppi = document.resolution.isFinite && document.resolution > 0 ? document.resolution : 72
        fixedResolution = UInt32(clamp((ppi * 65536).rounded(), 1, Double(UInt32.max)))
        mode = document.colorMode
        gray = document.colorProfile.graySpace
        depth = options.sixteenBit && mode.supportedDepths.contains(.sixteen) && document.bitDepth == .eight
            ? 16 : document.bitDepth.rawValue
        lab = try mode == .lab
            ? LabConversion(profile: document.colorProfile.apple, direction: .deviceToLab, options: options.labConversion.options())
            : nil
    }

    /// PSD RGB descriptors carry sRGB in Grayscale files, while their raster planes carry device codes.
    func descriptorColor(_ color: RGBA) -> RGBA {
        guard let gray else { return color }
        return gray.previewInChrome(gray.constrain(color))
    }

    var modeID: UInt16 {
        switch mode { case .bitmap: 0; case .grayscale: 1; case .rgb: 3; case .cmyk: 4; case .lab: 9 }
    }
    var colorCount: Int {
        switch mode { case .bitmap, .grayscale: 1; case .rgb, .lab: 3; case .cmyk: 4 }
    }
    var storesAlpha: Bool { mode != .bitmap }
    var layerChannels: [Int16] { [-1] + (0..<colorCount).map(Int16.init) }

    func rowBytes(_ width: Int) -> Int { PSDChannels.rowBytes(width: width, depth: depth) }

    func row(width: Int, component: Int, matte: Bool, opaque: Bool, into output: UnsafeMutableRawBufferPointer,
             pixel: (Int) -> SIMD4<Float>) {
        if mode == .bitmap { output.initializeMemory(as: UInt8.self, repeating: 0) }
        for x in 0..<width {
            let p = pixel(x)
            let alpha = opaque ? 1 : RasterIO.unit(p.w)
            let offset = x * (depth / 8)
            if component == colorCount {
                Self.store(alpha, depth: depth, into: output, offset: offset)
                continue
            }
            let straight = RGBA(premultiplied: p)
            let value: Float
            switch mode {
            case .bitmap:
                // PSD Bitmap uses a set bit for black. Transparency flattens over white.
                if p.x + 1 - alpha < 0.5 { output[x / 8] |= UInt8(0x80 >> (x % 8)) }
                continue
            case .grayscale:
                let code = gray?.constrain(straight).r ?? straight.r
                value = matte ? code * straight.a + 1 - alpha : code
            case .rgb:
                value = matte ? p[component] + 1 - alpha : straight.simd[component]
            case .lab:
                preconditionFailure("Lab export requires packed channel conversion")
            case .cmyk:
                preconditionFailure("CMYK export requires native channel storage")
            }
            Self.store(value, depth: depth, into: output, offset: offset)
        }
    }

    static func store(_ value: Float, depth: Int, into output: UnsafeMutableRawBufferPointer, offset: Int) {
        switch depth {
        case 8: output[offset] = UInt8((RasterIO.unit(value) * 255).rounded())
        case 16:
            let code = UInt16((RasterIO.unit(value) * 65535).rounded()).bigEndian
            output.storeBytes(of: code, toByteOffset: offset, as: UInt16.self)
        case 32: output.storeBytes(of: value.bitPattern.bigEndian, toByteOffset: offset, as: UInt32.self)
        default: preconditionFailure("Expected a byte-aligned PSD channel")
        }
    }

    /// Extracts one PSD channel from the band converted once by PrismColor.
    func labPlane(_ packed: Data, width: Int, component: Int, row: Int, into output: UnsafeMutableRawBufferPointer) {
        let bytes = depth / 8
        packed.withUnsafeBytes { input in
            let start = row * width * 4 * bytes + component * bytes
            for x in 0..<width {
                let src = start + x * 4 * bytes
                output[x * bytes] = input[src]
                if bytes == 2 { output[x * bytes + 1] = input[src + 1] }
            }
        }
    }
}
