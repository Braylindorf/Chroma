import ChromaCore
import Foundation

extension PSDDescriptor {
    func fraction(_ key: String) -> Double? { scalar(key).map { clamp($0 / 100, 0, 1) } }
    func pixels(_ key: String, resolution: Double, onLoss: () -> Void) -> Double? {
        guard let field = entries.first(where: { $0.0 == key }) else { return nil }
        guard let value = scalar(key) else { onLoss(); return nil }
        guard case .unit(let unit, _) = field.1 else { return value }
        switch unit {
        case "#Pxl": return value
        case "#Pnt": return value * resolution / 72
        case "#Mlm": return value * resolution / 25.4
        case "RrCm": return value * resolution / 2.54
        case "RrIn": return value * resolution
        case "RrPi": return value * resolution / 6
        default: onLoss(); return value
        }
    }
    func angle(_ key: String) -> Double? {
        scalar(key).map { abs($0) <= 360 ? $0 : $0.truncatingRemainder(dividingBy: 360) }
    }

    // The descriptor stores black ink as a percentage of the file's gray codes.
    // Binary color records instead count up from black in ten-thousandths.
    var grayColor: RGBA? {
        guard type == "Grsc" || type == "GRYC", let ink = scalar("Gry ") else { return nil }
        return RGBA(white: Float(clamp(1 - ink / 100, 0, 1)))
    }

    /// Optional paint may be absent. An explicit color must survive conversion to the writer's RGB.
    func styleColor(_ key: String, gray: GrayWorkingSpace?, onLoss: () -> Void) -> RGBA? {
        guard let d = object(key) else {
            if itemCounts[key] != nil { onLoss() }
            return nil
        }
        if let color = d.grayColor {
            // The source gray space cannot be retained in an RGB descriptor.
            onLoss()
            return color
        }
        if d.type == "RGBC" {
            let normalized = d.entries.contains { ["redFloat", "greenFloat", "blueFloat"].contains($0.0) }
            let keys = normalized ? ("redFloat", "greenFloat", "blueFloat") : ("Rd  ", "Grn ", "Bl  ")
            if let r = d.scalar(keys.0), let g = d.scalar(keys.1), let b = d.scalar(keys.2) {
                let scale = normalized ? 1.0 : 255.0
                if min(r, g, b) < 0 || max(r, g, b) > scale { onLoss() }
                let color = RGBA(r: Float(clamp(r / scale, 0, 1)), g: Float(clamp(g / scale, 0, 1)),
                                 b: Float(clamp(b / scale, 0, 1)))
                return gray?.chromeColor(color) ?? color
            }
        }
        onLoss()
        return nil
    }

    func contour(_ key: String, onLoss: () -> Void) -> EffectContour? {
        guard let descriptor = object(key) else {
            if itemCounts[key] != nil { onLoss() }
            return nil
        }
        // Names can be localized or retained after a preset is edited.
        let curve = descriptor.objects("Crv ")
        let points = curve.compactMap { point -> ContourPoint? in
            guard let x = point.scalar("Hrzn"), let y = point.scalar("Vrtc") else { return nil }
            return ContourPoint(x: x, y: y)
        }
        if points.count == descriptor.itemCounts["Crv "],
           !curve.contains(where: { $0.itemCounts["Cnty"] != nil && $0.boolean("Cnty") != false }),
           let preset = EffectContour.match(points) { return preset }

        onLoss()
        guard points.count > 1 else {
            let name = descriptor.text("Nm  ")?.lowercased().filter(\.isLetter)
            return EffectContour.allCases.first { $0.rawValue.lowercased() == name } ?? .linear
        }
        let sorted = points.sorted { $0.x < $1.x }
        let samples = (0...32).map { Double($0) * 255 / 32 }
        let target = samples.map { ContourPoint.sample(sorted, at: $0) }
        func error(_ contour: EffectContour) -> Double {
            zip(samples, target).reduce(0) { sum, entry in
                let delta = ContourPoint.sample(contour.points, at: entry.0) - entry.1
                return sum + delta * delta
            }
        }
        return EffectContour.allCases.min { error($0) < error($1) }
    }

