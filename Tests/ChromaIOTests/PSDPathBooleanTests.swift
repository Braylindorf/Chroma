import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaIO

@Suite struct PSDPathBooleanTests {
    private let size = IntSize(width: 64, height: 64)

    @Test func readsAndWritesIndependentComponentRecords() throws {
        var bytes = Data()
        for (index, operation) in [Int16(1), -1, 2, 3, 0].enumerated() {
            bytes.appendBE(UInt16(0))
            bytes.appendBE(UInt16(4))
            bytes.appendBE(operation)
            bytes.appendBE(UInt16(index < 2 ? 1 : 2))
            bytes.append(Data(count: 18))
            for (x, y) in [(4, 4), (48, 4), (48, 48), (4, 48)] {
                bytes.appendBE(UInt16(2))
                for _ in 0..<3 {
                    bytes.appendBE(Int32(y) << 18)
                    bytes.appendBE(Int32(x + index) << 18)
                }
            }
        }
        var reader = ByteReader(bytes)
        let path = try PSDPathResources.read(&reader, name: "Components", size: size)
        let encoded = try PSDPathResources.write(path, size: size)
        #expect(Data(encoded.dropFirst(52)) == bytes)
    }

    @Test(arguments: ["psd", "psb"])
    func roundTripsAnInvertedPathAndItsContinuation(ext: String) throws {
        try withIOTestDirectory { directory in
            func rect(_ x: Int, _ y: Int, _ side: Int) -> [PathAnchor] {
                [CGPoint(x: x, y: y), CGPoint(x: x + side, y: y),
                 CGPoint(x: x + side, y: y + side), CGPoint(x: x, y: y + side)].map { PathAnchor($0) }
            }
            let path = VectorPath(name: "Ring", subpaths: [
                Subpath(anchors: rect(4, 4, 40), isClosed: true, operation: .subtract, fillRule: .evenOdd),
                Subpath(anchors: rect(15, 15, 20), isClosed: true, operation: nil, fillRule: .evenOdd),
                Subpath(anchors: rect(7, 7, 4), isClosed: true, operation: .combine)
            ])
            let preview = PixelBuffer(width: size.width, height: size.height, fill: .white)
            var document = Document(size: size, layers: [.pixels("Paint", buffer: preview)])
            document.editPath(path)
            let url = directory.appendingPathComponent("operations." + ext)
            try DocumentIO.writePSD(document, flattened: preview, to: url)
            let imported = try #require(try DocumentIO.read(from: url).activePath)
            #expect(imported.subpaths == path.subpaths)
            let filled = imported.filledPath(in: document.bounds.cgRect)
            for (point, expected) in [(CGPoint(x: 1, y: 1), true), (CGPoint(x: 5, y: 5), false),
                                      (CGPoint(x: 9, y: 9), true), (CGPoint(x: 20, y: 20), true)] {
                #expect(filled.contains(point) == expected)
            }
        }
    }

    /// Older files leave the operation and rule words at zero, which means one even-odd component, not Exclude.
    @Test func zeroedLengthRecordsAreOneEvenOddComponent() throws {
        var bytes = Data()
        for inset in [4, 12] {
            bytes.appendBE(UInt16(0))
            bytes.appendBE(UInt16(4))
            bytes.append(Data(count: 22))
            for (x, y) in [(inset, inset), (64 - inset, inset), (64 - inset, 64 - inset), (inset, 64 - inset)] {
                bytes.appendBE(UInt16(2))
                for _ in 0..<3 {
                    bytes.appendBE(Int32(y) << 18)
                    bytes.appendBE(Int32(x) << 18)
                }
            }
        }
        var reader = ByteReader(bytes)
        let path = try PSDPathResources.read(&reader, name: "Legacy", size: size)
        #expect(path.subpaths.map(\.operation) == [nil, nil] && path.subpaths.map(\.fillRule) == [.evenOdd, .evenOdd])
        let area = path.filledPath(in: CGRect(x: 0, y: 0, width: 64, height: 64))
        #expect(area.contains(CGPoint(x: 8, y: 30)) && !area.contains(CGPoint(x: 30, y: 30)))
    }

    /// A contour that continues a component takes the component's rule in the file, as it does when drawn.
    @Test func continuationsWriteTheirComponentsRule() throws {
        let anchors = [PathAnchor(CGPoint(x: 8, y: 8))]
        let path = VectorPath(name: "Rules", subpaths: [
            Subpath(anchors: anchors, isClosed: true, operation: .combine, fillRule: .evenOdd), Subpath(anchors: anchors, isClosed: true),
            Subpath(anchors: anchors, isClosed: true, operation: .subtract), Subpath(anchors: anchors, isClosed: true)
        ])
        let bytes = try PSDPathResources.write(path, size: size)
        // Two leading records, then a length record and one knot for each contour. The rule is the length record's fourth word.
        let rules = (0..<4).map { bytes[bytes.startIndex + (2 + $0 * 2) * 26 + 7] }
        #expect(rules == [1, 1, 2, 2])
    }

    @Test func unknownOperationAndRuleRetainTheContour() throws {
        var bytes = Data()
        bytes.appendBE(UInt16(3))
        bytes.appendBE(UInt16(1))
        bytes.appendBE(UInt16(17))
        bytes.appendBE(UInt16(92))
        bytes.append(Data(count: 18))
        bytes.appendBE(UInt16(5))
        bytes.append(Data(count: 24))
        var reader = ByteReader(bytes)
        let imported = try PSDPathResources.read(&reader, name: "Unknown", size: size)
        #expect(imported.subpaths == [Subpath(anchors: [PathAnchor(.zero)])])
    }

    @Test func implicitWindingWritesTheExistingRecordBytes() throws {
        let path = VectorPath(name: "Implicit", subpaths: [Subpath(isClosed: true), Subpath()])
        var expected = Data()
        for record: UInt16 in [6, 8] {
            expected.appendBE(record)
            expected.append(Data(count: 24))
        }
        let records: [(UInt16, Int16)] = [(0, 1), (3, -1)]
        for (selector, operation) in records {
            expected.appendBE(selector)
            expected.appendBE(UInt16(0))
            expected.appendBE(operation)
            expected.appendBE(UInt16(2))
            expected.append(Data(count: 18))
        }
        #expect(try PSDPathResources.write(path, size: size) == expected)
        var reader = ByteReader(expected)
        #expect(try PSDPathResources.read(&reader, name: path.name, size: size).subpaths == path.subpaths)
    }

}
