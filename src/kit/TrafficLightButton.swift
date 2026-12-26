import Cocoa

final class TrafficLightButton: NSButton {
    static let size = CGFloat(16)
    static let spacing = CGFloat(8)
    var isMouseOver = false
    var showsExitFullscreen = false {
        didSet { if oldValue != showsExitFullscreen { needsDisplay = true } }
    }
    let type: TrafficLightButtonType

    init(_ type: TrafficLightButtonType, _ tooltip: String) {
        self.type = type
        super.init(frame: NSRect(origin: .zero, size: NSSize(width: TrafficLightButton.size, height: TrafficLightButton.size)))
        // Each button keeps its drawing surface as it moves from one thumbnail to the next.
        wantsLayer = true
        toolTip = tooltip
        appearance = NSAppearance(named: .aqua)
    }

    required init?(coder: NSCoder) { nil }

    func isAvailable(for window: Window) -> Bool {
        switch type {
        case .quit: window.application.canBeQuit()
        case .close: window.canBeClosed()
        case .miniaturize, .fullscreen: window.canBeMinDeminOrFullscreened()
        }
    }

    func perform(on window: Window) {
        switch type {
        case .quit: window.application.quit()
        case .close: window.close()
        case .miniaturize: window.minDemin()
        case .fullscreen: window.toggleFullscreen()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let (colors, ink) = palette()
        let disk = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        if let gradient = colors.gradient { gradient.draw(in: disk, relativeCenterPosition: .zero) }
        else { colors.fill.setFill(); disk.fill() }
        colors.outline.setStroke()
        disk.lineWidth = 0.5
        disk.stroke()
        drawSymbol(ink)
        drawDimming(disk)
    }

    private func drawDimming(_ disk: NSBezierPath) {
        disk.lineWidth = 1
        if (isHighlighted) {
            NSColor.black.withAlphaComponent(0.5).setFill()
            disk.fill()
        } else if (isMouseOver) {
            NSColor.black.withAlphaComponent(0.25).setFill()
            disk.fill()
        }
    }

    private struct Disk {
        let fill: NSColor
        let gradient: NSGradient?
        let outline: NSColor

        init(_ start: NSColor, _ end: NSColor, _ outline: NSColor) {
            fill = start
            gradient = NSGradient(starting: start, ending: end)
            self.outline = outline
        }

        static let graphite = Disk(NSColor(red: 0.57, green: 0.57, blue: 0.60, alpha: 1),
            NSColor(red: 0.56, green: 0.55, blue: 0.57, alpha: 1),
            NSColor(red: 0.51, green: 0.51, blue: 0.53, alpha: 1))
        static let fullscreen = Disk(NSColor(red: 0.153, green: 0.788, blue: 0.247, alpha: 1),
            NSColor(red: 0.153, green: 0.816, blue: 0.255, alpha: 1),
            NSColor(red: 0.180, green: 0.690, blue: 0.235, alpha: 1))
        static let miniaturize = Disk(NSColor(red: 1, green: 0.741, blue: 0.180, alpha: 1),
            NSColor(red: 1, green: 0.773, blue: 0.184, alpha: 1),
            NSColor(red: 0.875, green: 0.616, blue: 0.094, alpha: 1))
        static let close = Disk(NSColor(red: 1, green: 0.373, blue: 0.337, alpha: 1),
            NSColor(red: 1, green: 0.388, blue: 0.357, alpha: 1),
            NSColor(red: 0.886, green: 0.243, blue: 0.216, alpha: 1))
        static let quit = Disk(NSColor(red: 0.74, green: 0.32, blue: 1, alpha: 1),
            NSColor(red: 0.77, green: 0.35, blue: 1, alpha: 1),
            NSColor(red: 0.62, green: 0.23, blue: 0.88, alpha: 1))
    }

    private func palette() -> (Disk, NSColor) {
        if NSColor.currentControlTint == .graphiteControlTint {
            switch type {
            case .fullscreen: return (.graphite, NSColor(red: 0.16, green: 0.16, blue: 0.17, alpha: 1))
            case .miniaturize: return (.graphite, NSColor(red: 0.35, green: 0.35, blue: 0.37, alpha: 1))
            case .close, .quit: return (.graphite, NSColor(red: 0.19, green: 0.18, blue: 0.20, alpha: 1))
            }
        }
        switch type {
        case .fullscreen: return (.fullscreen, NSColor(red: 0.004, green: 0.392, blue: 0, alpha: 1))
        case .miniaturize: return (.miniaturize, NSColor(red: 0.600, green: 0.345, blue: 0.004, alpha: 1))
        case .close: return (.close, NSColor(red: 0.302, green: 0, blue: 0, alpha: 1))
        case .quit: return (.quit, NSColor(red: 0.25, green: 0, blue: 0.4, alpha: 1))
        }
    }

    private func drawSymbol(_ lineColor: NSColor) {
        let symbol = NSBezierPath()
        switch type {
        case .fullscreen:
            func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
                NSPoint(x: x * bounds.width, y: y * bounds.height)
            }
            func triangle(_ a: NSPoint, _ b: NSPoint, _ c: NSPoint) {
                symbol.move(to: a)
                symbol.line(to: b)
                symbol.line(to: c)
                symbol.close()
                symbol.fill()
                symbol.removeAllPoints()
            }
            lineColor.setFill()
            if showsExitFullscreen {
                triangle(point(0.5, 0.5), point(0.12, 0.5), point(0.5, 0.12))
                triangle(point(0.5, 0.5), point(0.5, 0.88), point(0.88, 0.5))
            } else {
                triangle(point(0.25, 0.25), point(0.25, 0.65), point(0.65, 0.25))
                triangle(point(0.75, 0.75), point(0.35, 0.75), point(0.75, 0.35))
            }
        case .miniaturize:
            let context = NSGraphicsContext.current
            let antialias = context?.shouldAntialias ?? true
            context?.shouldAntialias = false
            symbol.move(to: NSMakePoint(bounds.width * 0.20, bounds.height / 2))
            symbol.line(to: NSMakePoint(bounds.width * 0.80, bounds.height / 2))
            symbol.lineWidth = 0.75
            lineColor.setStroke()
            symbol.stroke()
            context?.shouldAntialias = antialias
        case .close:
            symbol.move(to: NSMakePoint(bounds.width * 0.30, bounds.height * 0.30))
            symbol.line(to: NSMakePoint(bounds.width * 0.70, bounds.height * 0.70))
            symbol.move(to: NSMakePoint(bounds.width * 0.70, bounds.height * 0.30))
            symbol.line(to: NSMakePoint(bounds.width * 0.30, bounds.height * 0.70))
            symbol.lineWidth = 1
            lineColor.setStroke()
            symbol.stroke()
        case .quit:
            let mouthAngle = CGFloat(80) / 2
            symbol.appendArc(
                withCenter: NSMakePoint(bounds.width / 2, bounds.height / 2),
                radius: bounds.width * 0.27,
                startAngle: 180 + 90 + mouthAngle,
                endAngle: 180 + 360 + 90 - mouthAngle
            )
            symbol.lineWidth = 0.75
            lineColor.setStroke()
            symbol.stroke()
            symbol.move(to: NSMakePoint(bounds.width / 2, bounds.height * 0.15))
            symbol.line(to: NSMakePoint(bounds.width / 2, bounds.height * 0.50))
            symbol.lineWidth = 1.2
            symbol.stroke()
        }
    }
}

enum TrafficLightButtonType {
    case quit
    case close
    case miniaturize
    case fullscreen
}
