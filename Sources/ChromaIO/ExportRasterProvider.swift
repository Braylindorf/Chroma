import ChromaCore
import CoreGraphics
import Foundation

/// Supplies converted bytes by position to accommodate tiled and multi-pass ImageIO encoders.
/// Cache the last converted band so tiny and unaligned reads do not reconvert its rows.
final class ExportRasterProvider {
    private let source: any CompositeBandSource
    private let layout: RasterExportLayout
    private let length: Int
    private let bytesPerRow: Int
    private let lock = NSLock()
    private var bandBytes = Data()
    private var bandRange = 0..<0
    private var cursor = 0
    private var error: (any Error)?

    init(_ source: any CompositeBandSource, layout: RasterExportLayout) throws {
        self.source = source
        self.layout = layout
        let size = source.size
        guard !size.isEmpty, size.width <= 300_000, size.height <= 300_000 else {
            throw IOError.writeFailed("invalid export dimensions")
        }
        let rowBytes = layout.rowBytes(size.width)
        let (length, totalOverflow) = rowBytes.multipliedReportingOverflow(by: size.height)
        guard !totalOverflow else {
            throw IOError.writeFailed("invalid export dimensions")
        }
        self.length = length
        bytesPerRow = rowBytes
    }

    func makeProvider(sequential: Bool) -> CGDataProvider? {
        let retained = Unmanaged.passRetained(self)
        let release: CGDataProviderReleaseInfoCallback = { info in
            if let info { Unmanaged<ExportRasterProvider>.fromOpaque(info).release() }
        }
        let provider: CGDataProvider?
        if sequential {
            var callbacks = CGDataProviderSequentialCallbacks(
                version: 0,
                getBytes: { info, buffer, count in
                    guard let info else { return 0 }
                    return Unmanaged<ExportRasterProvider>.fromOpaque(info).takeUnretainedValue()
                        .readNext(into: buffer, count: count)
                },
                skipForward: { info, count in
                    guard let info else { return 0 }
                    return Unmanaged<ExportRasterProvider>.fromOpaque(info).takeUnretainedValue().skip(count)
                },
                rewind: { info in
                    if let info { Unmanaged<ExportRasterProvider>.fromOpaque(info).takeUnretainedValue().rewind() }
                },
                releaseInfo: release)
            provider = CGDataProvider(sequentialInfo: retained.toOpaque(), callbacks: &callbacks)
        } else {
            var callbacks = CGDataProviderDirectCallbacks(
                version: 0, getBytePointer: nil, releaseBytePointer: nil,
                getBytesAtPosition: { info, buffer, position, count in
                    guard let info else { return 0 }
                    let raster = Unmanaged<ExportRasterProvider>.fromOpaque(info).takeUnretainedValue()
                    return raster.lock.withLock { raster.read(into: buffer, at: Int(position), count: count) }
                },
                releaseInfo: release)
            provider = CGDataProvider(directInfo: retained.toOpaque(), size: off_t(length), callbacks: &callbacks)
        }
        if provider == nil { retained.release() }
        return provider
    }

    func checkError() throws {
        try lock.withLock {
            if let error { throw error }
        }
    }

    private func readNext(into output: UnsafeMutableRawPointer, count: Int) -> Int {
        lock.withLock {
            let read = read(into: output, at: cursor, count: count)
            cursor += read
            return read
        }
    }

    private func skip(_ count: off_t) -> off_t {
        lock.withLock {
            let skipped = min(max(Int(count), 0), length - cursor)
            cursor += skipped
            return off_t(skipped)
        }
    }

    private func rewind() { lock.withLock { cursor = 0 } }

    // All reads and cursor changes are serialized, including reads ImageIO makes on its own threads.
    private func read(into output: UnsafeMutableRawPointer, at start: Int, count: Int) -> Int {
        guard error == nil, start >= 0, start < length else { return 0 }
        let end = start + min(count, length - start)
        var position = start
        do {
            while position < end {
                if !bandRange.contains(position) {
                    try source.withBand(containing: position / bytesPerRow) { band in
                        bandBytes.count = band.rows.count * bytesPerRow
                        bandBytes.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                            guard let target = bytes.baseAddress else { return }
                            for (index, row) in band.rows.enumerated() {
                                let output = UnsafeMutableRawBufferPointer(start: target + index * bytesPerRow, count: bytesPerRow)
                                layout.convertRow(width: source.size.width, into: output, from: band, row: row)
                            }
                        }
                        bandRange = band.rows.lowerBound * bytesPerRow..<band.rows.upperBound * bytesPerRow
                    }
                }
                let copied = min(end, bandRange.upperBound) - position
                bandBytes.withUnsafeBytes { bytes in
                    output.advanced(by: position - start)
                        .copyMemory(from: bytes.baseAddress! + position - bandRange.lowerBound, byteCount: copied)
                }
                position += copied
            }
        } catch {
            self.error = error
        }
        return position - start
    }
}

/// Writes ImageIO's encoded chunks into the atomic file transaction.
final class ExportRasterOutput {
    private let file: FileHandle
    private let lock = NSLock()
    private var failure: (any Error)?

    init(_ file: FileHandle) { self.file = file }

    var error: (any Error)? { lock.withLock { failure } }

    func makeConsumer() -> CGDataConsumer? {
        var callbacks = CGDataConsumerCallbacks(
            putBytes: { info, bytes, count in
                guard let info else { return 0 }
                return Unmanaged<ExportRasterOutput>.fromOpaque(info).takeUnretainedValue().write(bytes, count: count)
            },
            releaseConsumer: { info in
                if let info { Unmanaged<ExportRasterOutput>.fromOpaque(info).release() }
            })
        let retained = Unmanaged.passRetained(self)
        guard let consumer = CGDataConsumer(info: retained.toOpaque(), cbks: &callbacks) else {
            retained.release()
            return nil
        }
        return consumer
    }

    private func write(_ bytes: UnsafeRawPointer, count: Int) -> Int {
        lock.withLock {
            guard failure == nil else { return 0 }
            do {
                let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes), count: count, deallocator: .none)
                try file.write(contentsOf: data)
                return count
            } catch {
                failure = error
                return 0
            }
        }
    }
}
