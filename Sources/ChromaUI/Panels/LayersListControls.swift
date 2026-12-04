// AppKit building blocks for the Layers list: an icon button with the Aurora press and hover states, layer/mask
// thumbnails rendered off the main thread, and the type icon for layers without pixels. Everything is
// layer-backed and draws from `Theme.NS`, so light and dark follow the appearance.
import AppKit
import ChromaCore
import ChromaTools
import QuartzCore

// MARK: - Layer helpers

extension CALayer {
    /// A sublayer that never animates implicitly (content, geometry and color changes apply at once).
    static func still() -> CALayer {
        let l = CALayer()
        l.actions = StillLayerActions.all
        return l
    }
}

enum StillLayerActions {
    nonisolated(unsafe) static let all: [String: any CAAction] = Dictionary(uniqueKeysWithValues: [
        "contents", "bounds", "position", "frame", "backgroundColor", "borderColor", "borderWidth", "opacity",
        "hidden", "transform", "mask", "sublayers", "cornerRadius", "contentsRect", "anchorPoint",
    ].map { ($0, NSNull()) })
}

/// Template SF Symbol image at a point size and weight (cached: rows ask for the same few symbols).
@MainActor
enum Symbols {
    private static var cache: [String: NSImage] = [:]

    static func image(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        let key = "\(name)|\(size)|\(weight.rawValue)"
        if let i = cache[key] { return i }
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        guard let i = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return nil }
        i.isTemplate = true
        cache[key] = i
        return i
    }
}

