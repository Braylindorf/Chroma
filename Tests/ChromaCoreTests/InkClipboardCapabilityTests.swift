import ChromaCore
import Testing

struct InkClipboardCapabilityTests {
    @Test(arguments: CMYKFormat.allCases)
    func nativeInkClipboardCommandsAreAvailable(format: CMYKFormat) {
        for command in [InkOperation.clipboard, .copyMerged, .paste] {
            #expect(command.reason(mode: .cmyk, depth: format.depth) == nil)
            #expect(command.reason(mode: .cmyk, depth: .thirtyTwo) == "Native CMYK requires 8 or 16 bits per channel.")
        }
    }
}
