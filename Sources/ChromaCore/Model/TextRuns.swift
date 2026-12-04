import Foundation

/// How letters are drawn, whatever was typed. The stored text keeps its own letters.
public enum TextCaps: String, Codable, Sendable, CaseIterable {
    case normal
    /// Every letter as a capital.
    case all
    /// Lowercase letters as small capitals: the font's own, or its capitals made smaller.
    case small
}

/// Optional character attributes. In a run, nil inherits the layer value. In a change, nil leaves the
/// attribute alone. A range query returns nil for any attribute whose effective value is mixed.
public struct TextRunStyle: Codable, Equatable, Sendable {
    public var fontName: String?
    public var fontSize: Double?
    public var color: RGBA?
    public var tracking: Double?
    public var isUnderlined: Bool?
    public var isStrikethrough: Bool?
    /// Vertical distance above the unshifted baseline, in document pixels. The base value is zero.
    public var baselineShift: Double?
    /// The base value is `normal`.
    public var caps: TextCaps?
    /// How far the letters are stretched from their size, in `scaleRange`. The base value is 1.
    public var horizontalScale: Double?
    public var verticalScale: Double?

    public static let scaleRange = 0.01...10.0

    public init(fontName: String? = nil, fontSize: Double? = nil, color: RGBA? = nil,
                tracking: Double? = nil, isUnderlined: Bool? = nil, isStrikethrough: Bool? = nil,
                baselineShift: Double? = nil, caps: TextCaps? = nil,
                horizontalScale: Double? = nil, verticalScale: Double? = nil) {
        self.fontName = fontName
        self.fontSize = fontSize
        self.color = color
        self.tracking = tracking
        self.isUnderlined = isUnderlined
        self.isStrikethrough = isStrikethrough
        self.baselineShift = baselineShift
        self.caps = caps
        self.horizontalScale = horizontalScale
        self.verticalScale = verticalScale
    }

    /// These attributes, with `base` for the ones left nil.
    package func over(_ base: Self) -> Self {
        Self(fontName: fontName ?? base.fontName, fontSize: fontSize ?? base.fontSize, color: color ?? base.color,
             tracking: tracking ?? base.tracking, isUnderlined: isUnderlined ?? base.isUnderlined,
             isStrikethrough: isStrikethrough ?? base.isStrikethrough, baselineShift: baselineShift ?? base.baselineShift,
             caps: caps ?? base.caps, horizontalScale: horizontalScale ?? base.horizontalScale,
             verticalScale: verticalScale ?? base.verticalScale)
    }

    func subtracting(_ base: Self) -> Self {
        Self(fontName: fontName == base.fontName ? nil : fontName,
             fontSize: fontSize == base.fontSize ? nil : fontSize, color: color == base.color ? nil : color,
             tracking: tracking == base.tracking ? nil : tracking,
             isUnderlined: isUnderlined == base.isUnderlined ? nil : isUnderlined,
             isStrikethrough: isStrikethrough == base.isStrikethrough ? nil : isStrikethrough,
             baselineShift: baselineShift == base.baselineShift ? nil : baselineShift,
             caps: caps == base.caps ? nil : caps,
             horizontalScale: horizontalScale == base.horizontalScale ? nil : horizontalScale,
             verticalScale: verticalScale == base.verticalScale ? nil : verticalScale)
    }

    func shared(with other: Self) -> Self {
        Self(fontName: fontName == other.fontName ? fontName : nil,
             fontSize: fontSize == other.fontSize ? fontSize : nil, color: color == other.color ? color : nil,
             tracking: tracking == other.tracking ? tracking : nil,
             isUnderlined: isUnderlined == other.isUnderlined ? isUnderlined : nil,
             isStrikethrough: isStrikethrough == other.isStrikethrough ? isStrikethrough : nil,
             baselineShift: baselineShift == other.baselineShift ? baselineShift : nil,
             caps: caps == other.caps ? caps : nil,
             horizontalScale: horizontalScale == other.horizontalScale ? horizontalScale : nil,
             verticalScale: verticalScale == other.verticalScale ? verticalScale : nil)
    }

