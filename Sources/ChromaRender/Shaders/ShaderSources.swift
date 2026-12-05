// Every Metal source string compiled into the shared library, in order. Each source lives in its own
// file as a `static let` on `ShaderSources`. Sources are concatenated, so `common` comes first and no
// file may #include another.
enum ShaderSources {
    static var all: [String] { [common, compositor, canvas, adjustments, filters, layerStyles, displayPyramid, transformPreview, warpPreview, cmyk] }

    /// The exact source compiled at runtime and by the app bundler.
    static var complete: String { (all + [preview, canvasRegion]).joined(separator: "\n\n") }
}
