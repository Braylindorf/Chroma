import Accelerate
import ChromaCore
import CoreGraphics
import Foundation

enum ImageTiles {
    /// Runs a worker per tile and publishes the result only after all tiles are filled.
    static func makeSurface(size: IntSize, format: ChromaCore.PixelFormat, keepHiddenColor: Bool = false,
                            fill: @Sendable (IntRect, UnsafeMutableRawBufferPointer) -> Void) -> TiledSurface {
        let bounds = IntRect(origin: .zero, size: size)
        let coordinates = TiledSurface.tileCoords(covering: bounds)
        let tiles = ParallelIO.collect(count: coordinates.count) { i -> Tile? in
            let rect = TiledSurface.tileRect(coordinates[i]).intersection(bounds)
            return withUnsafeTemporaryAllocation(byteCount: Tile.size * Tile.size * format.bytesPerPixel, alignment: 16) { raw in
                if rect.width != Tile.size || rect.height != Tile.size {
                    raw.initializeMemory(as: UInt8.self, repeating: 0)
                }
                fill(rect, raw)
                let tile = Tile(format: format, bytes: UnsafeRawBufferPointer(raw))
                if keepHiddenColor {
                    guard tile.hasZeroUniformColor else { return tile }
                    // Float32's uniform tag covers only the last two channels.
                    if format == .rgba32f, raw.load(as: UInt64.self) != 0 { return tile }
                    return nil
                }
                return tile.isFullyTransparent ? nil : tile
            }
        }
        var surface = TiledSurface(format: format)
        for (coord, tile) in zip(coordinates, tiles) {
            if let tile { surface.setTile(tile, at: coord) }
        }
        return surface
    }

    /// CoreGraphics performs color matching in the destination format. Only 8-bit premultiplied
    /// imports need a per-tile unpremultiply before their bytes are transferred to tile storage.
    static func decode(_ image: CGImage, orientation: Int = 1, format: ChromaCore.PixelFormat, colorSpace: CGColorSpace) throws -> TiledSurface {
        let width = image.width
        let height = image.height
        let bpp = format.bytesPerPixel
        let opaque = ![.premultipliedFirst, .premultipliedLast, .first, .last, .alphaOnly].contains(image.alphaInfo)
        let size = orientedSize(width: width, height: height, orientation: orientation)
        if image.colorSpace == colorSpace, image.decode == nil,
           let direct = try decodedSamples(image, size: size, orientation: orientation, format: format) {
            return direct
        }

        try RasterIO.checkStorage(size, bytesPerPixel: bpp)
        let count = try FileIO.rasterByteCount(width: width, height: height, stride: bpp)
        let bitmapInfo: UInt32 = switch format {
        case .rgba8:
            (opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        case .rgba16u: throw IOError.unsupportedFormat("exact 16-bit storage through the flat image decoder")
        case .rgba16f: PixelBuffer.cgBitmapInfo.rawValue
        case .rgba32f:
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        }
        var pixels = Data(count: count)
        let rendered = pixels.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height,
                                          bitsPerComponent: format.bitDepth.rawValue, bytesPerRow: width * bpp,
                                          space: colorSpace, bitmapInfo: bitmapInfo) else { return false }
            context.interpolationQuality = .none
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { throw IOError.corrupt("could not convert the image into the working color space") }
        return tile(pixels, stride: width * bpp, width: width, height: height, size: size, orientation: orientation,
                    format: format, opaque: opaque, premultiplied: !opaque)
    }

