import Synchronization

/// Process-wide monotonically increasing revision numbers. Every pixel mutation stamps the
/// touched tile with a fresh value so GPU caches can tell exactly what changed.
public enum Revision {
    private static let counter = Atomic<UInt64>(1)
    public static func next() -> UInt64 { counter.add(1, ordering: .relaxed).newValue }
}