    /// Newly decoded shapes can have a more faithful raster than our fill sampler.
    func canRenderShapeFill(bounds: IntRect, outline: IntRect, patternReference: SIMD2<Double>?) -> Bool {
        if let gradient = object("Grad") {
            // Promoting a cached shape also replaces its geometry and dither.
            // Keep diagonal linear gradients and unverified offsets cached.
            let method = enumeration("gradientsInterpolationMethod") ?? enumeration("gs99") ?? "Gcls"
            if gradient.scalar("Intr") != 0 || method != "Gcls" {
                guard gradient.objects("Clrs").count == 2 else { return false }
                let style = enumeration("Type") ?? "Lnr "
                switch style {
                case "Lnr ":
                    guard (angle("Angl") ?? 0).truncatingRemainder(dividingBy: 90) == 0,
                          boolean("Dthr") != true else { return false }
                case "Angl", "Rdl ", "Rflc", "Dmnd":
                    if style == "Dmnd", boolean("Dthr") == true { return false }
                    guard hasCenteredGradient else { return false }
                default: return false
                }
            }
            let fields = ["Grad", "Type", "Angl", "Scl ", "Algn", "Rvrs", "Dthr", "Ofst", "chromaReflectedAngle", "chromaEarlierDrawing",
                          "gradientsInterpolationMethod", "gs99", PSDEffects.Drawing.lineKey]
            return entries.allSatisfy { fields.contains($0.0) }
                && gradient.entries.allSatisfy { ["Nm  ", "GrdF", "Intr", "Clrs", "Trns"].contains($0.0) }
                && gradient.objects("Clrs").allSatisfy { ($0.enumeration("Type") ?? "UsrS") == "UsrS" }
        }
        // Keep a cached shape when its linked origin is unknown or its phase can round differently.
        let fields = ["Ptrn", "Algn", "Scl ", "Angl", "phase", "chromaPatternGeometry", "chromaEarlierDrawing"]
        guard entries.allSatisfy({ fields.contains($0.0) }) else { return false }
        if boolean("Algn") != false {
            if let point = patternReference {
                guard point.x == point.x.rounded(), point.y == point.y.rounded() else { return false }
            } else if bounds.origin != .zero || outline.origin != .zero { return false }
        }
        guard let phase = object("phase") else { return true }
        return ["Hrzn", "Vrtc"].allSatisfy {
            let value = phase.scalar($0) ?? 0
            return value == value.rounded()
        }
    }

    var hasTransparentGradient: Bool {
        guard let grad = object("Grad") else { return false }
        return grad.objects("Trns").contains { ($0.fraction("Opct") ?? 1) < 1 }
    }