    /// Copies the color codes from ImageIO's provider. Drawing into an 8-bit context would
    /// round low-alpha channels before they can be unassociated.
    static func decodedSamples(_ image: CGImage, size: IntSize, orientation: Int, format: ChromaCore.PixelFormat,
                               preserveClipboardPrecision: Bool = false,
                               planarAlpha: Planar16TIFF.Alpha? = nil,
                               associatedProviderSamples: Bool = false) throws -> TiledSurface? {
        if format == .rgba32f && image.bitmapInfo.contains(.floatComponents) {
            try RasterIO.checkFloatImport(size)
        } else {
            try RasterIO.checkStorage(size, bytesPerPixel: format.bytesPerPixel)
        }
        let colorCount: Int
        switch image.colorSpace?.model {
        case .rgb: colorCount = 3
        case .monochrome: colorCount = 1
        default: return nil
        }
        let bits = image.bitsPerComponent
        guard bits > 0 else { return nil }
        let fields = image.bitsPerPixel / bits
        let stride = image.bytesPerRow
        let little32 = image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder32Little
        let first = [.first, .noneSkipFirst, .premultipliedFirst].contains(image.alphaInfo)
        let associated = associatedProviderSamples || (planarAlpha?.associated
            ?? [.premultipliedFirst, .premultipliedLast].contains(image.alphaInfo))
        let alpha = first ? 0 : colorCount
        let opaque = planarAlpha == nil && [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        if colorCount == 1, opaque, format == .rgba8, (bits == 1 && preserveClipboardPrecision) || bits == 2 || bits == 4 {
            guard stride >= (image.width * bits + 7) / 8, let data = image.dataProvider?.data as Data?,
                  data.count / stride >= image.height else { return nil }
            let width = image.width, height = image.height
            let maximum = (1 << bits) - 1
            return makeSurface(size: size, format: format) { rect, output in
                for y in 0..<rect.height {
                    for x in 0..<rect.width {
                        let (sx, sy) = sourcePoint(x: rect.x + x, y: rect.y + y, width: width,
                                                   height: height, orientation: orientation)
                        let position = sx * bits
                        let packed = data[sy * stride + position / 8]
                        let code = Int(packed >> (8 - bits - position % 8)) & maximum
                        let value = UInt8(code * 255 / maximum)
                        let offset = (y * Tile.size + x) * 4
                        output[offset] = value
                        output[offset + 1] = value
                        output[offset + 2] = value
                        output[offset + 3] = 255
                    }
                }
            }
        }
        let floatComponents = image.bitmapInfo.contains(.floatComponents)
        let nativeWords = format == .rgba16u && (bits == 8 || bits == 16)
        let native = nativeWords || (bits == 8 && format == .rgba8) || (bits == 16 && format == .rgba16f)
            || (bits == 32 && format == .rgba32f && image.bitmapInfo.contains(.floatComponents))
        let clipboard = preserveClipboardPrecision && ((bits == 16 && format == .rgba16u)
            || ((bits == 8 || bits == 16) && format == .rgba32f))
        guard image.bitsPerPixel == bits * fields, fields == colorCount + 1 || (fields == colorCount && (opaque || planarAlpha != nil)), stride > 0,
              stride >= image.width * image.bitsPerPixel / 8,
              native || clipboard,
              let bytes = image.dataProvider?.data, CFDataGetLength(bytes) / stride >= image.height else { return nil }
        let data = bytes as Data
        if bits == 8, format == .rgba8, fields == 4, !first, !little32 {
            return tile(data, stride: stride, width: image.width, height: image.height, size: size,
                        orientation: orientation, format: format, opaque: opaque, premultiplied: associated,
                        keepHiddenColor: !opaque && !associated)
        }

        let firstColor = first ? 1 : 0
        let little16 = image.bitmapInfo.intersection(.byteOrderMask) != .byteOrder16Big
        let width = image.width, height = image.height
        let sampleBytes = bits / 8
        return makeSurface(size: size, format: format, keepHiddenColor: associatedProviderSamples || (!opaque && !associated && !format.isPremultiplied)) { rect, output in
            data.withUnsafeBytes { source in
                guard let input = source.baseAddress, let target = output.baseAddress else { return }
                if bits == 8, format == .rgba8, colorCount == 3, fields == 3, !(2...8).contains(orientation) {
                    let start = UnsafeMutableRawPointer(mutating: input + rect.y * stride + rect.x * 3)
                    var src = vImage_Buffer(data: start, height: UInt(rect.height), width: UInt(rect.width), rowBytes: stride)
                    var dst = vImage_Buffer(data: target, height: UInt(rect.height), width: UInt(rect.width), rowBytes: Tile.size * 4)
                    vImageConvert_RGB888toRGBA8888(&src, nil, 255, &dst, false, vImage_Flags(kvImageDoNotTile))
                    return
                }
                for y in 0..<rect.height {
                    for x in 0..<rect.width {
                        let (sx, sy) = sourcePoint(x: rect.x + x, y: rect.y + y, width: width,
                                                   height: height, orientation: orientation)
                        let src = input + sy * stride + sx * fields * sampleBytes
                        let index = y * Tile.size + x
                        if format == .rgba8 {
                            let pixel = src.assumingMemoryBound(to: UInt8.self)
                            let dst = target.assumingMemoryBound(to: UInt8.self) + index * 4
                            @inline(__always) func code(_ component: Int) -> UInt8 {
                                pixel[little32 && fields == 4 ? 3 - component : component]
                            }
                            let a = opaque ? 255 : code(alpha)
                            for c in 0..<3 {
                                let color = code(firstColor + (colorCount == 1 ? 0 : c))
                                dst[c] = associated && a > 0 ? UInt8(clamping: (Int(color) * 255 + Int(a) / 2) / Int(a)) : color
                            }
                            dst[3] = a
                        } else if format == .rgba16u, !floatComponents {
                            @inline(__always) func word(_ component: Int) -> UInt16 {
                                if bits == 8 {
                                    let offset = little32 && fields == 4 ? 3 - component : component
                                    return UInt16(src.load(fromByteOffset: offset, as: UInt8.self)) * 257
                                }
                                let value = src.loadUnaligned(fromByteOffset: component * 2, as: UInt16.self)
                                return little16 ? UInt16(littleEndian: value) : UInt16(bigEndian: value)
                            }
                            let a = planarAlpha?.words[sy * width + sx] ?? (opaque ? UInt16.max : word(alpha))
                            @inline(__always) func straight(_ component: Int) -> UInt16 {
                                let code = word(component)
                                guard associated else { return code }
                                guard a != 0 else { return 0 }
                                return UInt16(clamping: (Int(code) * 65535 + Int(a) / 2) / Int(a))
                            }
                            let r = straight(firstColor)
                            let g = colorCount == 1 ? r : straight(firstColor + 1)
                            let b = colorCount == 1 ? r : straight(firstColor + 2)
                            target.storeBytes(of: SIMD4(r, g, b, a), toByteOffset: index * 8, as: SIMD4<UInt16>.self)
                        } else {
                            @inline(__always) func sample(_ component: Int) -> Float {
                                if bits == 8 {
                                    let offset = little32 && fields == 4 ? 3 - component : component
                                    return Float(src.load(fromByteOffset: offset, as: UInt8.self)) / 255
                                }
                                if bits == 16 {
                                    let offset = component * 2
                                    let raw = src.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
                                    if floatComponents {
                                        return Float(Float16(bitPattern: little16 ? UInt16(littleEndian: raw) : UInt16(bigEndian: raw)))
                                    }
                                    return Float(little16 ? UInt16(littleEndian: raw) : UInt16(bigEndian: raw)) / 65535
                                }
                                let raw = src.loadUnaligned(fromByteOffset: component * 4, as: UInt32.self)
                                return Float(bitPattern: little32 ? UInt32(littleEndian: raw) : UInt32(bigEndian: raw))
                            }
                            let a = opaque ? 1 : sample(alpha)
                            let rgb = SIMD3(sample(firstColor), sample(firstColor + (colorCount == 1 ? 0 : 1)),
                                            sample(firstColor + colorCount - 1))
                            let color = associated ? rgb : rgb * a
                            PixelConversion.write(SIMD4(color.x, color.y, color.z, a), to: target, at: index, format: format)
                        }
                    }
                }
            }
        }
    }

    @inline(__always)
    static func sourcePoint(x: Int, y: Int, width: Int, height: Int, orientation: Int) -> (Int, Int) {
        switch orientation {
        case 2: (width - 1 - x, y)
        case 3: (width - 1 - x, height - 1 - y)
        case 4: (x, height - 1 - y)
        case 5: (y, x)
        case 6: (y, height - 1 - x)
        case 7: (width - 1 - y, height - 1 - x)
        case 8: (width - 1 - y, x)
        default: (x, y)
        }
    }

    static func orientedSize(width: Int, height: Int, orientation: Int) -> IntSize {
        (5...8).contains(orientation) ? IntSize(width: height, height: width) : IntSize(width: width, height: height)
    }

    private static func tile(_ pixels: Data, stride: Int, width: Int, height: Int, size: IntSize,
                             orientation: Int, format: ChromaCore.PixelFormat, opaque: Bool, premultiplied: Bool,
                             keepHiddenColor: Bool = false) -> TiledSurface {
        let bpp = format.bytesPerPixel
        let rowBytes = Tile.size * bpp
        return makeSurface(size: size, format: format, keepHiddenColor: keepHiddenColor) { rect, raw in
            let dst = raw.baseAddress!
            pixels.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                let src = source.baseAddress!
                for y in 0..<rect.height {
                    let row = dst + y * rowBytes
                    let dy = rect.y + y
                    if !(2...8).contains(orientation) {
                        memcpy(row, src + dy * stride + rect.x * bpp, rect.width * bpp)
                    } else {
                        // Map destination coordinates back to the encoded image.
                        for x in 0..<rect.width {
                            let dx = rect.x + x
                            let (sx, sy) = sourcePoint(x: dx, y: dy, width: width, height: height,
                                                       orientation: orientation)
                            memcpy(row + x * bpp, src + sy * stride + sx * bpp, bpp)
                        }
                    }
                    if format == .rgba8, opaque {
                        let bytes = row.assumingMemoryBound(to: UInt8.self)
                        for x in 0..<rect.width { bytes[x * 4 + 3] = 255 }
                    }
                }
            }
            if format == .rgba8, premultiplied {
                var buffer = vImage_Buffer(data: dst, height: UInt(rect.height), width: UInt(rect.width), rowBytes: rowBytes)
                var output = buffer
                vImageUnpremultiplyData_RGBA8888(&buffer, &output, vImage_Flags(kvImageDoNotTile))
            }
        }
    }
}

extension Tile {
    /// RGBA8 uniform keys include a format bit above the four sample bytes.
    /// For Float32 this checks only the two components held in the key.
    var hasZeroUniformColor: Bool {
        guard let bits = uniformPixelBits else { return false }
        return format == .rgba8 ? UInt32(truncatingIfNeeded: bits) == 0 : bits == 0
    }
}