/// A template symbol on a layer, tinted by drawing it once per color into a cached image (no mask layer, so
/// `cacheDisplay` snapshots and drag images render it too). Sized to the symbol's natural size.
nonisolated final class SymbolLayer: CALayer {
    private(set) var image: NSImage?
    private var scale: CGFloat = 2
    nonisolated(unsafe) var tint: NSColor = .labelColor

    override init() {
        super.init()
        actions = StillLayerActions.all
        contentsGravity = .resize
    }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Takes effect at the next `resolveColors()` (the owning view's `updateLayer`).
    @MainActor func set(_ image: NSImage?, scale: CGFloat) {
        self.image = image
        self.scale = scale
        isHidden = image == nil
    }

    /// Centers the symbol in `rect` (the symbol keeps its natural size).
    @MainActor func place(in rect: CGRect) {
        let s = image?.size ?? .zero
        bounds = CGRect(origin: .zero, size: s)
        // Origin on a device pixel, as SwiftUI places images.
        func snap(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }
        position = CGPoint(x: snap(rect.midX - s.width / 2) + s.width / 2, y: snap(rect.midY - s.height / 2) + s.height / 2)
    }

    /// Renders the tint for the current drawing appearance (call from `updateLayer`).
    @MainActor func resolveColors() {
        guard let image else { contents = nil; return }
        contents = TintedSymbols.image(image, color: tint.cgColor, scale: scale)
        contentsScale = scale
    }
}

/// Tinted symbol images, drawn once per (symbol, color, scale).
@MainActor
enum TintedSymbols {
    private struct Key: Hashable { var image: ObjectIdentifier; var rgba: [CGFloat]; var scale: CGFloat }
    private static var cache: [Key: CGImage] = [:]

    static func image(_ image: NSImage, color: CGColor, scale: CGFloat) -> CGImage? {
        let srgb = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil) ?? color
        let key = Key(image: ObjectIdentifier(image), rgba: srgb.components ?? [], scale: scale)
        if let c = cache[key] { return c }
        let size = image.size
        let w = max(Int((size.width * scale).rounded(.up)), 1), h = max(Int((size.height * scale).rounded(.up)), 1)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        let rect = CGRect(origin: .zero, size: size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        image.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
        ctx.setBlendMode(.sourceIn)
        ctx.setFillColor(srgb)
        ctx.fill(rect)
        let out = ctx.makeImage()
        if cache.count > 512 { cache.removeAll() }
        cache[key] = out
        return out
    }
}

// MARK: - Icon button

/// Icon-only button (Aurora): shrinks to 90% when pressed (not under reduced motion), tints on hover, press and
/// selection, keeps its footprint in every state. Hover comes from the owning list's single tracking area
/// (`isHovered`), not a tracking area per button. Reachable with Full Keyboard Access; Space presses it.
final class IconButton: NSView {
    var action: (() -> Void)?
    var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }
    var isSelected = false { didSet { if isSelected != oldValue { needsDisplay = true } } }
    var isEnabled = true { didSet { if isEnabled != oldValue { needsDisplay = true } } }
    /// Overrides the symbol color (nil: the button's foreground, accent when selected).
    var symbolTint: NSColor? { didSet { if symbolTint != oldValue { needsDisplay = true } } }

    private let fill = CALayer.still()
    private let symbol = SymbolLayer()
    private let focusRing = CALayer.still()
    private var pressed = false { didSet { if pressed != oldValue { needsDisplay = true; applyPressScale() } } }
    private var rotation: CGFloat = 0

    init(size: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        fill.cornerRadius = Theme.radius
        layer?.addSublayer(fill)
        layer?.addSublayer(symbol)
        focusRing.borderWidth = 2
        focusRing.cornerRadius = Theme.radius + 2
        focusRing.isHidden = true
        layer?.addSublayer(focusRing)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }

    func setSymbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) {
        let img = Symbols.image(name, size: size, weight: weight)
        guard img !== symbol.image else { return }
        symbol.set(img, scale: window?.backingScaleFactor ?? 2)
        needsLayout = true
        needsDisplay = true
    }

    /// Rotates the symbol (radians); animates with Aurora's ease unless reduced motion is on.
    func setRotation(_ r: CGFloat, animated: Bool) {
        guard r != rotation else { return }
        let from = rotation
        rotation = r
        let t = CATransform3DMakeRotation(r, 0, 0, 1)
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let a = CABasicAnimation(keyPath: "transform.rotation.z")
            a.fromValue = from
            a.toValue = r
            a.duration = Theme.dur1
            a.timingFunction = Theme.NS.ease
            symbol.add(a, forKey: "rotation")
        }
        symbol.transform = t
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        symbol.set(symbol.image, scale: window?.backingScaleFactor ?? 2)
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        fill.frame = bounds
        focusRing.frame = bounds.insetBy(dx: -4, dy: -4)
        let t = symbol.transform
        symbol.transform = CATransform3DIdentity
        symbol.place(in: bounds)
        symbol.transform = t
        applyPressScale()
    }

    override func updateLayer() {
        let bg: NSColor? = isSelected ? Theme.NS.selectedTint
            : pressed ? Theme.NS.pressedTint
            : (isHovered && isEnabled) ? Theme.NS.hoverTint : nil
        fill.backgroundColor = bg?.cgColor
        let fg: NSColor = !isEnabled ? Theme.NS.muted.withAlphaComponent(0.6) : (symbolTint ?? (isSelected ? Theme.NS.accent : Theme.NS.fg))
        symbol.tint = fg
        symbol.resolveColors()
        focusRing.borderColor = Theme.NS.fg.cgColor
    }

    private func applyPressScale() {
        guard let layer else { return }
        let scale: CGFloat = pressed && isEnabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.9 : 1
        // Scale about the center (the backing layer's anchor is its origin).
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        var t = CATransform3DMakeTranslation(c.x, c.y, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -c.x, -c.y, 0)
        CATransaction.begin()
        CATransaction.setAnimationDuration(Theme.dur1)
        CATransaction.setAnimationTimingFunction(Theme.NS.ease)
        layer.sublayerTransform = t
        CATransaction.commit()
    }

    // MARK: Mouse

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window else { return }
        pressed = true
        var inside = true
        tracking: while let e = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let p = convert(e.locationInWindow, from: nil)
            inside = bounds.contains(p)
            switch e.type {
            case .leftMouseDragged: pressed = inside
            default: break tracking
            }
        }
        pressed = false
        if inside { action?() }
    }

    // MARK: Keyboard (Full Keyboard Access)

    override var acceptsFirstResponder: Bool { isEnabled && NSApp.isFullKeyboardAccessEnabled && !NSApp.isHandlingMouseEvent }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }
    override func becomeFirstResponder() -> Bool { focusRing.isHidden = false; return true }
    override func resignFirstResponder() -> Bool { focusRing.isHidden = true; return true }
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " || event.keyCode == 36 { action?() } else { super.keyDown(with: event) }
    }

    // MARK: Accessibility

    override func accessibilityPerformPress() -> Bool { guard isEnabled else { return false }; action?(); return true }
    override func isAccessibilityEnabled() -> Bool { isEnabled }
}