    func gradient(nativeWriter: Bool = false, gray: GrayWorkingSpace? = nil, onLoss: () -> Void) -> Gradient? {
        guard let descriptor = object("Grad") else {
            if itemCounts["Grad"] != nil { onLoss() }
            return nil
        }
        if descriptor.itemCounts["GrdF"] != nil, descriptor.enumeration("GrdF") != "CstS" {
            onLoss()
            return nil
        }
        var ramp = Gradient(name: descriptor.text("Nm  ") ?? "Custom", stops: [])
        let methods = entries.filter { $0.0 == "gradientsInterpolationMethod" || $0.0 == "gs99" }
        if let field = methods.first {
            ramp.interpolation = enumeration(field.0).flatMap(Gradient.Interpolation.init(psdID:))
            if ramp.interpolation == nil || methods.count > 1 { onLoss() }
            if ramp.interpolation == .classic { ramp.interpolation = nil }
        }
        // Only a complete writer signature identifies the legacy midpoint order.
        let legacy = nativeWriter && methods.isEmpty && descriptor.isLegacyRamp
        if descriptor.itemCounts["Intr"] != nil {
            let amount = descriptor.scalar("Intr") ?? -1
            if !(0...4096).contains(amount) { onLoss() }
            else if !legacy && amount > 0 { ramp.smoothness = amount / 4096 }
        }
        var colors = descriptor.objects("Clrs").compactMap { stop -> Gradient.Stop? in
            guard let color = stop.styleColor("Clr ", gray: gray, onLoss: onLoss),
                  let location = stop.scalar("Lctn") else { return nil }
            return Gradient.Stop(location: Float(clamp(location / 4096, 0, 1)), color: color,
                                 midpoint: Float(stop.fraction("Mdpn") ?? 0.5))
        }.sorted { $0.location < $1.location }
        var alphas = descriptor.objects("Trns").compactMap { stop -> Gradient.Stop? in
            guard let location = stop.scalar("Lctn"), let opacity = stop.fraction("Opct") else { return nil }
            return Gradient.Stop(location: Float(clamp(location / 4096, 0, 1)),
                                 color: RGBA(white: 0, a: Float(opacity)), midpoint: Float(stop.fraction("Mdpn") ?? 0.5))
        }.sorted { $0.location < $1.location }
        // PSD attaches a segment's midpoint to its ending stop. The model stores
        // it on the starting stop. Keep the unused boundary value for export.
        func shiftMidpoints(_ track: inout [Gradient.Stop]) {
            guard !legacy, let first = track.first else { return }
            for i in track.indices.dropLast() { track[i].midpoint = track[i + 1].midpoint }
            track[track.count - 1].midpoint = first.midpoint
        }
        shiftMidpoints(&colors)
        shiftMidpoints(&alphas)
        // Compare before merging the two tracks. Both non-object list items
        // and stops missing a readable value or location disappear during decoding.
        let counts = descriptor.itemCounts
        if colors.count != counts["Clrs", default: 0] || alphas.count != counts["Trns", default: 0] { onLoss() }
        guard !colors.isEmpty else { onLoss(); return nil }
        ramp.stops = colors
        guard !alphas.isEmpty else { return ramp }

        if colors.count == alphas.count, zip(colors, alphas).allSatisfy({
            $0.location == $1.location && $0.midpoint == $1.midpoint
        }) {
            ramp.stops = zip(colors, alphas).map { color, alpha in
                Gradient.Stop(location: color.location, color: color.color.withAlpha(alpha.color.a), midpoint: color.midpoint)
            }
            return ramp
        }
        // A constant opacity needs no extra knots. Splitting a smooth segment at
        // an opacity stop would change the color interpolation on both sides.
        if alphas.count == 2, alphas[0].color.a == alphas[1].color.a,
           let first = colors.first, let last = colors.last,
           alphas[0].location <= first.location, alphas[1].location >= last.location {
            if alphas[0].location < first.location {
                ramp.stops.insert(.init(location: alphas[0].location, color: first.color), at: 0)
            }
            if alphas[1].location > last.location {
                ramp.stops.append(.init(location: alphas[1].location, color: last.color))
            }
            for i in ramp.stops.indices { ramp.stops[i].color.a = alphas[0].color.a }
            return ramp
        }
        if ramp.smoothness != nil || (ramp.interpolation ?? .classic) != .classic { onLoss() }

        // Preserve the bends in both interpolation tracks when the PSD stores them separately.
        var rgb = GradientTrack(stops: colors)
        var opacity = GradientTrack(stops: alphas)
        let locations = Set(rgb.breakpoints).union(opacity.breakpoints).sorted()
        var stops: [Gradient.Stop] = []
        for location in locations {
            // Emit every coincident stop in order. The other track holds its last
            // value at this location once it runs out of coincident stops.
            repeat {
                let color = rgb.sample(at: location).withAlpha(opacity.sample(at: location).a)
                stops.append(Gradient.Stop(location: location, color: color))
            } while rgb.hasNext(at: location) || opacity.hasNext(at: location)
        }
        ramp.stops = stops
        return ramp
    }

