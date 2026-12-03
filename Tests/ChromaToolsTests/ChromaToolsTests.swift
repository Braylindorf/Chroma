import Testing
@testable import ChromaTools
import ChromaCore

@Suite struct ChromaToolsSmokeTests {
    @Test func moduleLoads() { #expect(true) }
}