extension NSApplication {
    /// True while a mouse event is being dispatched (a click shouldn't move keyboard focus into the list).
    var isHandlingMouseEvent: Bool {
        guard let t = currentEvent?.type else { return false }
        return [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .leftMouseDragged].contains(t)
    }
}

extension Theme.NS {
    /// Aurora's ease-out curve, cubic-bezier(0.2, 0, 0, 1).
    @MainActor static let ease = CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)
}

// MARK: - Thumbnails

/// A layer or mask thumbnail (32 pt). Rendered off the main thread from point samples, cached by tile
/// versions (`ThumbnailCache`), and cancelled when the pixels change again before it finishes. The previous
/// image stays up until the new one lands, so a stroke never flashes the thumbnail.
final class ThumbnailView: NSView {
    static let side: CGFloat = 32
    let isMask: Bool
    private let checker = CALayer.still()
    private let picture = CALayer.still()
    private let border = CALayer.still()
    private var key: ThumbnailKey?
    private var canvas = IntSize(width: 1, height: 1)
    private var task: Task<Void, Never>?
    /// The paint tools edit this thumbnail's content (the target marker): its edge becomes a square
    /// 2 pt border hugging the image, not a ring around it, so it can't be mistaken for keyboard focus.
    var isTarget = false {
        didSet { if isTarget != oldValue { needsLayout = true; needsDisplay = true } }
    }

    init(isMask: Bool) {
        self.isMask = isMask
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        checker.isHidden = isMask
        checker.contentsGravity = .topLeft
        checker.masksToBounds = true
        picture.contentsGravity = .resize
        picture.magnificationFilter = .linear
        picture.minificationFilter = .trilinear
        border.borderWidth = 1
        for l in [checker, picture, border] { layer?.addSublayer(l) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }

    deinit { task?.cancel() }

    /// Shows the thumbnail for `key` (nil: nothing to show). Cheap when the key hasn't changed.
    func show(layer: Layer, key: ThumbnailKey?, canvas: IntSize, colorSpace: CGColorSpace) {
        if canvas != self.canvas { self.canvas = canvas; needsLayout = true }
        guard key != self.key else { return }
        self.key = key
        task?.cancel()
        task = nil
        guard let k = key else { picture.contents = nil; needsDisplay = true; return }
        if let cached = ThumbnailCache.shared.image(k) { picture.contents = cached; needsDisplay = true; return }
        task = Task { [weak self] in
            let result = await ThumbnailRenderer.render(layer: layer, key: k, colorSpace: colorSpace)
            guard !Task.isCancelled, let result, let self, self.key == k else { return }
            ThumbnailCache.shared.store(result, for: k)
            self.picture.contents = result
            self.needsDisplay = true
        }
    }

    override func layout() {
        super.layout()
        // A narrow row gives its masks less than `side`.
        let f = ImageSampling.fitted(canvas, maxSide: Int(min(bounds.width, bounds.height, Self.side)))
        let r = CGRect(x: (bounds.width - CGFloat(f.width)) / 2, y: (bounds.height - CGFloat(f.height)) / 2,
                       width: CGFloat(f.width), height: CGFloat(f.height))
        for l in [checker, picture] { l.frame = r }
        border.frame = isTarget ? r.insetBy(dx: -1, dy: -1) : r
        border.borderWidth = isTarget ? 2 : 1
        if checker.contents == nil, !isMask { checker.contents = Checker.image(scale: window?.backingScaleFactor ?? 2) }
        checker.contentsScale = window?.backingScaleFactor ?? 2
    }

    override func updateLayer() {
        border.borderColor = (isTarget ? Theme.NS.fg : Theme.NS.line).cgColor
        // Masks without an image yet show white (fully revealed), as before.
        picture.backgroundColor = isMask && picture.contents == nil ? NSColor.white.cgColor : nil
    }
}

/// The transparency checkerboard (white with 0.8 gray 4 pt cells), drawn once per scale.
@MainActor
enum Checker {
    private static var images: [CGFloat: CGImage] = [:]

