// The press profiles that ship with Chroma, so CMYK work for common printing conditions needs no other software.
// They are basICColor GmbH's public offset and newspaper profiles, unchanged, under the zlib/libpng license in
// Resources/PressProfiles/LICENSE.txt.
import Foundation
import PrismColorCore

struct IncludedPress: Identifiable, Sendable {
    /// Permanent: Color Settings saves it (docs/development.md, rule 8).
    let id: String
    /// The profile's own ICC description, which documents that embed it show too.
    let name: String
    /// The characterization the profile was built from; the picker groups presses by it.
    let condition: String
    private let file: String

    nonisolated static let all = [
        IncludedPress(id: "included.fogra39", name: "ISO Coated v2 (basICColor)", condition: "FOGRA39", file: "ISOcoated_v2_bas"),
        IncludedPress(id: "included.fogra47", name: "PSO Uncoated ISO12647 (basICColor)", condition: "FOGRA47",
                      file: "PSO_Uncoated_ISO12647_bas"),
        IncludedPress(id: "included.fogra45", name: "PSO LWC Improved (basICColor)", condition: "FOGRA45", file: "PSO_LWC_Improved_bas"),
        IncludedPress(id: "included.ifra26", name: "ISO Newspaper v4 26 (basICColor)", condition: "IFRA26", file: "ISOnewspaper_v4_26_bas"),
    ]

    nonisolated static func entry(id: String) -> IncludedPress? { all.first { $0.id == id } }

    nonisolated func icc() throws -> ICCProfile {
        guard let url = Bundle.module.url(forResource: file, withExtension: "icc", subdirectory: "PressProfiles") else {
            throw ColorError("\(name) is missing from this copy of Chroma.")
        }
        return try ICCProfile(bytes: Data(contentsOf: url))
    }

    nonisolated func option() -> ProfileOption {
        do {
            return ProfileOption.included(self, icc: try icc())
        } catch {
            return ProfileOption(id: id, name: name, model: .cmyk, entry: nil, resolution: nil, icc: nil, file: nil, working: nil,
                                 ink: nil, buildProblem: error.localizedDescription, rememberedFileProblem: nil, included: self)
        }
    }
}
