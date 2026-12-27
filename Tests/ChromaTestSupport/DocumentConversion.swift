@testable import ChromaUI
import Testing

@MainActor func waitForDocumentConversion(_ session: EditorSession) async throws {
    try #require(await eventually { !session.isConvertingMode })
}
