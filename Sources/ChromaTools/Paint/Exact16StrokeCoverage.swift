import ChromaCore
import Darwin
import Foundation

/// The serial rasterizer keeps a bounded set of active Float32 coverage tiles. An evicted
/// tile retains its exact accumulation in an anonymous file until the stroke finishes.
final class Exact16StrokeCoverage {
    private struct Resident {
        let tile: CoverageTile
        var access: Int
    }

    private let capacity: Int
    private let variable: Bool
    private var resident: [TileCoord: Resident] = [:]
    private var offsets: [TileCoord: UInt64] = [:]
    private var file: FileHandle?
    private var access = 0
    private let coverageBytes = Tile.size * Tile.size * MemoryLayout<Float>.stride
    private let mixedBytes: Int

    init(capacity: Int = 32, variable: Bool = false) {
        precondition(capacity > 0)
        self.capacity = capacity
        self.variable = variable
        mixedBytes = variable ? Tile.size * Tile.size * MemoryLayout<SIMD4<Float>>.stride : 0
    }

    func contains(_ coord: TileCoord) -> Bool { resident[coord] != nil || offsets[coord] != nil }

    func tile(at coord: TileCoord) throws -> CoverageTile {
        access += 1
        if var entry = resident[coord] {
            entry.access = access
            resident[coord] = entry
            return entry.tile
        }
        // Reuse the least recently visited allocation after writing it to its stable slot.
        let tile: CoverageTile
        if resident.count == capacity, let (key, entry) = resident.min(by: { $0.value.access < $1.value.access }) {
            let file = try spillFile()
            let offset = offsets[key] ?? UInt64(offsets.count) * UInt64(coverageBytes + mixedBytes)
            try file.seek(toOffset: offset)
            try entry.tile.values.withUnsafeBufferPointer { buffer in
                try file.write(contentsOf: Data(buffer: buffer))
            }
            if variable {
                try entry.tile.mixed.withUnsafeBufferPointer { buffer in
                    try file.write(contentsOf: Data(buffer: buffer))
                }
            }
            offsets[key] = offset
            resident[key] = nil
            tile = entry.tile
        } else {
            tile = CoverageTile(variable: variable)
        }
        if let offset = offsets[coord], let file {
            try file.seek(toOffset: offset)
            try read(coverageBytes, from: file, into: &tile.values)
            if variable {
                try read(mixedBytes, from: file, into: &tile.mixed)
            }
        } else {
            clear(&tile.values)
            if variable { clear(&tile.mixed) }
        }
        resident[coord] = Resident(tile: tile, access: access)
        return tile
    }

    private func read<T>(_ count: Int, from file: FileHandle, into values: inout [T]) throws {
        guard let data = try file.read(upToCount: count), data.count == count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
    }

    private func clear<T>(_ values: inout [T]) {
        values.withUnsafeMutableBytes { bytes in
            if let address = bytes.baseAddress { memset(address, 0, bytes.count) }
        }
    }

    private func spillFile() throws -> FileHandle {
        if let file { return file }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-retouch-XXXXXX").path
        var template = Array(path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard unlink(template) == 0 else {
            let failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            throw failure
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        file = handle
        return handle
    }
}