    var isEmpty: Bool { self == Self() }

    /// The attributes the layer has no stored value for. Over all the letters they are a run.
    var withoutStoredBase: Self {
        Self(baselineShift: baselineShift, caps: caps, horizontalScale: horizontalScale, verticalScale: verticalScale)
    }

    var hasCapsOrScale: Bool { caps != nil || horizontalScale != nil || verticalScale != nil }

    var isValidForStorage: Bool {
        let limit = 1e6
        if let fontName, fontName.isEmpty || fontName.utf8.count > 1024 { return false }
        if let fontSize, !(0...limit).contains(fontSize) || fontSize == 0 { return false }
        if let tracking, !(abs(tracking) <= limit) { return false }
        if let baselineShift, !(abs(baselineShift) <= limit) { return false }
        for scale in [horizontalScale, verticalScale].compactMap({ $0 }) where !Self.scaleRange.contains(scale) { return false }
        if let color, ![color.r, color.g, color.b].allSatisfy({ abs($0) <= Float(limit) })
            || !(0...1).contains(color.a) { return false }
        return true
    }
}

/// A contiguous UTF-16 range with one or more overrides.
public struct TextRun: Codable, Equatable, Sendable {
    public var range: NSRange
    public var style: TextRunStyle

    public init(range: NSRange, style: TextRunStyle) {
        self.range = range
        self.style = style
    }
}

extension TextContent {
    /// The layer's inherited character attributes.
    public var baseCharacterStyle: TextRunStyle {
        TextRunStyle(fontName: fontName, fontSize: fontSize, color: color, tracking: tracking,
                     isUnderlined: isUnderlined, isStrikethrough: isStrikethrough, baselineShift: 0,
                     caps: .normal, horizontalScale: 1, verticalScale: 1)
    }

    /// The layer with normalized overrides. Earlier starts take precedence when ranges overlap,
    /// with input order breaking ties.
    public func withRuns(_ runs: [TextRun]) -> Self {
        var result = self
        result.storeNormalizedRuns(runs)
        return result
    }

    mutating func storeNormalizedRuns(_ runs: [TextRun]) {
        guard !runs.isEmpty else { storedRuns = nil; return }
        let ns = string as NSString
        let base = baseCharacterStyle
        var result: [TextRun] = []
        // Most callers produce ranges in order. Sorting is only needed for unsorted external input.
        let ordered = zip(runs, runs.dropFirst()).allSatisfy { $0.range.location <= $1.range.location }
            ? runs : runs.sorted { $0.range.location < $1.range.location }
        for run in ordered {
            let style = run.style.subtracting(base)
            guard !style.isEmpty, run.range.length > 0 else { continue }
            let range = Self.scalarRange(run.range, in: ns)
            let start = max(range.location, result.last.map { NSMaxRange($0.range) } ?? 0)
            let end = NSMaxRange(range)
            guard start < end else { continue }
            if let last = result.last, NSMaxRange(last.range) == start, last.style == style {
                result[result.count - 1].range.length += end - start
            } else {
                result.append(TextRun(range: NSRange(location: start, length: end - start), style: style))
            }
        }
        storedRuns = result.isEmpty ? nil : result
    }

