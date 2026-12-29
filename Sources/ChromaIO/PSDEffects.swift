import ChromaCore
import Foundation

/// Object-based PSD layer effects (lfx2, lmfx, and group effects in lfxs).
enum PSDEffects {
    typealias Entry = (String, PSDDescriptor.Value)

    private static let blendIDs = [
        "passThrough", "Nrml", "Dslv", "Drkn", "Mltp", "CBrn", "linearBurn", "darkerColor",
        "Lghn", "Scrn", "CDdg", "linearDodge", "lighterColor", "Ovrl", "SftL", "HrdL", "vividLight",
        "linearLight", "pinLight", "hardMix", "Dfrn", "Xclu", "blendSubtraction", "blendDivide",
        "H   ", "Strt", "Clr ", "Lmns"
    ]
    private static let bevelStyles: [BevelStyle: String] = [
        .innerBevel: "InrB", .outerBevel: "OtrB", .emboss: "Embs", .pillowEmboss: "PlEb", .strokeEmboss: "strokeEmboss"
    ]
    private static let bevelTechniques: [BevelTechnique: String] = [.smooth: "SfBL", .chiselHard: "PrBL", .chiselSoft: "Slmt"]
    private static let gradientStyles: [GradientStyle: String] = [
        .linear: "Lnr ", .radial: "Rdl ", .angle: "Angl", .reflected: "Rflc", .diamond: "Dmnd"
    ]
    private static let strokePositions: [StrokeAlignment: String] = [.inside: "InsF", .center: "CtrF", .outside: "OutF"]

    // A current writer can copy a style or fill from an earlier document.
    // Only that exception needs a field, and only our own records use it.
    enum Drawing {
        static let key = "chromaEarlierDrawing"
        static let lineKey = "chromaPixelLine"

        // A Chroma-authored linear gradient spans the frame's projection. Remember which
        // gradients came from another writer when they pass through a Chroma save.
        static func pixelLine(_ descriptor: PSDDescriptor, style: GradientStyle, nativeWriter: Bool) -> Bool? {
            style == .linear && (!nativeWriter || descriptor.boolean(lineKey) == true) ? true : nil
        }

        static func current(_ descriptor: PSDDescriptor, nativeWriter: Bool, keepsEarlierLook: Bool) -> Bool? {
            keepsEarlierLook || (nativeWriter && descriptor.boolean(key) == true) ? nil : true
        }

        static func fields(_ current: Bool?) -> [Entry] {
            current == true ? [] : [(key, .boolean(true))]
        }
    }

