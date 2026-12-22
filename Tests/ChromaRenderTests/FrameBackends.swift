import Metal

/// Whether this Mac's GPU has Metal 4. It asks the device and not Chroma, so where the GPU has it, a Metal 4 backend that
/// fails to start still fails the tests that need it.
let metal4Available = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true

/// The display backends to test on this Mac.
let frameBackends = metal4Available ? ["legacy", "metal4"] : ["legacy"]
