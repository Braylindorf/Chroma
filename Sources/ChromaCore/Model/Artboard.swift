/// An isolated, rectangular group scope in document pixels. A board takes its name from the layer.
public struct Artboard: Codable, Equatable, Sendable {
    /// The group clips its children to this half-open rectangle.
    public var rect: IntRect
    public var background: Background

    public init(rect: IntRect, background: Background = .white) {
        self.rect = rect
        self.background = background
    }

    public enum Background: Codable, Equatable, Sendable {
        case transparent, white, black, color(RGBA)

        /// The board's fill in working RGB, below its bottom child.
        public var color: RGBA {
            switch self {
            case .transparent: .clear
            case .white: .white
            case .black: .black
            case .color(let color): color
            }
        }
    }

    /// Persisted coordinates must safely fit the compositor's signed grid coordinates.
    package var isValid: Bool {
        let safe = Int(Int32.max) / 4
        let color = background.color
        return (-safe...safe).contains(rect.x) && (-safe...safe).contains(rect.y)
            && (1...safe).contains(rect.width) && (1...safe).contains(rect.height)
            && color.r.isFinite && color.g.isFinite && color.b.isFinite && (0...1).contains(color.a)
    }
}

public extension Layer {
    /// Artboard metadata, available on groups only.
    var artboard: Artboard? {
        get {
            if case .group(let group) = content { return group.artboard }
            return nil
        }
        set {
            guard case .group(var group) = content else { return }
            group.artboard = newValue
            content = .group(group)
        }
    }

    /// Makes an isolated top-level group with the given board geometry.
    static func artboard(_ name: String, _ artboard: Artboard, children: [Layer] = []) -> Layer {
        var layer = Layer.group(name, children: children)
        layer.artboard = artboard
        layer.blendMode = .normal
        return layer
    }
}
