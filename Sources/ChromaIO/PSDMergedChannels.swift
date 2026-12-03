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
                y = band.rows.upperBound
            }
        }
    }

    convenience init(labLayer bounds: IntRect, layout: PSDColorLayout, large: Bool,
                     pixel: (Int, Int) -> RGBA) throws {
        guard let transform = layout.lab else { throw IOError.writeFailed("missing Lab channel conversion") }
        let width = bounds.width
        try self.init(width: width, layout: layout, large: large)
        let rowsPerBand = max(1, min(64, (256 * 1024) / layout.rowBytes(width)))
        for start in stride(from: bounds.minY, to: bounds.maxY, by: rowsPerBand) {
            try Task.checkCancellation()
            let rows = start..<min(start + rowsPerBand, bounds.maxY)
            let lab = try LabFileSamples.encode(width: width, rows: rows, depth: layout.depth, encoding: .psd,
                                               transform: transform) { x, y in pixel(bounds.minX + x, y) }
            try append(rows: rows.count, width: width, layout: layout, channels: planes.count) { component, row, output in
                layout.labPlane(lab, width: width, component: component, row: row, into: output)
            }
        }
    }

    private init(width: Int, layout: PSDColorLayout, large: Bool) throws {
        self.large = large
        colorCount = layout.colorCount
        let channels = colorCount + (layout.storesAlpha ? 1 : 0)
        tables = [Data](repeating: Data(), count: channels)
        let rowBytes = layout.rowBytes(width)
        rle = PSDChannelWriter.usesRLE(rowBytes: rowBytes, large: large)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-psd-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            for i in 0..<channels {
                let url = directory.appendingPathComponent(String(i))
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                    throw IOError.writeFailed("could not create a temporary PSD channel")
                }
                planes.append(try FileHandle(forUpdating: url))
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
                try planes[plane].write(contentsOf: block.bytes)
            }
        }
    }

    /// Layer channels each carry their own compression word and row-length table.
    func writePlane(_ index: Int, to file: FileHandle) throws -> Int {
        let start = try file.offset()
        try file.write(contentsOf: compressionHeader)
        try file.write(contentsOf: tables[index])
        try copyPlane(planes[index], to: file)
        return Int(try file.offset() - start)
    }

    deinit { cleanUp() }

    func write(to file: FileHandle) throws {
        try file.write(contentsOf: compressionHeader)
        let count = colorCount + (hasAlpha ? 1 : 0)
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
        for plane in planes { try? plane.close() }
        try? FileManager.default.removeItem(at: directory)
    }

    // Worker jobs only read these rows and join before the band's storage can be reused.
    private struct BorrowedRows: @unchecked Sendable { let band: CompositeBand }
}