    static func read(_ source: inout ByteReader, patterns: PSDPatterns.Reader = .init(), gray: GrayWorkingSpace? = nil,
                     resolution: Double = 72, nativeWriter: Bool = false, keepsEarlierLook: Bool = false,
                     onLoss: () -> Void = {}) throws -> LayerStyle {
        guard try source.u32() == 0 else { throw IOError.corrupt("unsupported PSD effects version") }
        let root = try PSDDescriptor.readVersioned(&source)
        var style = LayerStyle()
        style.usesCoverageDrawing = Drawing.current(root, nativeWriter: nativeWriter, keepsEarlierLook: keepsEarlierLook)
        style.isEnabled = root.boolean("masterFXSwitch") ?? true
        // The master percentage includes the document's print scale. Legacy exports
        // use 100% for pixel geometry at every resolution. Apply only a residual scale.
        let percent = root.scalar("Scl ") ?? 100
        let scale = percent == 100 ? 1 : clamp(percent / (resolution / 72 * 100), 0.01, 100)
        func length(_ descriptor: PSDDescriptor, _ key: String, fallback: Double) -> Double {
            let pixels = descriptor.pixels(key, resolution: resolution, onLoss: onLoss) ?? fallback
            let value = pixels * scale
            if !(0...300_000).contains(value) { onLoss() }
            return clamp(value, 0, 300_000)
        }
        // LayerStyle has one slot per effect. Keep the first editable instance, but protect
        // the source when rewriting it would drop other instances or unsupported effects.
        var remaining = root.itemCounts
        for key in ["Scl ", "masterFXSwitch", "numModifyingFX", Drawing.key] { remaining[key] = nil }
        func effect(_ key: String, multi: String? = nil) -> PSDDescriptor? {
            let single = remaining.removeValue(forKey: key) ?? 0
            let multiple = multi.flatMap { remaining.removeValue(forKey: $0) } ?? 0
            guard single + multiple > 0 else { return nil }
            let descriptor = multi.flatMap { root.objects($0).first } ?? root.objects(key).first ?? root.object(key)
            if single + multiple > 1 || descriptor == nil { onLoss() }
            return descriptor?.boolean("present") == false ? nil : descriptor
        }

        func color(_ d: PSDDescriptor, _ key: String, fallback: RGBA) -> RGBA {
            d.styleColor(key, gray: gray, onLoss: onLoss) ?? gray?.chromeColor(fallback) ?? fallback
        }

        if let d = effect("DrSh", multi: "dropShadowMulti") {
            var fx = DropShadowEffect()
            readPaint(d, into: &fx, onLoss: onLoss)
            fx.color = color(d, "Clr ", fallback: fx.color)
            fx.angle = d.angle("lagl") ?? fx.angle
            fx.useGlobalLight = d.boolean("uglg") ?? fx.useGlobalLight
            fx.distance = length(d, "Dstn", fallback: fx.distance)
            fx.spread = d.fraction("Ckmt") ?? fx.spread
            fx.size = length(d, "blur", fallback: fx.size)
            fx.contour = d.contour("TrnS", onLoss: onLoss) ?? fx.contour
            fx.antiAliased = d.boolean("AntA") ?? fx.antiAliased
            fx.noise = d.fraction("Nose") ?? fx.noise
            fx.layerKnocksOut = d.boolean("layerConceals") ?? fx.layerKnocksOut
            style.dropShadow = fx
        }
        if let d = effect("IrSh", multi: "innerShadowMulti") {
            var fx = InnerShadowEffect()
            readPaint(d, into: &fx, onLoss: onLoss)
            fx.color = color(d, "Clr ", fallback: fx.color)
            fx.angle = d.angle("lagl") ?? fx.angle
            fx.useGlobalLight = d.boolean("uglg") ?? fx.useGlobalLight
            fx.distance = length(d, "Dstn", fallback: fx.distance)
            fx.choke = d.fraction("Ckmt") ?? fx.choke
            fx.size = length(d, "blur", fallback: fx.size)
            fx.contour = d.contour("TrnS", onLoss: onLoss) ?? fx.contour
            fx.antiAliased = d.boolean("AntA") ?? fx.antiAliased
            fx.noise = d.fraction("Nose") ?? fx.noise
            style.innerShadow = fx
        }
        if let d = effect("OrGl") {
            var fx = OuterGlowEffect()
            fx.color = color(d, "Clr ", fallback: fx.color)
            readGlow(d, into: &fx, nativeWriter: nativeWriter, gray: gray, onLoss: onLoss)
            fx.size = length(d, "blur", fallback: fx.size)
            fx.spread = d.fraction("Ckmt") ?? fx.spread
            style.outerGlow = fx
        }
        if let d = effect("IrGl") {
            var fx = InnerGlowEffect()
            fx.color = color(d, "Clr ", fallback: fx.color)
            readGlow(d, into: &fx, nativeWriter: nativeWriter, gray: gray, onLoss: onLoss)
            fx.size = length(d, "blur", fallback: fx.size)
            fx.choke = d.fraction("Ckmt") ?? fx.choke
            fx.source = d.enumeration("glwS") == "SrcC" ? .center : .edge
            style.innerGlow = fx
        }
        if let d = effect("ebbl") {
            if d.boolean("useTexture") == true || d.boolean("useShape") == true { onLoss() }
            var fx = BevelEmbossEffect()
            fx.isEnabled = d.boolean("enab") ?? fx.isEnabled
            fx.style = choice(d.enumeration("bvlS"), from: bevelStyles) ?? fx.style
            fx.technique = choice(d.enumeration("bvlT"), from: bevelTechniques) ?? fx.technique
            fx.depth = d.scalar("srgR").map { clamp($0 / 100, 0.01, 10) } ?? fx.depth
            fx.direction = d.enumeration("bvlD") == "Out " ? .down : .up
            fx.size = length(d, "blur", fallback: fx.size)
            fx.soften = length(d, "Sftn", fallback: fx.soften)
            fx.angle = d.angle("lagl") ?? fx.angle
            fx.altitude = d.angle("Lald") ?? fx.altitude
            fx.useGlobalLight = d.boolean("uglg") ?? fx.useGlobalLight
            fx.glossContour = d.contour("TrnS", onLoss: onLoss) ?? fx.glossContour
            fx.antiAliased = d.boolean("antialiasGloss") ?? d.boolean("AntA") ?? fx.antiAliased
            fx.highlightMode = blend(d, "hglM", onLoss: onLoss) ?? fx.highlightMode
            fx.highlightColor = color(d, "hglC", fallback: fx.highlightColor)
            fx.highlightOpacity = d.fraction("hglO").map(Float.init) ?? fx.highlightOpacity
            fx.shadowMode = blend(d, "sdwM", onLoss: onLoss) ?? fx.shadowMode
            fx.shadowColor = color(d, "sdwC", fallback: fx.shadowColor)
            fx.shadowOpacity = d.fraction("sdwO").map(Float.init) ?? fx.shadowOpacity
            style.bevelEmboss = fx
        }
        if let d = effect("ChFX") {
            var fx = SatinEffect()
            readPaint(d, into: &fx, onLoss: onLoss)
            fx.color = color(d, "Clr ", fallback: fx.color)
            fx.angle = d.angle("lagl") ?? d.angle("Angl") ?? fx.angle
            fx.distance = length(d, "Dstn", fallback: fx.distance)
            fx.size = length(d, "blur", fallback: fx.size)
            fx.contour = d.contour("MpgS", onLoss: onLoss) ?? d.contour("TrnS", onLoss: onLoss) ?? fx.contour
            fx.antiAliased = d.boolean("AntA") ?? fx.antiAliased
            fx.invert = d.boolean("Invr") ?? fx.invert
            style.satin = fx
        }
        if let d = effect("SoFi", multi: "solidFillMulti") {
            var fx = ColorOverlayEffect()
            readPaint(d, into: &fx, onLoss: onLoss)
            fx.color = color(d, "Clr ", fallback: fx.color)
            style.colorOverlay = fx
        }
        let gradientEffect = effect("GrFl", multi: "gradientFillMulti")
        if let d = gradientEffect, let gradient = d.gradient(nativeWriter: nativeWriter, gray: gray, onLoss: onLoss) {
            var fx = GradientOverlayEffect()
            readPaint(d, into: &fx, onLoss: onLoss)
            fx.gradient = gradient
            if !d.hasCenteredGradient { onLoss() }
            fx.reverse = d.boolean("Rvrs") ?? fx.reverse
            fx.style = choice(d.enumeration("Type"), from: gradientStyles) ?? fx.style
            fx.usesPixelLine = Drawing.pixelLine(d, style: fx.style, nativeWriter: nativeWriter)
            fx.alignWithLayer = d.boolean("Algn") ?? fx.alignWithLayer
            fx.angle = d.angle("Angl") ?? fx.angle
            fx.scale = d.scalar("Scl ").map { clamp($0 / 100, 0.01, 100) } ?? fx.scale
            fx.dither = d.boolean("Dthr") ?? fx.dither
            style.gradientOverlay = fx
        }
        let patternEffect = effect("patternFill", multi: "patternFillMulti")
        if let d = patternEffect, let fill = patterns.fill(d, nativeWriter: nativeWriter, keepsEarlierLook: keepsEarlierLook, gray: gray) {
            var fx = PatternOverlayEffect(fill: fill)
            readPaint(d, into: &fx, onLoss: onLoss)
            if fx.isValid { style.patternOverlay = fx }
        }
        let strokeEffect = effect("FrFX", multi: "frameFXMulti")
        if let d = strokeEffect, d.enumeration("PntT") != "Ptrn" {
            var fx = StrokeEffect()
            readPaint(d, into: &fx, onLoss: onLoss)
            fx.color = color(d, "Clr ", fallback: fx.color)
            fx.size = length(d, "Sz  ", fallback: fx.size)
            fx.position = choice(d.enumeration("Styl"), from: strokePositions) ?? fx.position
            if d.enumeration("PntT") != "SClr" { fx.gradient = d.gradient(nativeWriter: nativeWriter, gray: gray, onLoss: onLoss) }
            if fx.gradient != nil, !d.hasDefaultStrokePlacement { onLoss() }
            fx.gradientStyle = choice(d.enumeration("Type"), from: gradientStyles) ?? fx.gradientStyle
            fx.gradientAngle = d.angle("Angl") ?? fx.gradientAngle
            if d.enumeration("PntT") != "GrFl" || fx.gradient != nil { style.stroke = fx }
        }
        if !remaining.isEmpty || (gradientEffect != nil && style.gradientOverlay == nil)
            || (patternEffect != nil && style.patternOverlay == nil) || (strokeEffect != nil && style.stroke == nil) {
            onLoss()
        }
        return style
    }

