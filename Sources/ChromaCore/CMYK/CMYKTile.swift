import Darwin
import Foundation
import simd

/// Unsigned integer process and coverage planes. Ink codes increase with ink density.
public enum CMYKFormat: String, Codable, Sendable, CaseIterable {
    case cmyk8, cmyk16

    public var depth: BitDepth { self == .cmyk8 ? .eight : .sixteen }
    public var sampleBytes: Int { self == .cmyk8 ? 1 : 2 }
    public var maximum: UInt16 { self == .cmyk8 ? 255 : 65535 }
    public var inkRowBytes: Int { Tile.size * 4 * sampleBytes }
    public var alphaRowBytes: Int { Tile.size * sampleBytes }
    public var alphaOffset: Int { Tile.size * inkRowBytes }
    public var byteCount: Int { alphaOffset + Tile.size * alphaRowBytes }
}

/// Exact native codes, including hidden ink at zero opacity.
public struct CMYKSample: Codable, Equatable, Hashable, Sendable {
    public var ink: SIMD4<UInt16>
    public var alpha: UInt16

    public init(ink: SIMD4<UInt16>, alpha: UInt16) {
        self.ink = ink
        self.alpha = alpha
    }

    public static let clear = Self(ink: .zero, alpha: 0)

    public static func paper(_ format: CMYKFormat) -> Self {
        Self(ink: .zero, alpha: format.maximum)
    }

    public static func black(_ format: CMYKFormat) -> Self {
        Self(ink: SIMD4(0, 0, 0, format.maximum), alpha: format.maximum)
    }
}

/// Shared allocation retained by Metal linear texture views. CMYKTile owns all mutable access.
public final class CMYKTileStorage: @unchecked Sendable {
    public let format: CMYKFormat
    package let address: UnsafeMutableRawPointer

    fileprivate init(_ format: CMYKFormat, writtenBy write: (UnsafeMutableRawPointer) -> Void) {
        self.format = format
        var allocation: UnsafeMutableRawPointer?
        guard posix_memalign(&allocation, TileStorage.alignment, format.byteCount) == 0, let allocation else {
            fatalError("Could not allocate a CMYK tile")
        }
        address = allocation
        write(address)
    }

    fileprivate convenience init(_ format: CMYKFormat, copying source: CMYKTileStorage? = nil) {
        self.init(format) { address in
            if let source {
                memcpy(address, source.address, format.byteCount)
            } else {
                memset(address, 0, format.byteCount)
            }
        }
    }

    deinit { free(address) }

    public func withBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try body(UnsafeRawBufferPointer(start: address, count: format.byteCount))
    }
}

/// Tile-sized, disjoint planes in one copy-on-write allocation. Alpha never aliases process K.
public struct CMYKTile: Sendable {
    private static let clear8 = CMYKTileStorage(.cmyk8)
    private static let clear16 = CMYKTileStorage(.cmyk16)

    public private(set) var storage: CMYKTileStorage
    public private(set) var version: UInt64
    public var format: CMYKFormat { storage.format }

    public init(format: CMYKFormat) {
        storage = format == .cmyk8 ? Self.clear8 : Self.clear16
        version = Revision.next()
    }

    /// Materialize one constant pair of native planes for sharing across sparse fill tiles.
    package init(format: CMYKFormat, filledWith sample: CMYKSample) {
        self.init(format: format)
        guard sample != .clear else { return }
        editPlanes { inks, alphas in
            switch format {
            case .cmyk8:
                inks.bindMemory(to: SIMD4<UInt8>.self).update(repeating: SIMD4(clamping: sample.ink))
                alphas.bindMemory(to: UInt8.self).update(repeating: UInt8(clamping: sample.alpha))
            case .cmyk16:
                inks.bindMemory(to: SIMD4<UInt16>.self).update(repeating: sample.ink)
                alphas.bindMemory(to: UInt16.self).update(repeating: sample.alpha)
            }
        }
    }

    /// Borrow native planes for one edit. A GPU reader or history snapshot keeps the old pair alive.
    public mutating func editPlanes<R>(_ body: (UnsafeMutableRawBufferPointer, UnsafeMutableRawBufferPointer) throws -> R) rethrows -> R {
        if !isKnownUniquelyReferenced(&storage) {
            storage = CMYKTileStorage(format, copying: storage)
        }
        defer { version = Revision.next() }
        let ink = UnsafeMutableRawBufferPointer(start: storage.address, count: format.alphaOffset)
        let alpha = UnsafeMutableRawBufferPointer(start: storage.address + format.alphaOffset,
                                                  count: format.byteCount - format.alphaOffset)
        return try body(ink, alpha)
    }