    private var isLegacyRamp: Bool {
        guard type == "Grdn", entries.map(\.0) == ["Nm  ", "GrdF", "Intr", "Clrs", "Trns"],
              case .text(let name) = entries[0].1, name.last == "\0",
              case .enumeration("GrdF", "CstS") = entries[1].1, case .number(4096) = entries[2].1 else { return false }
        let colors = objects("Clrs"), alphas = objects("Trns")
        guard !colors.isEmpty, colors.count == alphas.count,
              colors.count == itemCounts["Clrs"], alphas.count == itemCounts["Trns"] else { return false }
        for (color, alpha) in zip(colors, alphas) {
            guard color.type == "Clrt", color.entries.map(\.0) == ["Lctn", "Mdpn", "Clr ", "Type"],
                  case .enumeration("Clry", "UsrS") = color.entries[3].1,
                  let rgb = color.object("Clr "), rgb.type == "RGBC", rgb.entries.map(\.0) == ["Rd  ", "Grn ", "Bl  "],
                  alpha.type == "TrnS", alpha.entries.map(\.0) == ["Lctn", "Mdpn", "Opct"],
                  case .unit("#Prc", _) = alpha.entries[2].1,
                  color.scalar("Lctn") == alpha.scalar("Lctn"), color.scalar("Mdpn") == alpha.scalar("Mdpn")
            else { return false }
        }
        return true
    }
}

private struct GradientTrack {
    let stops: [Gradient.Stop]
    private var index = 0

    init(stops: [Gradient.Stop]) { self.stops = stops }

    var breakpoints: [Float] {
        stops.map(\.location) + zip(stops, stops.dropFirst()).compactMap { left, right in
            guard left.midpoint != 0.5 else { return nil }
            return left.location + clamp(left.midpoint, 0.01, 0.99) * (right.location - left.location)
        }
    }

    func hasNext(at location: Float) -> Bool {
        index < stops.count && stops[index].location == location
    }

    mutating func sample(at location: Float) -> RGBA {
        if hasNext(at: location) {
            defer { index += 1 }
            return stops[index].color
        }
        guard index > 0 else { return stops[0].color }
        let left = stops[index - 1]
        guard location > left.location, index < stops.count else { return left.color }
        let right = stops[index]
        let t = (location - left.location) / (right.location - left.location)
        let midpoint = clamp(left.midpoint, 0.01, 0.99)
        let u = t < midpoint ? 0.5 * t / midpoint : 0.5 + 0.5 * (t - midpoint) / (1 - midpoint)
        return RGBA(left.color.simd + (right.color.simd - left.color.simd) * u)
    }
}

private extension Gradient.Interpolation {
    init?(psdID: String) {
        switch psdID {
        case "Gcls": self = .classic
        case "Lnr ": self = .linear
        case "Perc": self = .perceptual
        case "Smoo": self = .smooth
        default: return nil
        }
    }

    var psdID: String {
        switch self {
        case .classic: "Gcls"
        case .linear: "Lnr "
        case .perceptual: "Perc"
        case .smooth: "Smoo"
        }
    }
}

extension Gradient {
    func methodFields(overlay: Bool = false) -> [PSDEffects.Entry] {
        // Mark imported classic ramps explicitly so full smoothness cannot be
        // mistaken for the linear legacy layout when this file is reopened.
        return [(overlay ? "gs99" : "gradientsInterpolationMethod",
                 .enumeration("gradientInterpolationMethodType", (interpolation ?? .classic).psdID))]
    }

    var needsSmoothCache: Bool {
        interpolation == .smooth && (stops.count != 2 || stops[0].midpoint != 0.5
            || stops[0].color.a != stops[1].color.a)
    }

    var descriptorValue: PSDDescriptor.Value {
        let sorted = stops.isEmpty ? Gradient.blackWhite.stops : stops.sorted { $0.location < $1.location }
        func fields(_ index: Int) -> [PSDEffects.Entry] {
            let previous = index == 0 ? sorted.count - 1 : index - 1
            return [("Lctn", .number(Double((RasterIO.unit(sorted[index].location) * 4096).rounded()))),
                    ("Mdpn", .number(Double((RasterIO.unit(sorted[previous].midpoint) * 100).rounded())))]
        }
        let colors: [PSDDescriptor.Value] = sorted.enumerated().map { index, stop in
            .object(PSDDescriptor(type: "Clrt", entries: fields(index) + [
                ("Clr ", .object(PSDAdjustments.rgbDescriptor(stop.color))), ("Type", .enumeration("Clry", "UsrS"))
            ]))
        }
        let alphas: [PSDDescriptor.Value] = sorted.enumerated().map { index, stop in
            .object(PSDDescriptor(type: "TrnS", entries: fields(index) + [
                ("Opct", .unit("#Prc", Double(RasterIO.unit(stop.color.a)) * 100))
            ]))
        }
        return .object(PSDDescriptor(type: "Grdn", entries: [
            ("Nm  ", .text(name)), ("GrdF", .enumeration("GrdF", "CstS")), ("Intr", .double((smoothness ?? 0) * 4096)),
            ("Clrs", .list(colors)), ("Trns", .list(alphas))
        ]))
    }
}