    static func write(_ style: LayerStyle, patternFields: [Entry]? = nil, resolution: Double = 72) -> Data {
        var entries: [Entry] = [percent("Scl ", resolution / 72), ("masterFXSwitch", .boolean(style.isEnabled))]
        entries += Drawing.fields(style.usesCoverageDrawing)
        func append(_ key: String, _ fields: [Entry]) {
            entries.append((key, .object(PSDDescriptor(type: key, entries: fields))))
        }

        if let fx = style.dropShadow {
            let fields = shadowFields(fx, angle: fx.angle, global: fx.useGlobalLight, distance: fx.distance,
                                      choke: fx.spread, size: fx.size, contour: fx.contour, aa: fx.antiAliased, noise: fx.noise)
            append("DrSh", fields + [("layerConceals", .boolean(fx.layerKnocksOut))])
        }
        if let fx = style.innerShadow {
            append("IrSh", shadowFields(fx, angle: fx.angle, global: fx.useGlobalLight, distance: fx.distance,
                                        choke: fx.choke, size: fx.size, contour: fx.contour, aa: fx.antiAliased, noise: fx.noise))
        }
        if let fx = style.outerGlow {
            append("OrGl", glowFields(fx, choke: fx.spread))
        }
        if let fx = style.innerGlow {
            append("IrGl", glowFields(fx, choke: fx.choke) + [
                ("glwS", .enumeration("IGSr", fx.source == .center ? "SrcC" : "SrcE"))
            ])
        }
        if let fx = style.bevelEmboss {
            append("ebbl", flags(fx.isEnabled) + [
                ("bvlS", .enumeration("BESl", bevelStyles[fx.style] ?? "InrB")),
                ("bvlT", .enumeration("bvlT", bevelTechniques[fx.technique] ?? "SfBL")),
                ("bvlD", .enumeration("BESs", fx.direction == .down ? "Out " : "In  ")),
                percent("srgR", fx.depth), pixels("blur", fx.size), pixels("Sftn", fx.soften),
                angle("lagl", fx.angle), angle("Lald", fx.altitude), ("uglg", .boolean(fx.useGlobalLight)),
                ("TrnS", fx.glossContour.descriptorValue), ("antialiasGloss", .boolean(fx.antiAliased)),
                mode("hglM", fx.highlightMode), color("hglC", fx.highlightColor), percent("hglO", Double(fx.highlightOpacity)),
                mode("sdwM", fx.shadowMode), color("sdwC", fx.shadowColor), percent("sdwO", Double(fx.shadowOpacity)),
                ("useShape", .boolean(false)), ("useTexture", .boolean(false))
            ])
        }
        if let fx = style.satin {
            append("ChFX", paintFields(fx) + [
                color("Clr ", fx.color), angle("lagl", fx.angle), pixels("Dstn", fx.distance), pixels("blur", fx.size),
                ("MpgS", fx.contour.descriptorValue), ("AntA", .boolean(fx.antiAliased)), ("Invr", .boolean(fx.invert))
            ])
        }
        if let fx = style.colorOverlay {
            append("SoFi", paintFields(fx) + [color("Clr ", fx.color)])
        }
        if let fx = style.gradientOverlay {
            append("GrFl", paintFields(fx) + gradientFields(fx.gradient, style: fx.style, angle: fx.angle,
                                                            align: fx.alignWithLayer, scale: fx.scale,
                                                            reverse: fx.reverse, dither: fx.dither, overlay: true,
                                                            pixelLine: fx.usesPixelLine == true))
        }
        if let fx = style.patternOverlay, let patternFields {
            append("patternFill", paintFields(fx) + patternFields)
        }
        if let fx = style.stroke {
            var fields = paintFields(fx) + [
                ("Styl", .enumeration("FStl", strokePositions[fx.position] ?? "OutF")),
                pixels("Sz  ", fx.size), color("Clr ", fx.color), ("overprint", .boolean(false))
            ]
            if let gradient = fx.gradient {
                fields.append(("PntT", .enumeration("FrFl", "GrFl")))
                fields += gradientFields(gradient, style: fx.gradientStyle, angle: fx.gradientAngle)
            } else {
                fields.append(("PntT", .enumeration("FrFl", "SClr")))
            }
            append("FrFX", fields)
        }
        let enabledCount = entries.reduce(into: 0) { count, entry in
            if case .object(let effect) = entry.1, effect.boolean("enab") == true { count += 1 }
        }
        entries.append(("numModifyingFX", .number(Double(enabledCount))))
        var data = Data(count: 4) // Object effects version 0.
        data.append(PSDDescriptor(type: "null", entries: entries).versionedBytes())
        return data
    }

