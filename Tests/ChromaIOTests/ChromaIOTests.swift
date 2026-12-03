import Testing
@testable import ChromaIO
import ChromaCore

@Suite struct ChromaIOSmokeTests {
    @Test func moduleLoads() { #expect(true) }
}
