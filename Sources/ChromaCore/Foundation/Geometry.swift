import CoreGraphics

/// Integer pixel point. Document space: origin top-left, y grows downward.
public struct IntPoint: Hashable, Codable, Sendable, CustomStringConvertible {
    public var x: Int
    public var y: Int
    public init(x: Int, y: Int) { self.x = x; self.y = y }
    public static let zero = IntPoint(x: 0, y: 0)
    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
    public static func + (a: IntPoint, b: IntPoint) -> IntPoint { IntPoint(x: a.x + b.x, y: a.y + b.y) }
    public static func - (a: IntPoint, b: IntPoint) -> IntPoint { IntPoint(x: a.x - b.x, y: a.y - b.y) }
    public var description: String { "(\(x), \(y))" }
}

public struct IntSize: Hashable, Codable, Sendable, CustomStringConvertible {
    public var width: Int
    public var height: Int
    public init(width: Int, height: Int) { self.width = width; self.height = height }
    public static let zero = IntSize(width: 0, height: 0)
    public var cgSize: CGSize { CGSize(width: width, height: height) }
    public var area: Int { width * height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public var description: String { "\(width)×\(height)" }
}

/// Integer pixel rectangle (half-open: covers x ..< x+width, y ..< y+height).
public struct IntRect: Hashable, Codable, Sendable, CustomStringConvertible {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public init(origin: IntPoint, size: IntSize) {
        self.init(x: origin.x, y: origin.y, width: size.width, height: size.height)
    }
    public init(size: IntSize) { self.init(x: 0, y: 0, width: size.width, height: size.height) }
    /// Smallest integer rect that fully contains `rect`.
    public init(enclosing rect: CGRect) {
        let r = rect.standardized
        let x0 = Int(r.minX.rounded(.down)), y0 = Int(r.minY.rounded(.down))
        let x1 = Int(r.maxX.rounded(.up)), y1 = Int(r.maxY.rounded(.up))
        self.init(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }

    public static let zero = IntRect(x: 0, y: 0, width: 0, height: 0)

    /// Not empty, and small and near enough for the compositor's signed grid coordinates. Rectangles read from a file
    /// are checked with this before any arithmetic, which would trap on overflow.
    package var fitsTileGrid: Bool {
        let safe = Int(Int32.max) / 4
        return (-safe...safe).contains(x) && (-safe...safe).contains(y) && (1...safe).contains(width) && (1...safe).contains(height)
    }

    public var origin: IntPoint { IntPoint(x: x, y: y) }
    public var size: IntSize { IntSize(width: width, height: height) }
    public var minX: Int { x }
    public var minY: Int { y }
    public var maxX: Int { x + width }
    public var maxY: Int { y + height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public var area: Int { isEmpty ? 0 : width * height }
    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    public func contains(_ p: IntPoint) -> Bool { p.x >= x && p.y >= y && p.x < maxX && p.y < maxY }
    public func contains(_ r: IntRect) -> Bool { r.x >= x && r.y >= y && r.maxX <= maxX && r.maxY <= maxY }

    /// Empty (`.zero`-sized) when the rects don't overlap.
    public func intersection(_ o: IntRect) -> IntRect {
        let x0 = Swift.max(x, o.x), y0 = Swift.max(y, o.y)
        let x1 = Swift.min(maxX, o.maxX), y1 = Swift.min(maxY, o.maxY)
        if x1 <= x0 || y1 <= y0 { return IntRect(x: x0, y: y0, width: 0, height: 0) }
        return IntRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
    public func intersects(_ o: IntRect) -> Bool { !intersection(o).isEmpty }

    /// Union; an empty operand is ignored.
    public func union(_ o: IntRect) -> IntRect {
        if isEmpty { return o }
        if o.isEmpty { return self }
        let x0 = Swift.min(x, o.x), y0 = Swift.min(y, o.y)
        let x1 = Swift.max(maxX, o.maxX), y1 = Swift.max(maxY, o.maxY)
        return IntRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
    public func insetBy(dx: Int, dy: Int) -> IntRect {
        IntRect(x: x + dx, y: y + dy, width: width - 2 * dx, height: height - 2 * dy)
    }
    public func offsetBy(dx: Int, dy: Int) -> IntRect { IntRect(x: x + dx, y: y + dy, width: width, height: height) }
    public func offset(by p: IntPoint) -> IntRect { offsetBy(dx: p.x, dy: p.y) }
    public var description: String { "[\(x), \(y), \(width)×\(height)]" }
}

public extension Optional where Wrapped == IntRect {
    /// Union treating nil as empty.
    func union(_ r: IntRect?) -> IntRect? {
        switch (self, r) {
        case (nil, nil): return nil
        case let (a?, nil): return a
        case let (nil, b?): return b
        case let (a?, b?): return a.union(b)
        }
    }
}

/// Floor division that rounds toward negative infinity (needed for tile coordinates).
@inline(__always) public func floorDiv(_ a: Int, _ b: Int) -> Int {
    a >= 0 ? a / b : -((-a + b - 1) / b)
}

@inline(__always) public func clamp<T: Comparable>(_ v: T, _ lo: T, _ hi: T) -> T { min(max(v, lo), hi) }

public extension CGPoint {
    static func + (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }
    static func - (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }
    static func * (a: CGPoint, s: CGFloat) -> CGPoint { CGPoint(x: a.x * s, y: a.y * s) }
    var length: CGFloat { (x * x + y * y).squareRoot() }
    func distance(to p: CGPoint) -> CGFloat { (self - p).length }
    var intPoint: IntPoint { IntPoint(x: Int(x.rounded(.down)), y: Int(y.rounded(.down))) }
}
