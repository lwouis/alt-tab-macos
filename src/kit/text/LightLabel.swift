import Cocoa

struct HighlightedText {
    let string: String
    private(set) var ranges = [NSRange]()

    init(_ string: String, matching matches: [Range<Int>] = []) {
        self.string = string
        setMatches(matches)
    }

    @discardableResult
    mutating func setMatches(_ matches: [Range<Int>]) -> Bool {
        let next = matches.compactMap { span -> NSRange? in
            guard !span.isEmpty, span.lowerBound >= 0, span.upperBound <= string.utf8.count,
                  let start = string.index(string.startIndex, offsetBy: span.lowerBound, limitedBy: string.endIndex),
                  let end = string.index(start, offsetBy: span.count, limitedBy: string.endIndex) else { return nil }
            return NSRange(start..<end, in: string)
        }
        guard next != ranges else { return false }
        ranges = next
        return true
    }

    func attributed(_ attributes: [NSAttributedString.Key: Any] = [:], inlineBackground: Bool = false) -> NSAttributedString {
        guard !ranges.isEmpty else { return NSAttributedString(string: string, attributes: attributes) }
        let text = NSMutableAttributedString(string: string, attributes: attributes)
        for range in ranges {
            text.addAttribute(.foregroundColor, value: Appearance.searchMatchForegroundColor, range: range)
            if inlineBackground {
                text.addAttribute(.backgroundColor, value: Appearance.searchMatchHighlightColor, range: range)
            }
        }
        return text
    }

    enum Placement { case label, field }

    func backgrounds(for text: NSAttributedString, in rect: CGRect, placement: Placement, rtl: Bool,
                     lines: Int, mode: NSLineBreakMode) -> [CGRect] {
        guard !ranges.isEmpty, rect.width > 0, rect.height > 0, text.string.utf8.elementsEqual(string.utf8) else { return [] }
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: rect.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.maximumNumberOfLines = lines
        container.lineBreakMode = mode
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let y = placement == .field ? rect.minY + max(0, (rect.height - layout.usedRect(for: container).height) / 2) : rect.minY
        let trim: CGFloat = placement == .field ? 1.4 : 1
        var rects = [CGRect]()
        for range in ranges {
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphs.length > 0 else { continue }
            layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { bounds, _ in
                var box = bounds.offsetBy(dx: rect.minX, dy: y)
                box = placement == .field ? box.insetBy(dx: -1.5, dy: -0.8) : box.insetBy(dx: -2, dy: -1)
                if !rtl { box.origin.x += trim }
                box.size.width = max(box.width - trim, 0.5)
                rects.append(box)
            }
        }
        return rects
    }
}

// NSTextField repeats cell layout on key-window changes even for static table labels.
final class LightLabel: NSView {
    private var text: HighlightedText
    var stringValue: String { text.string }
    var highlightRanges: [NSRange] { text.ranges }
    private var measurement: (width: CGFloat, size: NSSize)?

    var textColor: NSColor = .labelColor {
        didSet { if textColor != oldValue { needsDisplay = true } }
    }
    var font = NSFont.systemFont(ofSize: NSFont.systemFontSize) {
        didSet { if font != oldValue { invalidateMeasurement() } }
    }
    var alignment: NSTextAlignment = .left {
        didSet { if alignment != oldValue { needsDisplay = true } }
    }
    var lineBreakMode: NSLineBreakMode = .byTruncatingTail {
        didSet { if lineBreakMode != oldValue { invalidateMeasurement() } }
    }
    var maximumNumberOfLines = 1 {
        didSet { if maximumNumberOfLines != oldValue { invalidateMeasurement() } }
    }

    init(_ string: String) {
        text = HighlightedText(string)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(string)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func isAccessibilityElement() -> Bool { true }

    func highlight(_ matches: [Range<Int>]) {
        if text.setMatches(matches) { needsDisplay = true }
    }

    private func invalidateMeasurement() {
        measurement = nil
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private func renderedText() -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = lineBreakMode
        return text.attributed([.font: font, .foregroundColor: textColor, .paragraphStyle: style])
    }

    override var intrinsicContentSize: NSSize {
        let width = maximumNumberOfLines == 1 ? 0 : bounds.width
        if let measurement, measurement.width == width { return measurement.size }
        let size: NSSize
        if stringValue.isEmpty {
            size = NSSize(width: 0, height: ceil(font.ascender - font.descender))
        } else if maximumNumberOfLines == 1 {
            let measured = renderedText().size()
            size = NSSize(width: ceil(measured.width), height: ceil(measured.height))
        } else {
            let limit = NSSize(width: width > 0 ? width : 10000, height: .greatestFiniteMagnitude)
            let rect = renderedText().boundingRect(with: limit, options: [.usesLineFragmentOrigin, .usesFontLeading])
            size = NSSize(width: ceil(rect.width), height: ceil(rect.height))
        }
        measurement = (width, size)
        return size
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !stringValue.isEmpty else { return }
        let attributed = renderedText()
        var rect = bounds
        if maximumNumberOfLines == 1 {
            let height = attributed.size().height
            rect = NSRect(x: 0, y: max(0, (bounds.height - height) / 2), width: bounds.width, height: height)
        }
        if !text.ranges.isEmpty {
            Appearance.searchMatchHighlightColor.setFill()
            for box in text.backgrounds(for: attributed, in: rect, placement: .label,
                                        rtl: userInterfaceLayoutDirection == .rightToLeft,
                                        lines: maximumNumberOfLines, mode: lineBreakMode) {
                NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
            }
        }
        attributed.draw(in: rect)
    }
}
