import ChromaCore
import Foundation

extension PSDAdjustments {
    static func gradient(_ data: inout ByteReader, onLoss: () -> Void) throws -> GradientMapParams? {
        guard try data.u16() == 1 else { return nil }
        let reverse = try data.u8(), dither = try data.u8()
        guard reverse <= 1, dither <= 1 else { return nil }
        let name = try data.unicode()
        let count = try data.u16()
        guard count > 0 else { return nil }

        // A short Chroma map has paired stops, percent opacity and no dummy word.
        // Require a unique complete layout before assigning units to the opacity codes.
        let standard = try? gradientStops(data, count: count, legacy: false)
        let short = try? gradientStops(data, count: count, legacy: true)
        guard (standard == nil) != (short == nil), let result = standard ?? short else { return nil }
        if result.loss { onLoss() }
        try data.skip(data.remaining)
        var p = GradientMapParams()
        p.reverse = reverse == 1
        p.dither = dither == 1
        p.gradient = Gradient(name: name.last == "\0" ? String(name.dropLast()) : name, stops: result.stops)
        return p
    }

    private static func gradientStops(_ source: ByteReader, count: Int, legacy: Bool) throws
        -> (stops: [Gradient.Stop], loss: Bool)? {
        var data = source
        if legacy {
            guard data.remaining == 28 * count + 40 else { return nil }
        } else if data.remaining < 20 * count + 40 { return nil }
        var colors: [Gradient.Stop] = []
        for _ in 0..<count {
            let location = try data.u32(), midpoint = try data.u32()
            guard location <= 4096, midpoint <= 100, let color = try color10(&data) else { return nil }
            if !legacy, try data.u16() != 0 { return nil }
            colors.append(Gradient.Stop(location: Float(location) / 4096, color: color, midpoint: Float(midpoint) / 100))
        }

        let alphaCount = try data.u16()
        guard data.remaining >= 10 * alphaCount + 38 else { return nil }
        var alphas: [Gradient.Stop] = []
        let scale = legacy ? 100 : 255
        for _ in 0..<alphaCount {
            let location = try data.u32(), midpoint = try data.u32(), opacity = try data.u16()
            guard location <= 4096, midpoint <= 100, opacity <= scale else { return nil }
            alphas.append(Gradient.Stop(location: Float(location) / 4096, color: RGBA(white: 0, a: Float(opacity) / Float(scale)),
                                        midpoint: Float(midpoint) / 100))
        }

        guard try data.u16() == 2 else { return nil }
        let interpolation = try data.u16()
        guard try data.u16() == 32, try data.u16() == 0 else { return nil } // Solid gradient.
        let noiseSettings = try data.bytes(30)
        let paired = count == alphaCount && zip(colors, alphas).allSatisfy {
            $0.location == $1.location && $0.midpoint == $1.midpoint
        }
        var loss = interpolation != 4096
        if legacy {
            guard paired, !loss, noiseSettings.allSatisfy({ $0 == 0 }), data.remaining == 0 else { return nil }
        } else {
            // A missing dummy word leaves a readable expansion but an uncertain source layout.
            if data.remaining == 0 { loss = true }
            guard [0, 2, 4, 6].contains(data.remaining),
                  try data.bytes(data.remaining).allSatisfy({ $0 == 0 }) else { return nil }
        }
        if paired {
            for i in colors.indices { colors[i].color.a = alphas[i].color.a }
            return (colors, loss)
        }
        // The model has only one set of positions and midpoints. Keep an editable approximation.
        guard !alphas.isEmpty else { return (colors, true) }
        return (mergedStops(colors, alphas), true)
    }

    private static func mergedStops(_ colors: [Gradient.Stop], _ alphas: [Gradient.Stop]) -> [Gradient.Stop] {
        let rgb = colors.sorted { $0.location < $1.location }
        let alpha = alphas.sorted { $0.location < $1.location }
        let locations = Set(rgb.map(\.location) + alpha.map(\.location)).sorted()
        func hasNext(_ stops: [Gradient.Stop], _ index: Int, _ location: Float) -> Bool {
            index < stops.count && stops[index].location == location
        }
        // Walk each list once, interpolating just the enclosing pair at a missing stop.
        func sample(_ stops: [Gradient.Stop], _ index: inout Int, _ location: Float) -> Gradient.Stop {
            if hasNext(stops, index, location) {
                index += 1
                return stops[index - 1]
            }
            guard index > 0 else { return stops[0] }
            let a = stops[index - 1]
            if a.location == location || index == stops.count { return a }
            let value = Gradient.color(at: location, sortedStops: [a, stops[index]])
            return Gradient.Stop(location: a.location, color: value)
        }
        var i = 0, j = 0
        var merged: [Gradient.Stop] = []
        for location in locations {
            // Two stops at one position are a hard edge. A list without another stop there repeats its last value.
            repeat {
                let color = sample(rgb, &i, location), opacity = sample(alpha, &j, location)
                merged.append(Gradient.Stop(location: location, color: color.color.withAlpha(opacity.color.a),
                                            midpoint: color.location == location ? color.midpoint : opacity.midpoint))
            } while hasNext(rgb, i, location) || hasNext(alpha, j, location)
        }
        return merged
    }

    static func writeGradient(_ p: GradientMapParams) -> Data? {
        guard let count = UInt16(exactly: p.gradient.stops.count), count > 0 else { return nil }
        let stops = p.gradient.stops.sorted { $0.location < $1.location }
        var body = Data()
        body.appendBE(UInt16(1))
        body.append(p.reverse ? 1 : 0)
        body.append(p.dither ? 1 : 0)
        body.appendUnicode(p.gradient.name + "\0")
        body.appendBE(count)
        for stop in stops {
            let c = stop.color
            guard [stop.location, stop.midpoint, c.r, c.g, c.b, c.a].allSatisfy({ (0...1).contains($0) }) else { return nil }
            body.appendBE(UInt32((stop.location * 4096).rounded()))
            body.appendBE(UInt32((stop.midpoint * 100).rounded()))
            appendColor(c, to: &body)
            body.appendBE(UInt16(0))
        }
        body.appendBE(count)
        for stop in stops {
            body.appendBE(UInt32((stop.location * 4096).rounded()))
            body.appendBE(UInt32((stop.midpoint * 100).rounded()))
            body.appendBE(UInt16(PSDStructure.alphaByte(stop.color.a)))
        }
        body.appendBE(UInt16(2))
        body.appendBE(UInt16(4096))
        body.appendBE(UInt16(32))
        body.append(Data(count: 10)) // Solid mode, seed and flags.
        body.appendBE(UInt32(0x0800)) // Roughness.
        body.appendBE(UInt16(3)) // RGB.
        body.append(Data(count: 8)) // Minimum components.
        for _ in 0..<4 { body.appendBE(UInt16(0x8000)) } // Maximum components.
        body.appendBE(UInt16(0)) // Dummy word after the expansion, before alignment.
        body.append(Data(count: (4 - body.count % 4) % 4))
        return body
    }
}