private struct ContourPoint: Equatable {
    let x: Double
    let y: Double

    static func sample(_ points: [ContourPoint], at x: Double) -> Double {
        var low = 0
        var high = points.count
        while low < high {
            let middle = (low + high) / 2
            if points[middle].x <= x { low = middle + 1 } else { high = middle }
        }
        if low == 0 { return points[0].y }
        let left = points[low - 1]
        if low == points.count { return left.y }
        let right = points[low]
        return left.y + (right.y - left.y) * (x - left.x) / (right.x - left.x)
    }
}

extension EffectContour {
    fileprivate static func match(_ points: [ContourPoint]) -> EffectContour? {
        // Gaussian has two known encodings. Accept only those exact sequences.
        let legacyGaussian = [(0, 0), (32, 8), (64, 40), (96, 100), (128, 168), (160, 208),
                              (192, 236), (224, 248), (255, 255)]
        if points == gaussian.points || points == legacyGaussian.map({ ContourPoint(x: Double($0.0), y: Double($0.1)) }) {
            return .gaussian
        }
        var best: EffectContour?
        var bestError = Double.infinity
        candidates: for preset in allCases where preset != .gaussian {
            let reference = preset.points
            guard points.count == reference.count, points.first == reference.first,
                  points.last == reference.last else { continue }
            var error = 0.0
            for (a, b) in zip(points, reference) {
                let dx = a.x - b.x, dy = a.y - b.y
                guard abs(dx) <= 2, abs(dy) <= 2 else { continue candidates }
                error += dx * dx + dy * dy
            }
            if error < bestError {
                best = preset
                bestError = error
            }
        }
        return best
    }

    /// Sampled in PSD's 0...255 contour coordinates. Chroma exposes these presets
    /// as identifiers, so custom curves are matched to the closest preset on import.
    fileprivate var points: [ContourPoint] {
        let coordinates: [(Double, Double)] = switch self {
        case .linear: [(0, 0), (255, 255)]
        case .cone: [(0, 0), (128, 255), (255, 0)]
        case .coneInverted: [(0, 255), (128, 0), (255, 255)]
        case .cove: [(0, 0), (8, 128), (80, 180), (128, 255), (255, 255)]
        case .gaussian: [(0, 0), (32, 7), (64, 38), (96, 101), (128, 166), (159, 209),
                         (191, 235), (223, 248), (255, 255)]
        case .halfRound: [(0, 0), (32, 75), (88, 168), (192, 240), (255, 255)]
        case .ring: [(0, 0), (32, 112), (64, 236), (96, 240), (128, 140), (160, 32),
                     (192, 8), (224, 100), (255, 255)]
        case .rollingSlope: [(0, 255), (52, 100), (96, 108), (180, 152), (255, 0)]
        case .sawtooth: [(0, 0), (64, 128), (128, 0), (192, 128), (255, 0)]
        }
        return coordinates.map { ContourPoint(x: $0.0, y: $0.1) }
    }

    var descriptorValue: PSDDescriptor.Value {
        let name: String = switch self {
        case .coneInverted: "Cone - Inverted"
        case .cove: "Cove - Shallow"
        case .halfRound: "Half Round"
        case .rollingSlope: "Rolling Slope - Descending"
        case .sawtooth: "Sawtooth 1"
        default: rawValue.capitalized
        }
        let curve: [PSDDescriptor.Value] = points.map { point in
            .object(PSDDescriptor(type: "CrPt", entries: [
                ("Hrzn", .number(point.x)), ("Vrtc", .number(point.y))
            ]))
        }
        return .object(PSDDescriptor(type: "ShpC", entries: [("Nm  ", .text(name)), ("Crv ", .list(curve))]))
    }
}
