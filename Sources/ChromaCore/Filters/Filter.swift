import CoreGraphics

/// A destructive pixel filter (Filter menu). Parameters use the units their dialogs show.
public enum Filter: Codable, Sendable, Equatable {
    // Blur
    case gaussianBlur(radius: Float)                           // px, 0.1…1000
    case boxBlur(radius: Float)                                // px
    case motionBlur(angle: Float, distance: Float)             // degrees, px
    case radialBlur(amount: Float, zoom: Bool, center: CGPoint) // amount 1…100, center 0…1 in canvas
    case surfaceBlur(radius: Float, threshold: Float)          // px, levels 2…255
    // Sharpen
    case sharpen
    case unsharpMask(amount: Float, radius: Float, threshold: Float)  // %, px, levels 0…255
    // Noise
    case addNoise(amount: Float, gaussian: Bool, monochromatic: Bool, seed: UInt32) // % 0…400
    case median(radius: Float)
    case reduceNoise(strength: Float, preserveDetails: Float)  // 0…10, 0…100 %
    // Pixelate
    case mosaic(cellSize: Int)
    case colorHalftone(maxRadius: Float)
    // Stylize
    case emboss(angle: Float, height: Float, amount: Float)    // degrees, px, %
    case findEdges
    case solarize
    case oilPaint(stylization: Float, cleanliness: Float)      // 0…10
    // Distort
    case twirl(angle: Float)                                    // degrees −999…999
    case pinch(amount: Float)                                   // −100…100
    case spherize(amount: Float)                                // −100…100
    case ripple(amount: Float, size: Float)                     // −999…999, 1…3
    case wave(wavelength: Float, amplitude: Float)
    // Render
    case clouds(foreground: RGBA, background: RGBA, seed: UInt32)
    case vignette(amount: Float, midpoint: Float, feather: Float) // −100…100, 0…100, 0…100
    // Other
    case highPass(radius: Float)
    case minimum(radius: Float)
    case maximum(radius: Float)
    case offset(dx: Int, dy: Int, wrap: Bool)

    public var kind: FilterKind {
        switch self {
        case .gaussianBlur: .gaussianBlur
        case .boxBlur: .boxBlur
        case .motionBlur: .motionBlur
        case .radialBlur: .radialBlur
        case .surfaceBlur: .surfaceBlur
        case .sharpen: .sharpen
        case .unsharpMask: .unsharpMask
        case .addNoise: .addNoise
        case .median: .median
        case .reduceNoise: .reduceNoise
        case .mosaic: .mosaic
        case .colorHalftone: .colorHalftone
        case .emboss: .emboss
        case .findEdges: .findEdges
        case .solarize: .solarize
        case .oilPaint: .oilPaint
        case .twirl: .twirl
        case .pinch: .pinch
        case .spherize: .spherize
        case .ripple: .ripple
        case .wave: .wave
        case .clouds: .clouds
        case .vignette: .vignette
        case .highPass: .highPass
        case .minimum: .minimum
        case .maximum: .maximum
        case .offset: .offset
        }
    }

    /// How far (px) the filter reads beyond the pixels it writes. Callers pad reads by this much
    /// so results don't show seams at selection or tile edges.
    public var sampleRadius: Int {
        switch self {
        case .gaussianBlur(let r): Int((r * 3).rounded(.up)) + 1
        case .boxBlur(let r), .median(let r), .highPass(let r), .minimum(let r), .maximum(let r): Int((r * 3).rounded(.up)) + 1
        case .surfaceBlur(let r, _): Int(r.rounded(.up)) + 1
        case .motionBlur(_, let d): Int(d.rounded(.up)) + 1
        case .unsharpMask(_, let r, _): Int((r * 3).rounded(.up)) + 1
        case .reduceNoise: 4
        case .mosaic(let c): c
        case .colorHalftone(let r): Int(r.rounded(.up)) * 2
        case .emboss(_, let h, _): Int(h.rounded(.up)) + 1
        case .sharpen, .findEdges: 2
        case .oilPaint(let s, _): Int(s.rounded(.up)) * 2 + 2
        default: 0  // point filters and filters with geometry-specific sampling
        }
    }

    /// Filters whose output depends on the full canvas geometry (distortions, radial blur, vignette,
    /// clouds, offset). The selection limits the write area without moving the canvas coordinate system.
    public var isCanvasGeometric: Bool {
        switch self {
        case .radialBlur, .twirl, .pinch, .spherize, .ripple, .wave, .clouds, .vignette, .offset: true
        default: false
        }
    }
}

public enum FilterCategory: String, Sendable, CaseIterable, Identifiable {
    case blur = "Blur", sharpen = "Sharpen", noise = "Noise", pixelate = "Pixelate"
    case stylize = "Stylize", distort = "Distort", render = "Render", other = "Other"
    public var id: String { rawValue }
}