    /// Applies the supplied character attributes over a range and preserves other attributes.
    public func applyingCharacterStyle(_ changes: TextRunStyle, to range: NSRange) -> Self {
        let range = Self.scalarRange(range, in: string as NSString)
        guard range.length > 0, !changes.isEmpty else { return self }
        let start = range.location, end = NSMaxRange(range)
        var result: [TextRun] = []
        var cursor = start
        for run in runs {
            let lo = run.range.location, hi = NSMaxRange(run.range)
            if hi <= start || lo >= end {
                if lo >= end, cursor < end {
                    result.append(TextRun(range: NSRange(location: cursor, length: end - cursor), style: changes))
                    cursor = end
                }
                result.append(run)
                continue
            }
            if lo < start {
                result.append(TextRun(range: NSRange(location: lo, length: start - lo), style: run.style))
            } else if cursor < lo {
                result.append(TextRun(range: NSRange(location: cursor, length: lo - cursor), style: changes))
            }
            let clippedStart = max(start, lo), clippedEnd = min(end, hi)
            result.append(TextRun(range: NSRange(location: clippedStart, length: clippedEnd - clippedStart),
                                  style: changes.over(run.style)))
            cursor = clippedEnd
            if hi > end {
                result.append(TextRun(range: NSRange(location: end, length: hi - end), style: run.style))
            }
        }
        if cursor < end {
            result.append(TextRun(range: NSRange(location: cursor, length: end - cursor), style: changes))
        }
        return withRuns(result)
    }

    /// The attributes shared by the selected characters. A zero-length range returns the typing style.
    public func characterStyle(in range: NSRange) -> TextRunStyle {
        let range = Self.scalarRange(range, in: string as NSString)
        guard range.length > 0 else { return typingStyle(at: range.location) }
        let base = baseCharacterStyle
        let end = NSMaxRange(range)
        var cursor = range.location
        var shared: TextRunStyle?
        for run in runs {
            guard NSMaxRange(run.range) > cursor else { continue }
            guard run.range.location < end else { break }
            if cursor < run.range.location { shared = shared?.shared(with: base) ?? base }
            let style = run.style.over(base)
            shared = shared?.shared(with: style) ?? style
            cursor = min(end, NSMaxRange(run.range))
        }
        if cursor < end { shared = shared?.shared(with: base) ?? base }
        return shared ?? base
    }

    /// Effective style of the character before the caret, using the first character at offset zero.
    public func typingStyle(at index: Int) -> TextRunStyle {
        let base = baseCharacterStyle
        guard storedRuns != nil else { return base }
        let offset = max(0, min(index, string.utf16.count) - 1)
        return runs.first { NSLocationInRange(offset, $0.range) }?.style.over(base) ?? base
    }

    /// Replaces characters and carries the insertion style from the caret at the start of the edit.
    public func replacingCharacters(in range: NSRange, with replacement: String) -> Self {
        let ns = string as NSString
        let range = Self.scalarRange(range, in: ns)
        guard range.length > 0 || !replacement.isEmpty else { return self }
        var result = self
        result.storedRuns = nil
        result.string = ns.replacingCharacters(in: range, with: replacement)
        guard storedRuns != nil else { return result }

        let start = range.location, end = NSMaxRange(range)
        let count = replacement.utf16.count, delta = count - range.length
        var left: [TextRun] = [], right: [TextRun] = []
        for run in runs {
            let lo = run.range.location, hi = NSMaxRange(run.range)
            if lo < start {
                left.append(TextRun(range: NSRange(location: lo, length: min(hi, start) - lo), style: run.style))
            }
            if hi > end {
                let kept = max(lo, end)
                right.append(TextRun(range: NSRange(location: kept + delta, length: hi - kept), style: run.style))
            }
        }
        if count > 0 {
            left.append(TextRun(range: NSRange(location: start, length: count), style: typingStyle(at: start)))
        }
        left.append(contentsOf: right)
        return result.withRuns(left)
    }

