import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaIO

/// Color samplers and slices in `.chroma`: optional manifest fields, absent when a document has none (so such a
/// manifest is the one written before the fields existed), validated on read.
@Suite struct NativeAnnotationsTests {
    /// The manifest's top-level JSON object, located through the header rather than Chroma's reader.
    static func manifest(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        func u64(_ at: Int) -> Int { data[at..<at + 8].reduce(0) { $0 << 8 | Int($1) } }
        let offset = u64(12), length = u64(20)
        let json = try JSONSerialization.jsonObject(with: data[offset..<offset + length])
        return try #require(json as? [String: Any])
    }

    @Test func samplersAndSlicesRoundTrip() throws {
        try withIOTestDirectory { dir in
            var doc = Document(size: IntSize(width: 40, height: 30))
            doc.colorSamplers = [ColorSampler(at: CGPoint(x: 3.5, y: 4.5)), ColorSampler(at: CGPoint(x: 39.5, y: 29.5))]
            doc.slices = [Slice(rect: IntRect(x: 0, y: 0, width: 20, height: 10), name: "Header ✨"),
                          Slice(rect: IntRect(x: 5, y: 5, width: 30, height: 20))]
            let url = dir.appendingPathComponent("a.chroma")
            try DocumentIO.writeNative(doc, to: url)
            let read = try DocumentIO.read(from: url)
            #expect(read.colorSamplers == doc.colorSamplers)
            #expect(read.slices == doc.slices)
            let keys = try Self.manifest(url)
            let samplers = try #require(keys["colorSamplers"] as? [[String: Any]])
            #expect(Set(samplers[0].keys) == ["id", "x", "y"])
            let slices = try #require(keys["slices"] as? [[String: Any]])
            #expect(slices[0]["name"] as? String == "Header ✨")
            #expect(slices[1]["name"] == nil)
        }
    }

    @Test func documentsWithoutAnnotationsWriteNeitherField() throws {
        try withIOTestDirectory { dir in
            for format in [PixelFormat.rgba8, .rgba32f] {
                let doc = Document(size: IntSize(width: 8, height: 8), pixelFormat: format)
                let url = dir.appendingPathComponent("plain-\(format).chroma")
                try DocumentIO.writeNative(doc, to: url)
                let keys = try Self.manifest(url)
                #expect(keys["colorSamplers"] == nil && keys["slices"] == nil, "\(format)")
                #expect(keys["guides"] != nil, "the reader found the manifest")
                let read = try DocumentIO.read(from: url)
                #expect(read.colorSamplers.isEmpty && read.slices.isEmpty)
            }
        }
    }

    @Test func readKeepsOnlyAnnotationsTheDocumentCanHold() throws {
        try withIOTestDirectory { dir in
            var doc = Document(size: IntSize(width: 40, height: 30))
            doc.colorSamplers = (0..<12).map { ColorSampler(at: CGPoint(x: Double($0) + 0.5, y: 1.5)) }
            doc.colorSamplers.insert(ColorSampler(at: CGPoint(x: Double.nan, y: 1)), at: 0)
            doc.colorSamplers.insert(ColorSampler(at: CGPoint(x: 100, y: 1)), at: 0)
            doc.slices = [Slice(rect: IntRect(x: 30, y: 20, width: 30, height: 30)), Slice(rect: IntRect(x: 50, y: 50, width: 4, height: 4))]
            let url = dir.appendingPathComponent("odd.chroma")
            try DocumentIO.writeNative(doc, to: url)
            let read = try DocumentIO.read(from: url)
            #expect(read.colorSamplers.map(\.x) == (0..<10).map { Double($0) + 0.5 }, "off-canvas and NaN dropped, then the first ten")
            #expect(read.slices.map(\.rect) == [IntRect(x: 30, y: 20, width: 10, height: 10)], "clipped to the canvas; outside dropped")
        }
    }
}