public enum FilterKind: String, Codable, Sendable, CaseIterable, Identifiable {
    package var supportsExact16Raster: Bool {
        switch self {
        case .gaussianBlur, .boxBlur, .motionBlur, .surfaceBlur, .sharpen, .unsharpMask, .addNoise,
             .reduceNoise, .mosaic, .emboss, .findEdges, .solarize, .clouds, .vignette, .highPass, .minimum, .maximum,
             .ripple, .wave, .offset, .radialBlur, .twirl, .pinch, .spherize, .colorHalftone, .median, .oilPaint:
            true
        }
    }

    case gaussianBlur, boxBlur, motionBlur, radialBlur, surfaceBlur
    case sharpen, unsharpMask
    case addNoise, median, reduceNoise
    case mosaic, colorHalftone
    case emboss, findEdges, solarize, oilPaint
    case twirl, pinch, spherize, ripple, wave
    case clouds, vignette
    case highPass, minimum, maximum, offset

    public var id: String { rawValue }

    public var category: FilterCategory {
        switch self {
        case .gaussianBlur, .boxBlur, .motionBlur, .radialBlur, .surfaceBlur: .blur
        case .sharpen, .unsharpMask: .sharpen
        case .addNoise, .median, .reduceNoise: .noise
        case .mosaic, .colorHalftone: .pixelate
        case .emboss, .findEdges, .solarize, .oilPaint: .stylize
        case .twirl, .pinch, .spherize, .ripple, .wave: .distort
        case .clouds, .vignette: .render
        case .highPass, .minimum, .maximum, .offset: .other
        }
    }

    public var displayName: String {
        switch self {
        case .gaussianBlur: "Gaussian Blur"
        case .boxBlur: "Box Blur"
        case .motionBlur: "Motion Blur"
        case .radialBlur: "Radial Blur"
        case .surfaceBlur: "Surface Blur"
        case .sharpen: "Sharpen"
        case .unsharpMask: "Unsharp Mask"
        case .addNoise: "Add Noise"
        case .median: "Median"
        case .reduceNoise: "Reduce Noise"
        case .mosaic: "Mosaic"
        case .colorHalftone: "Color Halftone"
        case .emboss: "Emboss"
        case .findEdges: "Find Edges"
        case .solarize: "Solarize"
        case .oilPaint: "Oil Paint"
        case .twirl: "Twirl"
        case .pinch: "Pinch"
        case .spherize: "Spherize"
        case .ripple: "Ripple"
        case .wave: "Wave"
        case .clouds: "Clouds"
        case .vignette: "Vignette"
        case .highPass: "High Pass"
        case .minimum: "Minimum"
        case .maximum: "Maximum"
        case .offset: "Offset"
        }
    }

    /// Filters that apply immediately with no dialog.
    public var isParameterless: Bool { self == .sharpen || self == .findEdges || self == .solarize || self == .clouds }

    public func defaultValue(foreground: RGBA = .black, background: RGBA = .white) -> Filter {
        switch self {
        case .gaussianBlur: .gaussianBlur(radius: 4)
        case .boxBlur: .boxBlur(radius: 4)
        case .motionBlur: .motionBlur(angle: 0, distance: 20)
        case .radialBlur: .radialBlur(amount: 10, zoom: false, center: CGPoint(x: 0.5, y: 0.5))
        case .surfaceBlur: .surfaceBlur(radius: 5, threshold: 15)
        case .sharpen: .sharpen
        case .unsharpMask: .unsharpMask(amount: 100, radius: 1.5, threshold: 0)
        case .addNoise: .addNoise(amount: 10, gaussian: true, monochromatic: false, seed: 1)
        case .median: .median(radius: 2)
        case .reduceNoise: .reduceNoise(strength: 6, preserveDetails: 60)
        case .mosaic: .mosaic(cellSize: 10)
        case .colorHalftone: .colorHalftone(maxRadius: 8)
        case .emboss: .emboss(angle: 135, height: 3, amount: 100)
        case .findEdges: .findEdges
        case .solarize: .solarize
        case .oilPaint: .oilPaint(stylization: 4, cleanliness: 5)
        case .twirl: .twirl(angle: 50)
        case .pinch: .pinch(amount: 50)
        case .spherize: .spherize(amount: 100)
        case .ripple: .ripple(amount: 100, size: 2)
        case .wave: .wave(wavelength: 120, amplitude: 10)
        case .clouds: .clouds(foreground: foreground, background: background, seed: 1)
        case .vignette: .vignette(amount: -50, midpoint: 50, feather: 50)
        case .highPass: .highPass(radius: 10)
        case .minimum: .minimum(radius: 1)
        case .maximum: .maximum(radius: 1)
        case .offset: .offset(dx: 0, dy: 0, wrap: true)
        }
    }
}
