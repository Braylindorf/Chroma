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
            Button(facts?.paragraphText == true ? "Convert to Point Text" : "Convert to Paragraph Text") {
                s?.toggleParagraphText()
            }
            .disabled(s == nil || facts?.convertTextReason != nil)
        }
    }
}
