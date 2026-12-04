import Foundation

/// Descriptive image metadata as one copy-on-write XMP packet.
public struct PhotoMetadata: Sendable, Equatable {
    /// Upper bound on the retained UTF-8 packet size.
    public static let maximumByteCount = 256 * 1024
    public let xmpPacket: Data

    /// File readers validate and normalize the XMP before constructing this value.
    package init?(xmpPacket: Data) {
        guard !xmpPacket.isEmpty, xmpPacket.count <= Self.maximumByteCount else { return nil }
        self.xmpPacket = xmpPacket
    }
}
