protocol EffectView: NSView {
    func updateAppearance(cornerRadius: CGFloat)
    var hostView: NSView { get }
}

extension EffectView {
    func updateAppearance() { updateAppearance(cornerRadius: Appearance.layout.windowCornerRadius) }
}

@available(macOS 26.0, *)
extension NSGlassEffectView: EffectView {
    func updateAppearance(cornerRadius: CGFloat) {
        guard self.cornerRadius != cornerRadius || layer?.cornerRadius != cornerRadius else { return }
        self.cornerRadius = cornerRadius
        // Left rectangular, the clip set in `makeGlassEffectView` draws a straight outline outside the
        // glass shape on macOS 27 (#5757). Set here, not there: cached views are reused across style
        // and size changes.
        layer?.cornerRadius = cornerRadius
    }

    var hostView: NSView {
        if let contentView { return contentView }
        let host = NSView()
        contentView = host
        return host
    }
}

class FrostedGlassEffectView: NSVisualEffectView, EffectView {
    var hostView: NSView { self }
    private var maskRadius: CGFloat?

    convenience init() {
        self.init(frame: .zero)
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        updateAppearance()
    }

    func updateAppearance(cornerRadius: CGFloat) {
        if material != Appearance.material { material = Appearance.material }
        if maskRadius != cornerRadius {
            updateRoundedCorners(cornerRadius)
            maskRadius = cornerRadius
        }
    }

    // The layer’s cornerRadius alone leaves aliased corners.
    private func updateRoundedCorners(_ cornerRadius: CGFloat) {
        if cornerRadius == 0 {
            maskImage = nil
        } else {
            let edgeLength = 2.0 * cornerRadius + 1.0
            let mask = NSImage(size: NSSize(width: edgeLength, height: edgeLength), flipped: false) { rect in
                let bezierPath = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
                NSColor.black.set()
                bezierPath.fill()
                return true
            }
            mask.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
            mask.resizingMode = .stretch
            maskImage = mask
        }
    }
}

// NSGlassEffectView’s clear style is nearly transparent without the private variant.
enum LiquidGlass {
    private static let setVariantSelector = NSSelectorFromString("set_variant:")
    private typealias SetVariantFn = @convention(c) (AnyObject, Selector, Int) -> Void

    static let canUsePrivateLook: Bool = {
        if #available(macOS 26.0, *) {
            return class_getInstanceMethod(object_getClass(NSGlassEffectView()), setVariantSelector) != nil
        }
        return false
    }()

    @available(macOS 26.0, *)
    static func applyClearVariant(_ view: NSGlassEffectView) {
        guard let method = class_getInstanceMethod(object_getClass(view), setVariantSelector) else { return }
        let f = unsafeBitCast(method_getImplementation(method), to: SetVariantFn.self)
        f(view, setVariantSelector, 3)
    }
}

enum EffectViewKind {
    case frosted
    case liquidGlassRegular
    case liquidGlassClear
}

func requiredEffectViewKind() -> EffectViewKind {
    if #available(macOS 26.0, *) {
        if Appearance.layout.style == .appIcons,
           LiquidGlass.canUsePrivateLook {
            return .liquidGlassClear
        }
        return .liquidGlassRegular
    }
    return .frosted
}

@available(macOS 26.0, *)
private func makeGlassEffectView(clear: Bool) -> NSGlassEffectView {
    let glass = NSGlassEffectView()
    glass.style = clear ? .clear : .regular
    if clear {
        LiquidGlass.applyClearVariant(glass)
    }
    // NSGlassEffectView only renders views embedded in `contentView`; this single host holds the
    // scroll view, search field and empty-state label so they all sit inside the glass.
    glass.contentView = NSView()
    // without this, there are weird shadows around the corners (most visible with .regular glass)
    glass.wantsLayer = true
    glass.layer?.masksToBounds = true
    glass.layer?.cornerCurve = .continuous
    // after the layer exists: `updateAppearance` rounds the clip through it
    glass.updateAppearance()
    return glass
}

func makeEffectView(for kind: EffectViewKind) -> EffectView {
    if #available(macOS 26.0, *) {
        switch kind {
            case .liquidGlassClear:
                return makeGlassEffectView(clear: true)
            case .liquidGlassRegular:
                if Appearance.layout.style == .appIcons {
                    Logger.error {
                        let os = ProcessInfo.processInfo.operatingSystemVersion
                        return "Private API set_variant is no longer available. macOS version: \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
                    }
                }
                return makeGlassEffectView(clear: false)
            case .frosted:
                break
        }
    }
    return FrostedGlassEffectView()
}
