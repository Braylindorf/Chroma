import ChromaCore

/// Legacy binary PSD layer effects, superseded by descriptors.
enum PSDLegacyEffects {
    static func read(_ source: inout ByteReader, gray: GrayWorkingSpace? = nil,
                     onLoss: () -> Void = {}) throws -> LayerStyle {
        guard try source.u16() == 0 else { throw IOError.corrupt("unsupported PSD legacy effects version") }
        let count = try source.u16()
        var style = LayerStyle()
        func mode(_ source: inout ByteReader) throws -> BlendMode? {
            guard try source.tag() == "8BIM" else { throw IOError.corrupt("invalid PSD legacy effect blend signature") }
            guard let mode = try PSDStructure.blendModes[source.tag()] else { onLoss(); return nil }
            return mode
        }

        for _ in 0..<count {
            guard try source.tag() == "8BIM" else { throw IOError.corrupt("invalid PSD legacy effect signature") }
            let key = try source.tag()
            var effect = try source.section(source.u32())
            let version = try effect.u32()
            guard version == 0 || version == 2 else { onLoss(); continue }

            // Version 2 appends native colors after the effect settings. Use the
            // compatibility color for display if the native space is unsupported.
            func readColor(_ source: inout ByteReader, nativeOffset: Int) throws -> RGBA? {
                let fallback = try PSDAdjustments.color10(&source, gray: gray)
                if version == 2 {
                    guard source.remaining >= nativeOffset + 10 else { onLoss(); return fallback }
                    var native = source
                    try native.skip(nativeOffset)
                    if let value = try PSDAdjustments.color10(&native, gray: gray) { return value }
                    onLoss()
                }
                if fallback == nil { onLoss() }
                return fallback
            }

            switch key {
            case "cmnS":
                style.isEnabled = try effect.u8() != 0
            case "dsdw", "isdw":
                let size = try fixed(&effect)
                try effect.skip(4) // Legacy intensity does not map to modern spread or choke.
                let angle = try fixed(&effect)
                let distance = try fixed(&effect)
                let color = try readColor(&effect, nativeOffset: 11) ?? .black
                let blend = try mode(&effect) ?? .multiply
                let enabled = try effect.u8() != 0
                let global = try effect.u8() != 0
                let opacity = try percent(&effect)
                if key == "dsdw", style.dropShadow == nil {
                    var fx = DropShadowEffect()
                    (fx.size, fx.angle, fx.distance, fx.color, fx.blendMode) = (size, angle, distance, color, blend)
                    (fx.isEnabled, fx.useGlobalLight, fx.opacity) = (enabled, global, opacity)
                    style.dropShadow = fx
                } else if key == "isdw", style.innerShadow == nil {
                    var fx = InnerShadowEffect()
                    (fx.size, fx.angle, fx.distance, fx.color, fx.blendMode) = (size, angle, distance, color, blend)
                    (fx.isEnabled, fx.useGlobalLight, fx.opacity) = (enabled, global, opacity)
                    style.innerShadow = fx
                }
            case "oglw", "iglw":
                let size = try fixed(&effect)
                try effect.skip(4)
                let color = try readColor(&effect, nativeOffset: key == "iglw" ? 11 : 10)
                let blend = try mode(&effect)
                let enabled = try effect.u8() != 0
                let opacity = try percent(&effect)
                if key == "oglw", style.outerGlow == nil {
                    var fx = OuterGlowEffect()
                    (fx.size, fx.isEnabled, fx.opacity) = (size, enabled, opacity)
                    fx.color = color ?? gray?.chromeColor(fx.color) ?? fx.color
                    fx.blendMode = blend ?? fx.blendMode
                    style.outerGlow = fx
                } else if key == "iglw", style.innerGlow == nil {
                    var fx = InnerGlowEffect()
                    (fx.size, fx.isEnabled, fx.opacity) = (size, enabled, opacity)
                    fx.color = color ?? gray?.chromeColor(fx.color) ?? fx.color
                    fx.blendMode = blend ?? fx.blendMode
                    if effect.remaining == 11 || effect.remaining == 1 { fx.source = try effect.u8() == 0 ? .edge : .center }
                    style.innerGlow = fx
                }
            case "bevl":
                guard style.bevelEmboss == nil else { continue }
                var fx = BevelEmbossEffect()
                fx.angle = try fixed(&effect)
                fx.depth = try fixed(&effect)
                fx.size = try fixed(&effect)
                fx.highlightMode = try mode(&effect) ?? fx.highlightMode
                fx.shadowMode = try mode(&effect) ?? fx.shadowMode
                fx.highlightColor = try readColor(&effect, nativeOffset: 16) ?? gray?.chromeColor(fx.highlightColor) ?? fx.highlightColor
                fx.shadowColor = try readColor(&effect, nativeOffset: 16) ?? gray?.chromeColor(fx.shadowColor) ?? fx.shadowColor
                let styles: [BevelStyle] = [.outerBevel, .innerBevel, .emboss, .pillowEmboss, .strokeEmboss]
                let index = Int(try effect.u8()) - 1
                if styles.indices.contains(index) { fx.style = styles[index] }
                fx.highlightOpacity = try percent(&effect)
                fx.shadowOpacity = try percent(&effect)
                fx.isEnabled = try effect.u8() != 0
                fx.useGlobalLight = try effect.u8() != 0
                fx.direction = try effect.u8() == 0 ? .up : .down
                style.bevelEmboss = fx
            case "sofi":
                guard style.colorOverlay == nil else { continue }
                var fx = ColorOverlayEffect()
                fx.blendMode = try mode(&effect) ?? fx.blendMode
                fx.color = try readColor(&effect, nativeOffset: 2) ?? fx.color
                fx.opacity = try percent(&effect)
                fx.isEnabled = try effect.u8() != 0
                style.colorOverlay = fx
            default: onLoss()
            }
        }
        return style
    }

    private static func fixed(_ source: inout ByteReader) throws -> Double { Double(try source.i32()) / 65_536 }
    private static func percent(_ source: inout ByteReader) throws -> Float { Float(try source.u8()) / 255 }
}