    private static func choice<T>(_ id: String?, from ids: [T: String]) -> T? {
        ids.first { $0.value == id }?.key
    }

    private static func blend(_ descriptor: PSDDescriptor, _ key: String, onLoss: () -> Void) -> BlendMode? {
        guard descriptor.itemCounts[key] != nil else { return nil }
        guard let id = descriptor.enumeration(key) else { onLoss(); return nil }
        if let index = blendIDs.firstIndex(of: id) { return PSDStructure.blendModes[PSDStructure.keys[index]] }
        if id == "Sbtr" { return .subtract }
        if let mode = PSDStructure.blendModes[id] ?? BlendMode(rawValue: id) { return mode }
        onLoss()
        return nil
    }

    private static func mode(_ key: String, _ mode: BlendMode) -> Entry {
        (key, .enumeration("BlnM", blendIDs[Int(mode.shaderIndex)]))
    }

    private static func flags(_ enabled: Bool) -> [Entry] {
        [("enab", .boolean(enabled)), ("present", .boolean(true)), ("showInDialog", .boolean(true))]
    }

    private static func percent(_ key: String, _ value: Double) -> Entry { (key, .unit("#Prc", value * 100)) }
    private static func angle(_ key: String, _ value: Double) -> Entry { (key, .unit("#Ang", value)) }
    private static func pixels(_ key: String, _ value: Double) -> Entry { (key, .unit("#Pxl", value)) }
    private static func color(_ key: String, _ value: RGBA) -> Entry { (key, .object(PSDAdjustments.rgbDescriptor(value))) }

