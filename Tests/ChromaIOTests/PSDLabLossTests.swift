import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

extension PSDDepthTests {
    @Test(arguments: [8, 16], [WorkingColorProfile.sRGB, .displayP3, .adobeRGB])
    func labClippingProtectsEvenOnePixel(depth: Int, profile: WorkingColorProfile) throws {
        func plane(_ middle: Int, _ last: Int) -> Data {
            var result = Data()
            for code in Array(repeating: middle, count: 512) + [last] {
                if depth == 8 { result.append(UInt8(code)) }
                else { result.appendBE(UInt16(code == 128 ? 32768 : code * 257)) }
            }
            return result
        }
        let neutral = plane(128, 128)
        let gray = try file(depth: depth, mode: 9, planes: [neutral, neutral, neutral])
        let clipped = try file(depth: depth, mode: 9, planes: [plane(128, 101), plane(128, 78), plane(128, 51)])
        #expect(try read(gray, profile: profile).canSaveInPlace)
        // A channel at the device limit prompts a comparison, and exact black is safe.
        let black = try file(depth: depth, mode: 9, planes: [plane(0, 0), neutral, neutral])
        #expect(try read(black, profile: profile).canSaveInPlace)
        #expect(try !read(clipped, profile: profile).canSaveInPlace)
        let saved = try save(read(gray, profile: profile).document)
        #expect(try read(saved, profile: profile).canSaveInPlace)
    }
}