    /// The same samples in other places. `copy` writes one plane at a time, given its bytes per pixel.
    func rearranged(by copy: (UnsafeRawPointer, UnsafeMutableRawPointer, Int) -> Void) -> CMYKTile {
        let clear = format == .cmyk8 ? Self.clear8 : Self.clear16
        guard storage !== clear else { return self }
        var result = self
        result.storage = CMYKTileStorage(format) { output in
            copy(storage.address, output, 4 * format.sampleBytes)
            copy(storage.address + format.alphaOffset, output + format.alphaOffset, format.sampleBytes)
        }
        result.version = Revision.next()
        return result
    }

    /// Hidden ink counts as a stored sample.
    package var hasSamples: Bool {
        let clear = format == .cmyk8 ? Self.clear8 : Self.clear16
        return storage !== clear && memcmp(storage.address, clear.address, format.byteCount) != 0
    }

    /// Tests the alpha plane alone; hidden ink does not contribute to placement bounds.
    package var hasCoverage: Bool {
        let clear = format == .cmyk8 ? Self.clear8 : Self.clear16
        let start = format.alphaOffset
        return storage !== clear
            && memcmp(storage.address + start, clear.address + start, format.byteCount - start) != 0
    }

    /// Tight tile-local bounds of covered pixels at the raster's native precision.
    package func opaqueBounds() -> IntRect? {
        guard hasCoverage else { return nil }
        let alpha = storage.address + format.alphaOffset
        return switch format {
        case .cmyk8: Self.coverageBounds(alpha.assumingMemoryBound(to: UInt8.self))
        case .cmyk16: Self.coverageBounds(alpha.assumingMemoryBound(to: UInt16.self))
        }
    }

    private static func coverageBounds<T: FixedWidthInteger>(_ alpha: UnsafePointer<T>) -> IntRect? {
        let side = Tile.size
        func rowHasCoverage(_ y: Int) -> Bool {
            let row = alpha + y * side
            return (0..<side).contains { row[$0] != 0 }
        }
        guard let top = (0..<side).first(where: rowHasCoverage),
              let bottom = (top..<side).last(where: rowHasCoverage) else { return nil }
        var left = side
        var right = -1
        for y in top...bottom {
            let row = alpha + y * side
            if let first = (0..<left).first(where: { row[$0] != 0 }) { left = first }
            if let last = ((right + 1)..<side).last(where: { row[$0] != 0 }) { right = last }
            if left == 0 && right == side - 1 { break }
        }
        return IntRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
    }

    /// Tight tile-local bounds including the recipes under zero coverage.
    func losslessBounds() -> IntRect? {
        guard hasSamples else { return nil }
        func find<T: FixedWidthInteger & UnsignedInteger & SIMDScalar>(_: T.Type) -> IntRect? {
            let inks = storage.address.assumingMemoryBound(to: SIMD4<T>.self)
            let alpha = (storage.address + format.alphaOffset).assumingMemoryBound(to: T.self)
            let side = Tile.size
            func present(_ i: Int) -> Bool { alpha[i] != 0 || inks[i] != .zero }
            guard let first = (0..<(side * side)).first(where: present),
                  let last = (first..<(side * side)).last(where: present) else { return nil }
            let top = first / side, bottom = last / side
            var left = first % side, right = last % side
            for y in top...bottom {
                if left == 0 && right == side - 1 { break }
                let row = y * side
                if let x = (0..<left).first(where: { present(row + $0) }) { left = x }
                if let x = ((right + 1)..<side).last(where: { present(row + $0) }) { right = x }
            }
            return IntRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        }
        return format == .cmyk16 ? find(UInt16.self) : find(UInt8.self)
    }

    public func sample(at index: Int) -> CMYKSample {
        precondition((0..<Tile.size * Tile.size).contains(index))
        let ink = storage.address
        let alpha = ink + format.alphaOffset
        switch format {
        case .cmyk8:
            return CMYKSample(ink: SIMD4(truncatingIfNeeded: ink.load(fromByteOffset: index * 4, as: SIMD4<UInt8>.self)),
                              alpha: UInt16(alpha.load(fromByteOffset: index, as: UInt8.self)))
        case .cmyk16:
            return CMYKSample(ink: ink.load(fromByteOffset: index * 8, as: SIMD4<UInt16>.self),
                              alpha: alpha.load(fromByteOffset: index * 2, as: UInt16.self))
        }
    }
}