    private static func readPaint<T: EffectPaint>(_ d: PSDDescriptor, into fx: inout T, onLoss: () -> Void) {
        fx.isEnabled = d.boolean("enab") ?? fx.isEnabled
        fx.blendMode = blend(d, "Md  ", onLoss: onLoss) ?? fx.blendMode
        fx.opacity = d.fraction("Opct").map(Float.init) ?? fx.opacity
    }

    private static func paintFields(_ fx: some EffectPaint) -> [Entry] {
        flags(fx.isEnabled) + [mode("Md  ", fx.blendMode), percent("Opct", Double(fx.opacity))]
    }

    private static func shadowFields(_ fx: some EffectColor, angle degrees: Double, global: Bool, distance: Double,
                                     choke: Double, size: Double, contour: EffectContour, aa: Bool, noise: Double) -> [Entry] {
        paintFields(fx) + [
            color("Clr ", fx.color), angle("lagl", degrees), ("uglg", .boolean(global)),
            pixels("Dstn", distance), pixels("Ckmt", choke * 100), pixels("blur", size),
            ("TrnS", contour.descriptorValue), ("AntA", .boolean(aa)), percent("Nose", noise)
        ]
    }

    private static func readGlow<T: EffectGlow>(_ d: PSDDescriptor, into fx: inout T, nativeWriter: Bool,
                                                gray: GrayWorkingSpace?, onLoss: () -> Void) {
        readPaint(d, into: &fx, onLoss: onLoss)
        fx.gradient = d.gradient(nativeWriter: nativeWriter, gray: gray, onLoss: onLoss)
        fx.technique = d.enumeration("GlwT") == "PrBL" ? .precise : .softer
        fx.contour = d.contour("TrnS", onLoss: onLoss) ?? fx.contour
        fx.antiAliased = d.boolean("AntA") ?? fx.antiAliased
        fx.noise = d.fraction("Nose") ?? fx.noise
        fx.range = d.fraction("Inpr") ?? fx.range
        fx.jitter = d.fraction("ShdN") ?? fx.jitter
    }