    /// Sets layer-wide attributes and removes those overrides throughout the text. Baseline shift, caps and
    /// the letter scales have no stored base value, so they are applied uniformly through a run.
    public func settingCharacterStyle(_ changes: TextRunStyle) -> Self {
        guard !changes.isEmpty else { return self }
        var result = self
        result.storedRuns = nil
        result.fontName = changes.fontName ?? fontName
        result.fontSize = changes.fontSize ?? fontSize
        result.color = changes.color ?? color
        result.tracking = changes.tracking ?? tracking
        result.isUnderlined = changes.isUnderlined ?? isUnderlined
        result.isStrikethrough = changes.isStrikethrough ?? isStrikethrough
        result.storeNormalizedRuns(runs.map { run in
            var updated = run
            if changes.fontName != nil { updated.style.fontName = nil }
            if changes.fontSize != nil { updated.style.fontSize = nil }
            if changes.color != nil { updated.style.color = nil }
            if changes.tracking != nil { updated.style.tracking = nil }
            if changes.isUnderlined != nil { updated.style.isUnderlined = nil }
            if changes.isStrikethrough != nil { updated.style.isStrikethrough = nil }
            return updated
        })
        return result.applyingCharacterStyle(changes.withoutStoredBase, to: NSRange(location: 0, length: string.utf16.count))
    }

    /// Transforms the base and explicit colors together, retaining each run's other attributes.
    public func mappingColors(_ convert: (RGBA) throws -> RGBA) rethrows -> Self {
        var result = self
        result.storedRuns = nil
        result.color = try convert(color)
        return try result.withRuns(runs.map { run in
            var updated = run
            updated.style.color = try run.style.color.map(convert)
            return updated
        })
    }

    /// Scales the point sizes, baseline shifts and paragraph spacing in document pixels.
    public func scalingCharacterSizes(by factor: Double) -> Self {
        var result = self
        result.storedRuns = nil
        result.fontSize *= factor
        result.spaceBefore *= factor
        result.spaceAfter *= factor
        return result.withRuns(runs.map { run in
            var updated = run
            updated.style.fontSize = run.style.fontSize.map { $0 * factor }
            updated.style.baselineShift = run.style.baselineShift.map { $0 * factor }
            return updated
        })
    }

    /// Whether there is any potentially visible character paint, including overrides.
    public var hasVisibleCharacterColor: Bool {
        color.a > 0 || runs.contains { ($0.style.color?.a ?? 0) > 0 }
    }

    package var hasStoredTextRuns: Bool { storedRuns != nil }

    /// Whether the text has caps, letter scale or paragraph spacing.
    package var hasCapsScaleOrSpacing: Bool {
        storedSpaceBefore != nil || storedSpaceAfter != nil || runs.contains { $0.style.hasCapsOrScale }
    }

    /// Native files store spacing only where there is some.
    package var hasValidStoredSpacing: Bool {
        [storedSpaceBefore, storedSpaceAfter].compactMap { $0 }.allSatisfy { $0 > 0 && $0 <= Self.maxSpace }
    }

    /// Native files must carry canonical ranges and bounded values. Decoding preserves the original
    /// data until this check can reject corrupt input.
    package var hasValidStoredTextRuns: Bool {
        guard let storedRuns else { return true }
        guard !storedRuns.isEmpty, storedRuns.allSatisfy({ $0.style.isValidForStorage }) else { return false }
        return withRuns(storedRuns).runs == storedRuns
    }

    /// Clamps a UTF-16 range and expands either edge that bisects a surrogate pair. A caret inside
    /// a pair is moved to its leading edge.
    static func scalarRange(_ range: NSRange, in string: NSString) -> NSRange {
        let start = clamp(range.location, 0, string.length)
        let (sum, overflow) = range.location.addingReportingOverflow(max(range.length, 0))
        let end = overflow ? string.length : clamp(sum, start, string.length)
        func splitsPair(_ index: Int) -> Bool {
            index > 0 && index < string.length && (0xDC00...0xDFFF).contains(string.character(at: index))
        }
        let lower = start - (splitsPair(start) ? 1 : 0)
        guard range.length > 0, end > start else { return NSRange(location: lower, length: 0) }
        let upper = end + (splitsPair(end) ? 1 : 0)
        return NSRange(location: lower, length: upper - lower)
    }
}
