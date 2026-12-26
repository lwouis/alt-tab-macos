import Cocoa

enum Symbols: String, CaseIterable {
    case circledPlusSign = "􀁌"
    case circledMinusSign = "􀁎"
    case circledSlashSign = "􀕧"
    case circledNumber0 = "􀀸"
    case circledStar = "􀕬"
    case circledInfo = "􀅴"
    case paintpalette = "􀝥"
    case command = "􀆔"
    case gearshape = "􀣋"
    case handRaised = "􀉻"
    case link = "􀉣"
    case arrowTriangleBranch = "􀙠"
    case accessibility = "􀕾"
    case display = "􀢹"
    case ladybug = "􀯔"
    case lightbulb = "􀛭"
    case plus = "􀅼"
    case minus = "􀅽"
    case minusCircleFill = "􀁏"
    case cursorarrowRays = "􀇰"
    case pauseRectangle = "􀊛"
    case magnifyingglass = "􀊫"
    case moonphaseWaningGibbousInverse = "􁐎"
    case moonphaseLastQuarterInverse = "􁐏"
    case moonphaseWaningCrescentInverse = "􁐐"
    case sparkles = "􀆿"
    case sunMax = "􀆭"
    case moonFill = "􀆺"
    case laptopcomputer = "􀟛"
}

extension NSImage {
    // Crop to the visible ink so that symbols on a mathematical axis are centered. Anti-aliasing
    // can extend one pixel past those bounds, especially on the 13 pt moon glyphs.
    static func fromSymbol(_ symbol: Symbols, pointSize: CGFloat, rotated180: Bool = false, margin: CGFloat = 0) -> NSImage {
        let font = Symbols.font(pointSize)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        let attrStr = NSAttributedString(string: symbol.rawValue, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        let inkBounds = CTLineGetImageBounds(line, nil)
        let imageSize = NSSize(width: ceil(inkBounds.width + 2 * margin), height: ceil(inkBounds.height + 2 * margin))
        let image = NSImage(size: imageSize)
        image.lockFocus()
        if let ctx = NSGraphicsContext.current?.cgContext {
            if rotated180 {
                ctx.translateBy(x: imageSize.width / 2, y: imageSize.height / 2)
                ctx.rotate(by: .pi)
                ctx.translateBy(x: -imageSize.width / 2, y: -imageSize.height / 2)
            }
            ctx.translateBy(x: (imageSize.width - inkBounds.width) / 2 - inkBounds.origin.x,
                y: (imageSize.height - inkBounds.height) / 2 - inkBounds.origin.y)
            // CTLineDraw can scan language metadata on the first Settings open, even for one private glyph.
            if let glyph = symbol.glyph(in: font) {
                ctx.setFillColor(NSColor.black.cgColor)
                ctx.setFont(CTFontCopyGraphicsFont(font, nil))
                ctx.setFontSize(font.pointSize)
                ctx.showGlyphs([glyph], at: [.zero])
            } else {
                CTLineDraw(line, ctx)
            }
        }
        image.unlockFocus()
        image.isTemplate = true
        return image
    }
}

extension Symbols {
    func glyph(in font: CTFont) -> CGGlyph? {
        var units = Array(rawValue.utf16)
        let count = units.count
        var glyphs = Array(repeating: CGGlyph(0), count: count)
        guard rawValue.unicodeScalars.count == 1,
              CTFontGetGlyphsForCharacters(font, &units, &glyphs, count) else { return nil }
        guard let glyph = glyphs.first, glyph != 0 else { return nil }
        return glyph
    }

    static func font(_ pointSize: CGFloat) -> NSFont {
        NSFont(name: "SF Pro Text", size: pointSize) ?? NSFont.systemFont(ofSize: pointSize)
    }

    static func attributes(size: CGFloat, color: NSColor) -> [NSAttributedString.Key: Any] {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineHeightMultiple = 0.85
        return [.font: font((size * 0.85).rounded()), .foregroundColor: color, .paragraphStyle: paragraphStyle]
    }
}

final class TileFontIconView: NSView {
    private let glyph: NSAttributedString

    init(symbol: Symbols, size: CGFloat, color: NSColor) {
        glyph = NSAttributedString(string: symbol.rawValue, attributes: Symbols.attributes(size: size, color: color))
        super.init(frame: NSRect(origin: .zero, size: glyph.size()))
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { glyph.size() }
    override func draw(_ dirtyRect: NSRect) { glyph.draw(at: .zero) }
}

final class DockBadgeView: NSView {
    struct Metrics: Equatable {
        static let maxDigits = 4
        let height: CGFloat
        let fontSize: CGFloat
        private let horizontalPadding: CGFloat
        private let appIcons: Bool

        init(iconWidth: CGFloat, style: AppearanceStylePreference) {
            let idealHeight = max((iconWidth * 0.43).rounded(), 11)
            fontSize = min(max((idealHeight * 0.57).rounded(), 8), 18)
            height = min(idealHeight, (fontSize / 0.57).rounded(.up))
            horizontalPadding = max(2, (height * 0.10).rounded())
            appIcons = style == .appIcons
        }

        func size(for text: String, width: CGFloat) -> NSSize {
            let minimum = appIcons && text.count > 1 ? height * 1.35 : height
            return NSSize(width: ceil(max(minimum, width + horizontalPadding * 2)), height: height)
        }
    }

    private struct Label {
        let string: NSAttributedString
        let size: NSSize

        init(_ text: String, font: NSFont) {
            string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
            size = string.size()
        }
    }

    private static let fillColor = NSColor(srgbRed: 1, green: 0.25, blue: 0.2, alpha: 0.9)
    let metrics: Metrics
    private let font: NSFont
    private var label: Label
    var text: String { label.string.string }

    init(metrics: Metrics) {
        self.metrics = metrics
        font = NSFont.systemFont(ofSize: metrics.fontSize)
        label = Label("0", font: font)
        let sample = String(repeating: "8", count: Metrics.maxDigits)
        let size = metrics.size(for: sample, width: Label(sample, font: font).size.width)
        super.init(frame: NSRect(origin: .zero, size: size))
    }

    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { frame.size }

    func setText(_ value: String) {
        let next = value.prefix(Metrics.maxDigits + 1).count <= Metrics.maxDigits ? value : ""
        guard next != text else { return }
        label = Label(next, font: font)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let size = metrics.size(for: text, width: label.size.width)
        let rect = NSRect(x: (frame.width - size.width).rounded(), y: 0, width: size.width, height: size.height)
        let radius = rect.height / 2
        Self.fillColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        label.string.draw(at: NSPoint(x: rect.midX - label.size.width / 2, y: rect.midY - label.size.height / 2))
    }
}
