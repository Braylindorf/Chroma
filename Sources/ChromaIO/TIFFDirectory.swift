import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Layout of an image file directory in a classic TIFF or BigTIFF.
struct TIFFDirectory {
    let little: Bool
    let width: Int
    let offset: Int
    let nextOffset: Int
    let fields: StrideTo<Int>
    private let entryCount: Int

    init(_ data: Data, at selectedOffset: Int? = nil) throws {
        guard data.count >= 8 else { throw IOError.corrupt("incomplete TIFF header") }
        let little = data.starts(with: [0x49, 0x49])
        guard little || data.starts(with: [0x4d, 0x4d]) else { throw IOError.corrupt("invalid TIFF byte order") }
        func value(_ start: Int, _ count: Int) -> Int { RasterICC.number(data, start, count, little: little) }
        let width: Int
        let countWidth: Int
        let firstOffset: Int
        switch value(2, 2) {
        case 42: width = 4; countWidth = 2; firstOffset = value(4, 4)
        case 43:
            guard data.count >= 16, value(4, 2) == 8, value(6, 2) == 0 else {
                throw IOError.corrupt("invalid BigTIFF header")
            }
            width = 8; countWidth = 8; firstOffset = value(8, 8)
        default: throw IOError.unsupportedFormat("this TIFF directory version")
        }
        let directory = selectedOffset ?? firstOffset
        guard directory >= (width == 4 ? 8 : 16), directory <= data.count - countWidth else {
            throw IOError.corrupt("invalid TIFF directory")
        }
        let count = value(directory, countWidth)
        let entryWidth = 4 + 2 * width
        guard count >= 0, count <= 65_536,
              directory + countWidth + count * entryWidth <= data.count - width else {
            throw IOError.corrupt("incomplete TIFF directory")
        }
        self.offset = directory
        self.entryCount = count
        self.little = little
        self.width = width
        let start = directory + countWidth
        nextOffset = start + count * entryWidth
        self.fields = stride(from: start, to: nextOffset, by: entryWidth)
    }

    func short(_ tag: Int, in data: Data) -> Int? {
        func value(_ start: Int, _ count: Int) -> Int { RasterICC.number(data, start, count, little: little) }
        guard let field = fields.first(where: { value($0, 2) == tag }),
              value(field + 2, 2) == 3, value(field + 4, width) == 1 else { return nil }
        return value(field + 4 + width, 2)
    }

    /// Estimate the first page's layer precision without decoding it. Floating samples expand to
    /// Float32. Budget the same worst case for missing, malformed or mixed channel descriptions.
    func layerDepth(in data: Data) -> Int {
        let samples: Int
        if let count = short(277, in: data) {
            samples = count
        } else if let photo = short(262, in: data), photo == 0 || photo == 1 {
            samples = 1
        } else {
            return 32
        }
        guard (1...64).contains(samples) else { return 32 }
        func value(_ start: Int, _ count: Int) -> Int { RasterICC.number(data, start, count, little: little) }
        func uniformShort(_ tag: Int, default fallback: Int? = nil) -> Int? {
            guard let field = fields.first(where: { value($0, 2) == tag }) else { return fallback }
            guard value(field + 2, 2) == 3, value(field + 4, width) == samples else { return nil }
            let inline = field + 4 + width
            let start = samples * 2 <= width ? inline : value(inline, width)
            guard start >= width * 2, start <= data.count - samples * 2 else { return nil }
            let first = value(start, 2)
            for i in 1..<samples where value(start + i * 2, 2) != first { return nil }
            return first
        }
        guard let bits = uniformShort(258), (1...16).contains(bits),
              uniformShort(339, default: 1) == 1 else { return 32 }
        return bits
    }

    func scalar(_ tag: Int, in data: Data) throws -> Int? {
        func value(_ start: Int, _ count: Int) -> Int { RasterICC.number(data, start, count, little: little) }
        guard let field = fields.first(where: { value($0, 2) == tag }) else { return nil }
        let bytes: Int
        switch value(field + 2, 2) {
        case 3: bytes = 2
        case 4: bytes = 4
        case 16 where width == 8: bytes = 8
        default: throw IOError.corrupt("invalid TIFF field type \(tag)")
        }
        guard value(field + 4, width) == 1 else { throw IOError.corrupt("invalid TIFF field \(tag)") }
        return value(field + 4 + width, bytes)
    }

    func next(in data: Data) -> Int { RasterICC.number(data, nextOffset, width, little: little) }

