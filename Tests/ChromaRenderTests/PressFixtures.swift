import ChromaCore
import Foundation

/// The press profiles Chroma ships, read from the source tree by targets that don't link the interface.
enum PressFixtures {
    static let names = ["ISOcoated_v2_bas", "PSO_Uncoated_ISO12647_bas", "PSO_LWC_Improved_bas", "ISOnewspaper_v4_26_bas"]

    static func profile(_ name: String = "ISOcoated_v2_bas") throws -> CMYKProfile {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appending(path: "Sources/ChromaUI/Resources/PressProfiles/\(name).icc")
        return try CMYKProfile(bytes: Data(contentsOf: url), origin: .assigned)
    }
}