    private static func glowFields(_ fx: some EffectGlow, choke: Double) -> [Entry] {
        var fields = paintFields(fx) + [
            ("GlwT", .enumeration("BETE", fx.technique == .precise ? "PrBL" : "SfBL")),
            pixels("Ckmt", choke * 100), pixels("blur", fx.size),
            ("TrnS", fx.contour.descriptorValue), ("AntA", .boolean(fx.antiAliased)),
            percent("Nose", fx.noise), percent("Inpr", fx.range), percent("ShdN", fx.jitter)
        ]
        // PSD selects solid versus gradient glow from the presence of Clr or Grad.
        if let gradient = fx.gradient {
            fields.append(("Grad", gradient.descriptorValue))
            fields += gradient.methodFields()
        } else { fields.append(color("Clr ", fx.color)) }
        return fields
    }

    static func gradientFill(_ descriptor: PSDDescriptor, nativeWriter: Bool = false, keepsEarlierLook: Bool = false,
                             gray: GrayWorkingSpace? = nil, onLoss: () -> Void) -> GradientFill? {
        guard let gradient = descriptor.gradient(nativeWriter: nativeWriter, gray: gray, onLoss: onLoss) else { return nil }
        let styleID = descriptor.enumeration("Type")
        guard styleID == nil || choice(styleID, from: gradientStyles) != nil else { return nil }
        let style = choice(styleID, from: gradientStyles) ?? .linear
        let offset = descriptor.object("Ofst")
        let reflected = style == .angle && (descriptor.boolean("chromaReflectedAngle") ?? false)
        var fill = GradientFill(gradient: gradient, style: style,
                                angle: descriptor.angle("Angl") ?? 0,
                                scale: (descriptor.scalar("Scl ") ?? 100) / 100,
                                reverse: (descriptor.boolean("Rvrs") ?? false) != reflected,
                                dither: descriptor.boolean("Dthr") ?? false,
                                offset: SIMD2(offset?.scalar("Hrzn") ?? 0, offset?.scalar("Vrtc") ?? 0) / 100,
                                alignWithLayer: descriptor.boolean("Algn") ?? true)
        fill.usesCoverageDrawing = Drawing.current(descriptor, nativeWriter: nativeWriter, keepsEarlierLook: keepsEarlierLook)
        fill.usesPixelLine = Drawing.pixelLine(descriptor, style: style, nativeWriter: nativeWriter)
        fill.reflectedAngle = style == .angle && (reflected == keepsEarlierLook)
        return fill.isValid ? fill : nil
    }