    static func image(scale: CGFloat) -> CGImage? {
        if let i = images[scale] { return i }
        let side = Int(ThumbnailView.side * scale)
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        ctx.setFillColor(CGColor(srgbRed: 0.8, green: 0.8, blue: 0.8, alpha: 1))
        let cell = 4 * scale
        let n = Int(ThumbnailView.side / 4)
        // The layer shows the image's first rows at its top (flipped view): the top-left cell is white.
        for y in 0..<n { for x in 0..<n where (x + y) % 2 == 1 {
            ctx.fill(CGRect(x: CGFloat(x) * cell, y: CGFloat(y) * cell, width: cell, height: cell))
        } }
        let img = ctx.makeImage()
        images[scale] = img
        return img
    }
}

/// Icon for layers without pixels (groups, adjustments, fills): a rounded stage-colored square with a symbol
/// or a color chip.
final class LayerTypeIconView: NSView {
    private let plate = CALayer.still()
    private let symbol = SymbolLayer()
    private let chipChecker = CALayer.still()
    private let chip = CALayer.still()
    private var symbolIsMuted = false
    private var color: CGColor?

    override init(frame: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: ThumbnailView.side, height: ThumbnailView.side))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        plate.cornerRadius = Theme.radiusSmall
        chipChecker.cornerRadius = Theme.radiusSmall
        chipChecker.masksToBounds = true
        chipChecker.contentsGravity = .topLeft
        chip.cornerRadius = Theme.radiusSmall
        chip.borderWidth = 1
        for l in [plate, symbol, chipChecker, chip] { layer?.addSublayer(l) }
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }

    func show(_ state: LayerRowState, colors: InterfaceColors) {
        var name: String?
        var muted = false
        var color: RGBA?
        switch state.kind {
        case .group:
            name = state.isArtboard ? ToolID.artboard.symbol : (state.groupExpanded == true ? "folder" : "folder.fill")
            muted = true
        case .adjustment: name = state.adjustmentKind?.symbol
        case .solidColor: color = state.solidColor
        case .gradientFill: name = "circle.lefthalf.filled"
        default: break
        }
        symbol.set(name.flatMap { Symbols.image($0, size: 14) }, scale: window?.backingScaleFactor ?? 2)
        symbolIsMuted = muted
        self.color = color.map { colors.previewCGColor($0) }
        chip.isHidden = color == nil
        chipChecker.isHidden = color.map { $0.a >= 1 } ?? true
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        plate.frame = bounds
        symbol.place(in: bounds)
        let inner = bounds.insetBy(dx: 4, dy: 4)
        chip.frame = inner
        chipChecker.frame = inner
        if chipChecker.contents == nil { chipChecker.contents = Checker.image(scale: window?.backingScaleFactor ?? 2) }
    }

    override func updateLayer() {
        plate.backgroundColor = Theme.NS.stage.cgColor
        symbol.tint = symbolIsMuted ? Theme.NS.muted : Theme.NS.fg
        symbol.resolveColors()
        chip.backgroundColor = color
        chip.borderColor = Theme.NS.lineStrong.cgColor
    }
}

/// A small symbol drawn in a theme color (lock, clip arrow, link, kind badges), not interactive.
final class SymbolView: NSView {
    private let symbol = SymbolLayer()
    var tint: NSColor = Theme.NS.muted { didSet { needsDisplay = true } }

    init(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular, tint: NSColor = Theme.NS.muted) {
        let img = Symbols.image(name, size: size, weight: weight)
        super.init(frame: NSRect(origin: .zero, size: img?.size ?? .zero))
        self.tint = tint
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.addSublayer(symbol)
        symbol.set(img, scale: 2)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setSymbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) {
        let img = Symbols.image(name, size: size, weight: weight)
        guard img !== symbol.image else { return }
        symbol.set(img, scale: window?.backingScaleFactor ?? 2)
        setFrameSize(img?.size ?? .zero)
        needsLayout = true
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize { symbol.image?.size ?? .zero }
    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override func viewDidChangeBackingProperties() { symbol.set(symbol.image, scale: window?.backingScaleFactor ?? 2); needsDisplay = true }
    override func layout() { super.layout(); symbol.place(in: bounds) }
    override func updateLayer() { symbol.tint = tint; symbol.resolveColors() }
}
