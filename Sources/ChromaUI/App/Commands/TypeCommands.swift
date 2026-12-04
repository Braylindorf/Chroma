// The Type menu (between Layer and Select).
import ChromaCore
import ChromaTools
import SwiftUI

struct TypeCommands: Commands {
    var body: some Commands {
        let s = commandTarget(AppModel.shared.activeSession)
        // `menuFacts` instead of the document: the Type menu updates only when its own answers change.
        let facts = s?.menuFacts
        CommandMenu("Type") {
            DocumentItems(session: s) {
                Button(facts?.paragraphText == true ? "Convert to Point Text" : "Convert to Paragraph Text") {
                    s?.toggleParagraphText()
                }
                .disabled(facts?.convertTextReason != nil)
                Divider()
                Button("Create Work Path") { s?.convertType(to: .workPath) }
                    .disabledMenuItem(because: s == nil ? "Open a document first." : facts?.typeWorkPathReason)
                Button("Convert to Shape") { s?.convertType(to: .shape) }
                    .disabledMenuItem(because: s == nil ? "Open a document first." : facts?.typeShapeReason)
            }
        }
    }
}