    /// Only the main IFD chain contains pages. SubIFDs are alternate representations.
    /// Nil for camera raw files, which have the same structure but whose directories are previews and sensor data.
    static func pages(in data: Data, type: CFString?) throws -> [Self]? {
        guard type == UTType.tiff.identifier as CFString else { return nil }
        let first = try Self(data)
        let dngVersion = 50706
        guard !first.fields.contains(where: { RasterICC.number(data, $0, 2, little: first.little) == dngVersion }) else { return nil }
        let subdirectories = try first.subdirectories(in: data)
        if subdirectories.isEmpty, first.next(in: data) == 0, try first.isPage(in: data) { return [first] }
        var directory = first
        var seen: Set<Int> = []
        var remainingFields = 262_144
        var pending = subdirectories
        var pages: [Self] = []

        func visit(_ directory: Self) throws {
            guard seen.insert(directory.offset).inserted else { throw IOError.corrupt("cyclic TIFF directories") }
            remainingFields -= directory.entryCount
            guard seen.count <= RasterPages.maximumCount, remainingFields >= 0 else {
                throw IOError.corrupt("too many TIFF directories or fields")
            }
        }

        while true {
            try visit(directory)
            if try directory.isPage(in: data) { pages.append(directory) }
            if directory.offset != first.offset { pending += try directory.subdirectories(in: data) }
            guard pending.count <= RasterPages.maximumCount else { throw IOError.corrupt("too many TIFF subdirectories") }
            let next = directory.next(in: data)
            if next == 0 { break }
            directory = try Self(data, at: next)
        }
        enum Step { case enter(Int), leave(Int) }
        let main = seen
        var active: Set<Int> = []
        var steps = pending.map(Step.enter)
        while let step = steps.popLast() {
            switch step {
            case .leave(let offset):
                active.remove(offset)
            case .enter(let offset):
                guard !main.contains(offset), !active.contains(offset) else { throw IOError.corrupt("cyclic TIFF directories") }
                if seen.contains(offset) { continue }
                directory = try Self(data, at: offset)
                try visit(directory)
                active.insert(offset)
                steps.append(.leave(offset))
                steps += try directory.subdirectories(in: data).map(Step.enter)
                let next = directory.next(in: data)
                if next != 0 { steps.append(.enter(next)) }
                guard steps.count <= RasterPages.maximumCount * 2 else { throw IOError.corrupt("too many TIFF subdirectories") }
            }
        }
        return pages
    }

    private func subdirectories(in data: Data) throws -> [Int] {
        func value(_ start: Int, _ count: Int) -> Int { RasterICC.number(data, start, count, little: little) }
        guard let field = fields.first(where: { value($0, 2) == 330 }) else { return [] }
        let count = value(field + 4, width)
        let bytes: Int
        switch value(field + 2, 2) {
        case 4, 13: bytes = 4
        case 16 where width == 8, 18 where width == 8: bytes = 8
        default: throw IOError.corrupt("invalid TIFF subdirectory field")
        }
        guard (0...RasterPages.maximumCount).contains(count) else { throw IOError.corrupt("too many TIFF subdirectories") }
        let inline = field + 4 + width
        let start = count * bytes <= width ? inline : value(inline, width)
        guard start >= 0, start <= data.count - count * bytes else { throw IOError.corrupt("incomplete TIFF subdirectory field") }
        return (0..<count).map { value(start + $0 * bytes, bytes) }.filter { $0 != 0 }
    }

    private func isPage(in data: Data) throws -> Bool {
        let flags = try scalar(254, in: data) ?? 0
        return try flags & 5 == 0 && scalar(255, in: data) != 2 && scalar(262, in: data) != 4
    }

    func bytes(_ value: Int, count: Int) -> [UInt8] {
        (0..<count).map { i in UInt8(truncatingIfNeeded: value >> (8 * (little ? i : count - 1 - i))) }
    }

    /// Presents just this IFD to ImageIO. The strip/tile offsets still point into the original
    /// file. Overlaying the header and next pointer avoids copying or decoding other pages.
    func source(in data: Data, edits: [Int: [UInt8]] = [:], options: CFDictionary? = nil) -> CGImageSource? {
        var patches = edits
        patches[width == 4 ? 4 : 8] = bytes(offset, count: width)
        patches[nextOffset] = bytes(0, count: width)
        let storage = Unmanaged.passRetained(TIFFPageBytes(data: data, patches: patches))
        var callbacks = CGDataProviderDirectCallbacks(version: 0, getBytePointer: nil, releaseBytePointer: nil,
            getBytesAtPosition: { info, buffer, position, count in
                guard let info else { return 0 }
                return Unmanaged<TIFFPageBytes>.fromOpaque(info).takeUnretainedValue()
                    .copy(to: buffer, position: Int(position), count: count)
            }, releaseInfo: { info in
                if let info { Unmanaged<TIFFPageBytes>.fromOpaque(info).release() }
            })
        guard let provider = CGDataProvider(directInfo: storage.toOpaque(), size: off_t(data.count), callbacks: &callbacks) else {
            storage.release()
            return nil
        }
        return CGImageSourceCreateWithDataProvider(provider, options)
    }
}

private final class TIFFPageBytes {
    let data: Data
    let patches: [Int: [UInt8]]

    init(data: Data, patches: [Int: [UInt8]]) {
        self.data = data
        self.patches = patches
    }

    func copy(to buffer: UnsafeMutableRawPointer, position: Int, count: Int) -> Int {
        guard position >= 0, position < data.count else { return 0 }
        let length = min(count, data.count - position)
        let output = UnsafeMutableRawBufferPointer(start: buffer, count: length)
        data.copyBytes(to: output, from: position..<position + length)
        for (offset, bytes) in patches {
            let start = max(offset, position), end = min(offset + bytes.count, position + length)
            if start < end {
                for index in start..<end { output[index - position] = bytes[index - offset] }
            }
        }
        return length
    }
}
