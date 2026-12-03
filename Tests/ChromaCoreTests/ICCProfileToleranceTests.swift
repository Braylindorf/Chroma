import ChromaCore
import Foundation
import Testing

@Suite struct ICCProfileToleranceTests {
    /// A document's embedded profile must keep opening when ColorSync accepts it, even if a header
    /// field is outside the ICC specification, and its bytes must stay exactly as stored.
    @Test func profileWithUnknownHeaderIntentStillLoads() throws {
        var bytes = try CMYKProfile.generic().bytes
        bytes.replaceSubrange(64..<68, with: [0, 0, 0, 4])
        let profile = try CMYKProfile(bytes: bytes, origin: .embedded)
        #expect(profile.bytes == bytes)
    }
}
