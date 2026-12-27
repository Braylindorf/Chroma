import ChromaCore
import Foundation

/// PSD stores the merged image in plane order. Spool compressed rows while the GPU
/// provides bands, then copy the planes behind one row-size table.
final class PSDMergedChannels {
    private let directory: URL
    private let large: Bool
    private let rle: Bool
    private var planes: [FileHandle] = []
    private var tables: [Data]
    private var planeSizes: [Int]
    private var zipPlanes: [FileHandle] = []
    private var zipWriters: [PSDZIP.Writer] = []
    private let colorCount: Int
    private(set) var hasAlpha = false

    convenience init(_ source: any CompositeBandSource, layout: PSDColorLayout, large: Bool, matte: Bool) throws {
        let width = source.size.width
        try self.init(width: width, layout: layout, large: large)
        let channels = planes.count
        var y = 0
        while y < source.size.height {
            try source.withBand(containing: y) { band in
                let opaque = band.isOpaque(width: width)
                hasAlpha = hasAlpha || (layout.storesAlpha && !opaque)
                let pixels = BorrowedRows(band: band)
                let lab = try layout.lab.map { transform in
                    try LabFileSamples.encode(width: width, rows: band.rows, depth: layout.depth, encoding: .psd,
                                              transform: transform) { x, y in RGBA(premultiplied: band.pixel(x: x, y: y)) }
                }
                try append(rows: band.rows.count, width: width, layout: layout, channels: channels) { component, row, output in
                    let y = pixels.band.rows.lowerBound + row
                    if let lab {
                        layout.labPlane(lab, width: width, component: component, row: row, into: output)
                    } else if pixels.band.format == .rgba16f, layout.mode == .rgb, layout.depth < 32 {
                        PSDPixelRows.halfRow(pixels.band.row(y), width: width, component: component, depth: layout.depth,
                                             matte: matte, opaque: opaque, into: output.bindMemory(to: UInt8.self).baseAddress!)
                    } else {
                        layout.row(width: width, component: component, matte: matte, opaque: opaque, into: output) {
                            pixels.band.pixel(x: $0, y: y)
                        }
                    }
                }
                // Only color planes are certain until we see the first transparent pixel.
                // Stop spooling once even those known bytes exceed the ceiling.
                try PSDSizeLimit.check(UInt64(mergedSize), large: large)
                y = band.rows.upperBound
            }
        }
    }

    convenience init(labLayer bounds: IntRect, layout: PSDColorLayout, large: Bool, startingAt offset: UInt64,
                     pixel: (Int, Int) -> RGBA) throws {
        guard let transform = layout.lab else { throw IOError.writeFailed("missing Lab channel conversion") }
        let width = bounds.width
        try self.init(width: width, layout: layout, large: large)
        if layout.depth >= 16 {
            for i in planes.indices {
                zipPlanes.append(try openPlane("zip-\(i)"))
                zipWriters.append(PSDZIP.Writer())
            }
        }
        let rowsPerBand = max(1, min(64, (256 * 1024) / layout.rowBytes(width)))
        for start in stride(from: bounds.minY, to: bounds.maxY, by: rowsPerBand) {
            try Task.checkCancellation()
            let rows = start..<min(start + rowsPerBand, bounds.maxY)
            let lab = try LabFileSamples.encode(width: width, rows: rows, depth: layout.depth, encoding: .psd,
                                               transform: transform) { x, y in pixel(bounds.minX + x, y) }
            let fill: PSDChannelWriter.FillRow = { component, row, output in
                layout.labPlane(lab, width: width, component: component, row: row, into: output)
            }
            try append(rows: rows.count, width: width, layout: layout, channels: planes.count, fill: fill)
            if !zipPlanes.isEmpty {
                try PSDChannelWriter.zipBlocks(rows: rows.count, rowBytes: layout.rowBytes(width),
                                               depth: layout.depth, count: planes.count, measureRLE: false,
                                               fillRow: fill) { plane, block, _ in
                    try zipWriters[plane].append(block, to: zipPlanes[plane])
                }
            }
            // A Lab layer spools all channels together. Either encoding can win per plane.
            if !large {
                let bytes = planes.indices.reduce(0) { total, plane in
                    let legacy = 2 + tables[plane].count + planeSizes[plane]
                    if zipPlanes.isEmpty { return total + legacy }
                    return total + min(legacy, PSDZIP.Writer.overhead + zipWriters[plane].payloadCount)
                }
                try PSDSizeLimit.check(offset + UInt64(bytes), large: large)
            }
        }
    }