    static func writeGradientFill(_ fill: GradientFill) -> Data {
        let reflected = fill.style == .angle && !fill.reflectedAngle
        var fields = gradientFields(fill.gradient, style: fill.style, angle: fill.angle, align: fill.alignWithLayer,
                                    scale: fill.scale, reverse: fill.reverse != reflected, dither: fill.dither,
                                    displacement: fill.offset, pixelLine: fill.usesPixelLine == true)
        fields += Drawing.fields(fill.usesCoverageDrawing)
        if reflected { fields.append(("chromaReflectedAngle", .boolean(true))) }
        return PSDDescriptor(type: "null", entries: fields).versionedBytes()
    }

    private static func gradientFields(_ gradient: Gradient, style: GradientStyle, angle degrees: Double,
                                       align: Bool = true, scale: Double = 1, reverse: Bool = false,
                                       dither: Bool = false, displacement: SIMD2<Double> = .zero,
                                       overlay: Bool = false, pixelLine: Bool = false) -> [Entry] {
        let offset = PSDDescriptor(type: "Pnt ", entries: [percent("Hrzn", displacement.x), percent("Vrtc", displacement.y)])
        var fields: [Entry] = [("Grad", gradient.descriptorValue), ("Type", .enumeration("GrdT", gradientStyles[style] ?? "Lnr ")),
                               angle("Angl", degrees), percent("Scl ", scale), ("Algn", .boolean(align)),
                               ("Rvrs", .boolean(reverse)), ("Dthr", .boolean(dither)), ("Ofst", .object(offset))]
        if style == .linear, pixelLine { fields.append((Drawing.lineKey, .boolean(true))) }
        return fields + gradient.methodFields(overlay: overlay)
    }
}

extension PSDDescriptor {
    fileprivate var hasDefaultStrokePlacement: Bool {
        guard hasCenteredGradient else { return false }
        return entries.allSatisfy { key, value in
            switch (key, value) {
            case ("Scl ", .unit("#Prc", 100)), ("Scl ", .number(100)),
                 ("Algn", .boolean(true)), ("Rvrs", .boolean(false)), ("Dthr", .boolean(false)): true
            case ("Scl ", _), ("Algn", _), ("Rvrs", _), ("Dthr", _): false
            default: true
            }
        }
    }

    // Fill layers carry a displacement. Effect gradients always draw centered.
    var hasCenteredGradient: Bool {
        guard let offset = object("Ofst") else { return itemCounts["Ofst"] == nil }
        return offset.entries.allSatisfy { key, _ in
            (key == "Hrzn" || key == "Vrtc") && offset.scalar(key) == 0
        }
    }
}

private protocol EffectPaint {
    var isEnabled: Bool { get set }
    var blendMode: BlendMode { get set }
    var opacity: Float { get set }
}

private protocol EffectColor: EffectPaint { var color: RGBA { get set } }

private protocol EffectGlow: EffectColor {
    var gradient: Gradient? { get set }
    var technique: GlowTechnique { get set }
    var size: Double { get set }
    var contour: EffectContour { get set }
    var antiAliased: Bool { get set }
    var noise: Double { get set }
    var range: Double { get set }
    var jitter: Double { get set }
}

extension DropShadowEffect: EffectColor {}
extension InnerShadowEffect: EffectColor {}
extension OuterGlowEffect: EffectGlow {}
extension InnerGlowEffect: EffectGlow {}
extension SatinEffect: EffectColor {}
extension ColorOverlayEffect: EffectColor {}
extension GradientOverlayEffect: EffectPaint {}
extension PatternOverlayEffect: EffectPaint {}
extension StrokeEffect: EffectColor {}
