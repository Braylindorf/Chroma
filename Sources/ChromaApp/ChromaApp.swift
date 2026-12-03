import ChromaUI
import SwiftUI

@main
struct ChromaApplication: App {
    @NSApplicationDelegateAdaptor(ChromaAppDelegate.self) private var delegate
    var body: some Scene { ChromaScenes() }
}