    private func openPlane(_ name: String) throws -> FileHandle {
        let url = directory.appendingPathComponent(name)
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw IOError.writeFailed("could not create a temporary PSD channel")
        }
        return try FileHandle(forUpdating: url)
    }

    private init(width: Int, layout: PSDColorLayout, large: Bool) throws {
        self.large = large
        colorCount = layout.colorCount
        let channels = colorCount + (layout.storesAlpha ? 1 : 0)
        planeSizes = Array(repeating: 0, count: channels)
        tables = [Data](repeating: Data(), count: channels)
        let rowBytes = layout.rowBytes(width)
        rle = PSDChannelWriter.usesRLE(rowBytes: rowBytes, large: large)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-psd-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            for i in 0..<channels {
                planes.append(try openPlane(String(i)))
            }
        } catch {
            cleanUp()
            throw error
        }
    }

    private func append(rows: Int, width: Int, layout: PSDColorLayout, channels: Int,
                        fill: PSDChannelWriter.FillRow) throws {
        let blocks = PSDChannelWriter.encodeBand(rows: rows, rowBytes: layout.rowBytes(width),
                                                count: channels, large: large, fillRow: fill)
        for plane in blocks.indices {
            for block in blocks[plane] {
                for length in block.lengths {
                    if large { tables[plane].appendBE(UInt32(length)) }
                    else { tables[plane].appendBE(UInt16(length)) }
                }
                planeSizes[plane] += block.bytes.count
                try planes[plane].write(contentsOf: block.bytes)
            }
        }
    }

    /// Layer channels each carry their own compression word and row-length table.
    func writePlane(_ index: Int, to file: FileHandle) throws -> Int {
        let start = try file.offset()
        if !zipPlanes.isEmpty {
            let legacySize = 2 + tables[index].count + planeSizes[index]
            let size = PSDZIP.Writer.overhead + zipWriters[index].payloadCount
            if size <= legacySize {
                try PSDSizeLimit.check(start + UInt64(size), large: large)
                try file.write(contentsOf: PSDZIP.Writer.header)
                try copyPlane(zipPlanes[index], to: file)
                try file.write(contentsOf: zipWriters[index].trailer)
                return size
            }
        }
        try PSDSizeLimit.check(start + UInt64(2 + tables[index].count + planeSizes[index]), large: large)
        try file.write(contentsOf: compressionHeader)
        try file.write(contentsOf: tables[index])
        try copyPlane(planes[index], to: file)
        return Int(try file.offset() - start)
    }

    deinit { cleanUp() }

    private var mergedSize: Int {
        let count = colorCount + (hasAlpha ? 1 : 0)
        return (0..<count).reduce(2) { $0 + tables[$1].count + planeSizes[$1] }
    }

    func write(to file: FileHandle) throws {
        let count = colorCount + (hasAlpha ? 1 : 0)
        try PSDSizeLimit.check(file.offset() + UInt64(mergedSize), large: large)
        try file.write(contentsOf: compressionHeader)
        for table in tables.prefix(count) {
            try file.write(contentsOf: table)
        }
        for plane in planes.prefix(count) { try copyPlane(plane, to: file) }
    }

    private var compressionHeader: Data { Data([0, rle ? 1 : 0]) }

    private func copyPlane(_ plane: FileHandle, to file: FileHandle) throws {
        try plane.seek(toOffset: 0)
        while let data = try plane.read(upToCount: 1024 * 1024), !data.isEmpty {
            try file.write(contentsOf: data)
        }
    }

    private func cleanUp() {
        for plane in planes + zipPlanes { try? plane.close() }
        try? FileManager.default.removeItem(at: directory)
    }

    // Worker jobs only read these rows and join before the band's storage can be reused.
    private struct BorrowedRows: @unchecked Sendable { let band: CompositeBand }
}
