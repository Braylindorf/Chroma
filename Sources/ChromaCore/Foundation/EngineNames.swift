import PrismColorCore

// PrismColor spellings Chroma uses under its own names. The rest of Chroma reads these, so an engine rename
// changes only this file.

extension ICCPolicy {
    /// The numerical conventions every Chroma color conversion uses.
    public static var chroma: ICCPolicy { .prismV1 }
}
