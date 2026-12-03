import Foundation
import simd
import Testing

/// D50-adapted Display P3 to CIELAB, and CIEDE2000 with unit parametric weights.
enum CIEDE2000 {
    static func lab(linearP3 rgb: SIMD3<Double>) -> SIMD3<Double> {
        func f(_ t: Double) -> Double {
            let delta = 6.0/29
            return t > pow(delta, 3) ? cbrt(t) : t / (3*delta*delta) + 4.0/29
        }
        let x = f(dot(rgb, SIMD3(0.515102, 0.291965, 0.157153)) / 0.96422)
        let y = f(dot(rgb, SIMD3(0.241182, 0.692236, 0.066582)))
        let z = f(dot(rgb, SIMD3(-0.001049, 0.041881, 0.784378)) / 0.82521)
        return SIMD3(116*y - 16, 500*(x-y), 200*(y-z))
    }

    static func distance(_ lhs: SIMD3<Double>, _ rhs: SIMD3<Double>) -> Double {
        let rad = Double.pi/180
        let meanC = (hypot(lhs.y, lhs.z) + hypot(rhs.y, rhs.z))/2
        func chromaWeight(_ c: Double) -> Double {
            let c7 = pow(c, 7)
            return sqrt(c7 / (c7 + pow(25.0, 7)))
        }
        let scale = 1 + (1-chromaWeight(meanC))/2
        let a = lhs.y * scale, b = rhs.y * scale
        let c1 = hypot(a, lhs.z), c2 = hypot(b, rhs.z)
        func hue(_ a: Double, _ b: Double) -> Double {
            let h = atan2(b,a)/rad
            return h < 0 ? h + 360 : h
        }
        let h1 = hue(a, lhs.z), h2 = hue(b, rhs.z)
        var dh = h2 - h1, h = (h1+h2)/2
        if c1*c2 == 0 {
            dh = 0
            h = h1+h2
        } else if abs(dh) > 180 {
            dh += dh > 0 ? -360 : 360
            h += h1+h2 < 360 ? 180 : -180
        }
        let c = (c1+c2)/2
        let l50 = (lhs.x+rhs.x)/2-50
        let t = 1 - 0.17*cos((h-30)*rad) + 0.24*cos(2*h*rad)
            + 0.32*cos((3*h+6)*rad) - 0.20*cos((4*h-63)*rad)
        let dl = (rhs.x-lhs.x)/(1+0.015*l50*l50/sqrt(20+l50*l50))
        let dc = (c2-c1)/(1+0.045*c)
        let dH = 2*sqrt(c1*c2)*sin(dh*rad/2)/(1+0.015*c*t)
        let r = -2*chromaWeight(c)*sin(60*rad*exp(-pow((h-275)/25,2)))
        return sqrt(dl*dl + dc*dc + dH*dH + r*dc*dH)
    }
}

@Test func ciede2000ReferencePair() {
    #expect(abs(CIEDE2000.distance(SIMD3(50, 2.6772, -79.7751), SIMD3(50, 0, -82.7485)) - 2.0425) < 0.0001)
}
