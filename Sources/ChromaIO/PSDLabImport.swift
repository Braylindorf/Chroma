import ChromaCore
import PrismColorApple
import Synchronization

/// Shares the first failed round trip across parallel tiles, bands and layers of one import.
final class PSDLabImport: Sendable {
    private let forward: LabConversion
    private let reverse: LabConversion?
    private let checkOnlyAtLimits: Bool
    private let loss = Atomic(false)
    var requiresSaveAs: Bool { loss.load(ordering: .relaxed) }

    init(profile: WorkingColorProfile, settings: InkConversionSettings) throws {
        let options = settings.options()
        forward = try LabConversion(profile: profile.apple, direction: .labToDevice, options: options)
        reverse = try? LabConversion(profile: profile.apple, direction: .deviceToLab, options: options)
        // The three system matrix profiles have reversible curves under the default
        // transform. Clipping places at least one channel at a device limit. Other
        // transforms (including LUTs) can lose color in the interior as well.
        if case .owned = forward.route, case .owned = reverse?.route {
            checkOnlyAtLimits = profile.legacyName != nil && settings == .init()
        } else {
            checkOnlyAtLimits = false
        }
    }

    func decode(_ codes: [UInt8]) throws -> [UInt8] {
        let rgb = try forward.convert8(codes, encoding: .psd)
        check(codes, rgb: rgb) { try reverse?.convert8(rgb, encoding: .psd) }
        return rgb
    }

    func decode(_ codes: [UInt16]) throws -> [UInt16] {
        let rgb = try forward.convert16(codes, encoding: .psd)
        check(codes, rgb: rgb) { try reverse?.convert16(rgb, encoding: .psd) }
        return rgb
    }

    private func check<T: FixedWidthInteger>(_ codes: [T], rgb: [T], encode: () throws -> [T]?) {
        guard !requiresSaveAs else { return }
        if checkOnlyAtLimits, !rgb.contains(where: { $0 == 0 || $0 == .max }) { return }
        // Both the carrier and the file round to integer codes. Allow one code in each
        // Lab channel at the file's own precision, including under transparent pixels.
        guard let returned = try? encode(), returned.count == codes.count else {
            loss.store(true, ordering: .relaxed)
            return
        }
        for index in codes.indices where abs(Int(codes[index]) - Int(returned[index])) > 1 {
            loss.store(true, ordering: .relaxed)
            return
        }
    }
}
