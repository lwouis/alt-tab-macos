import Cocoa

enum ProGradient {
    static let colors: [CGColor] = [
        NSColor(red: 0xFF / 255.0, green: 0x44 / 255.0, blue: 0x88 / 255.0, alpha: 1).cgColor,
        NSColor(red: 0x44 / 255.0, green: 0x88 / 255.0, blue: 0xFF / 255.0, alpha: 1).cgColor,
        NSColor(red: 0x66 / 255.0, green: 0xCC / 255.0, blue: 0xFF / 255.0, alpha: 1).cgColor,
    ]
    static let locations: [NSNumber] = [0.0, 0.5, 1.0]
    // 36° CCW from horizontal → direction (cos36°, sin36°) ≈ (0.809, 0.588)
    static let startPoint = CGPoint(x: 0.5 - 0.5 * 0.809, y: 0.5 - 0.5 * 0.588)
    static let endPoint = CGPoint(x: 0.5 + 0.5 * 0.809, y: 0.5 + 0.5 * 0.588)
    static let representativeColor = NSColor(red: 0xFF / 255.0, green: 0x44 / 255.0, blue: 0x88 / 255.0, alpha: 1)
    private static let shineAnimationKey = "shine"
    #if DEBUG
    static var animationsDisabledForQa = false
    #endif

    static func makeLayer(alpha: CGFloat = 1, flipped: Bool = false) -> CAGradientLayer {
        let g = CAGradientLayer()
        g.colors = alpha == 1 ? colors : colors.map { $0.copy(alpha: alpha) ?? $0 }
        g.locations = locations
        setEndpoints(on: g, flipped: flipped)
        return g
    }

    static func playShine(over layer: CALayer) {
        #if DEBUG
        guard !animationsDisabledForQa else { return }
        #endif
        guard layer.sublayers?.contains(where: { $0.animation(forKey: shineAnimationKey) != nil }) != true else { return }
        let size = layer.bounds.size
        let shine = CAGradientLayer()
        shine.colors = [
            NSColor.white.withAlphaComponent(0).cgColor,
            NSColor.white.withAlphaComponent(0.3).cgColor,
            NSColor.white.withAlphaComponent(0).cgColor,
        ]
        shine.locations = [0, 0.5, 1]
        shine.startPoint = CGPoint(x: 0, y: 0.5)
        shine.endPoint = CGPoint(x: 1, y: 0.5)
        shine.frame = CGRect(x: -size.width, y: 0, width: size.width, height: size.height)
        layer.addSublayer(shine)
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = -size.width / 2
        animation.toValue = size.width + size.width / 2
        animation.duration = 0.6
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { shine.removeFromSuperlayer() }
        shine.add(animation, forKey: shineAnimationKey)
        CATransaction.commit()
    }

    static func setEndpoints(on layer: CAGradientLayer, flipped: Bool) {
        if flipped {
            layer.startPoint = CGPoint(x: startPoint.x, y: 1 - startPoint.y)
            layer.endPoint = CGPoint(x: endPoint.x, y: 1 - endPoint.y)
        } else {
            layer.startPoint = startPoint
            layer.endPoint = endPoint
        }
    }

    static func makeGradientTextImage(_ string: String, font: NSFont) -> NSImage {
        let text = NSAttributedString(string: string, attributes: [.font: font])
        let measured = text.size()
        let size = NSSize(width: ceil(measured.width), height: ceil(measured.height))
        return NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.saveGState()
            let line = CTLineCreateWithAttributedString(text as CFAttributedString)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
            ctx.textPosition = CGPoint(x: 0, y: descent)
            ctx.setTextDrawingMode(.clip)
            CTLineDraw(line, ctx)
            let cs = CGColorSpaceCreateDeviceRGB()
            if let gradient = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: [0, 0.5, 1]) {
                let start = CGPoint(x: size.width * startPoint.x, y: size.height * startPoint.y)
                let end = CGPoint(x: size.width * endPoint.x, y: size.height * endPoint.y)
                ctx.drawLinearGradient(gradient, start: start, end: end,
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            ctx.restoreGState()
            return true
        }
    }

    static func makeProTextAttachment(font: NSFont, baselineOffset: CGFloat = 0) -> NSAttributedString {
        return makeGradientTextAttachment(ProBadgeView.proLabel, font: font, baselineOffset: baselineOffset)
    }

    static func makeGradientTextAttachment(_ string: String, font: NSFont, baselineOffset: CGFloat = 0) -> NSAttributedString {
        let image = makeGradientTextImage(string, font: font)
        let text = NSAttributedString(string: string, attributes: [.font: font])
        let line = CTLineCreateWithAttributedString(text as CFAttributedString)
        var descent: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, nil, &descent, nil)
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: -descent, width: image.size.width, height: image.size.height)
        let result = NSMutableAttributedString(attachment: attachment)
        if baselineOffset != 0 {
            result.addAttribute(.baselineOffset, value: baselineOffset, range: NSRange(location: 0, length: result.length))
        }
        return result
    }
}

enum SegmentSymbol {
    static let pointSize: CGFloat = 13
    static let margin: CGFloat = 1
    // AppKit's gap is measured between the image bounds and the label, before accounting for the glyph's transparent margin.
    static let appKitGap: CGFloat = 2
    static let extraGap: CGFloat = 1.5

    static func spacing(glyphWidth: CGFloat, labelWidth: CGFloat, availableWidth: CGFloat) -> (before: CGFloat, after: CGFloat) {
        let room = max(0, min(2 * margin + extraGap, availableWidth - glyphWidth - appKitGap - labelWidth))
        let before = min(margin, room / 2)
        return (before, room - before)
    }
}

class NotAdvisedButton: NSButton {
    convenience init(_ title: String) {
        self.init(title: title, target: nil, action: nil)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: NSColor.secondaryLabelColor,
            .font: NSFont.systemFont(ofSize: 11),
        ])
    }
}

class DynamicColorImageView: NSImageView {
    var colorProvider: (() -> NSColor)?
    override func viewWillDraw() {
        super.viewWillDraw()
        if let newColor = colorProvider?(), contentTintColor != newColor {
            contentTintColor = newColor
        }
    }
}

class ProBadgeView: NSView {
    static let segmentTrailingPadding: CGFloat = 4

    static let proLabel = NSLocalizedString("Pro", comment: "")

    final class SegmentOverlay {
        private weak var control: NSSegmentedControl?
        private let index: Int
        let badge: ProBadgeView
        let icon: NSImageView
        let label: NSTextField

        fileprivate init(_ control: NSSegmentedControl, index: Int, badge: ProBadgeView, icon: NSImageView, label: NSTextField) {
            self.control = control
            self.index = index
            self.badge = badge
            self.icon = icon
            self.label = label
            badge.onWindowKeyChanged = { [weak self] in self?.refresh() }
        }

        func select(_ selection: Int) {
            control?.selectedSegment = selection
            refresh()
        }

        func refresh() {
            guard let control else { return }
            badge.setSelected(control.selectedSegment == index)
            icon.needsDisplay = true
            label.needsDisplay = true
        }
    }

    static func segmentColorProvider(for segmentedControl: NSSegmentedControl, segmentIndex: Int) -> () -> NSColor {
        return { [weak segmentedControl] in
            guard let seg = segmentedControl else { return .controlTextColor }
            let isSelected = seg.selectedSegment == segmentIndex
            let isKey = seg.window?.isKeyWindow ?? false
            return (isSelected && isKey) ? .alternateSelectedControlTextColor : .controlTextColor
        }
    }

    static func attachToLastSegment(of segmentedControl: NSSegmentedControl, label: String, symbol: Symbols) -> SegmentOverlay? {
        guard segmentedControl.segmentCount > 0 else { return nil }
        let segmentIndex = segmentedControl.segmentCount - 1
        let selected = segmentedControl.selectedSegment == segmentIndex
        segmentedControl.setLabel("", forSegment: segmentIndex)
        segmentedControl.setImage(nil, forSegment: segmentIndex)
        segmentedControl.setToolTip(label, forSegment: segmentIndex)
        let segmentLeading = (0..<segmentIndex).reduce(CGFloat(0)) { $0 + segmentedControl.width(forSegment: $1) }
        let colorProvider = segmentColorProvider(for: segmentedControl, segmentIndex: segmentIndex)
        let iconView = DynamicColorImageView()
        iconView.colorProvider = colorProvider
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSImage.fromSymbol(symbol, pointSize: SegmentSymbol.pointSize, margin: SegmentSymbol.margin)
        iconView.contentTintColor = colorProvider()
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        let textLabel = DynamicColorTextField(labelWithString: label)
        textLabel.colorProvider = colorProvider
        textLabel.translatesAutoresizingMaskIntoConstraints = false
        textLabel.font = segmentedControl.font
        textLabel.textColor = colorProvider()
        textLabel.lineBreakMode = .byTruncatingTail
        textLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let badge = ProBadgeView()
        badge.setSelected(selected)
        segmentedControl.addSubview(iconView)
        segmentedControl.addSubview(textLabel)
        segmentedControl.addSubview(badge)
        let segmentWidth = segmentedControl.width(forSegment: segmentIndex)
        let glyphWidth = max(0, iconView.fittingSize.width - 2 * SegmentSymbol.margin)
        let textWidth = textLabel.fittingSize.width
        let badgeWidth = badge.fittingSize.width
        let availableWidth = max(0, segmentWidth - badgeWidth - 3 * segmentTrailingPadding)
        let spacing = SegmentSymbol.spacing(glyphWidth: glyphWidth, labelWidth: textWidth, availableWidth: availableWidth)
        let symbolWidth = spacing.before + glyphWidth + spacing.after + SegmentSymbol.appKitGap
        let contentWidth = symbolWidth + textWidth
        let maxContentRightEdge = segmentWidth - badgeWidth - segmentTrailingPadding
        let centerOffset = (segmentWidth - contentWidth) / 2
        let leadingOffset: CGFloat
        if centerOffset + contentWidth <= maxContentRightEdge {
            leadingOffset = segmentLeading + centerOffset
        } else {
            leadingOffset = segmentLeading + max(maxContentRightEdge - contentWidth, 2 * segmentTrailingPadding)
        }
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: segmentedControl.leadingAnchor, constant: leadingOffset + spacing.before - SegmentSymbol.margin),
            iconView.centerYAnchor.constraint(equalTo: segmentedControl.centerYAnchor),
            textLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: spacing.after - SegmentSymbol.margin + SegmentSymbol.appKitGap),
            textLabel.centerYAnchor.constraint(equalTo: segmentedControl.centerYAnchor),
            textLabel.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor),
            textLabel.widthAnchor.constraint(lessThanOrEqualToConstant: max(0, availableWidth - symbolWidth)),
            badge.centerYAnchor.constraint(equalTo: segmentedControl.centerYAnchor),
            badge.trailingAnchor.constraint(equalTo: segmentedControl.trailingAnchor, constant: -segmentTrailingPadding),
        ])
        return SegmentOverlay(segmentedControl, index: segmentIndex, badge: badge, icon: iconView, label: textLabel)
    }

    private let label = NSTextField(labelWithString: ProBadgeView.proLabel)
    private let fillGradient = ProGradient.makeLayer(alpha: 0.1)
    private let borderGradient = ProGradient.makeLayer(alpha: 0.7)
    private let textGradient = ProGradient.makeLayer(alpha: 1)
    private let borderMask = CAShapeLayer()
    private let textMask = CATextLayer()
    private(set) var isSelectedState = false
    private var windowObservers = [NSObjectProtocol]()
    var onWindowKeyChanged: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        SettingsSearchIndex.registerString(ProBadgeView.proLabel)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 4
        label.font = NSFont.systemFont(ofSize: 9, weight: .semibold)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.alphaValue = 0
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
        fillGradient.cornerRadius = 4
        borderMask.fillColor = NSColor.clear.cgColor
        borderMask.strokeColor = NSColor.white.cgColor
        borderMask.lineWidth = 1
        borderGradient.mask = borderMask
        textMask.string = ProBadgeView.proLabel
        textMask.font = NSFont.systemFont(ofSize: 9, weight: .semibold)
        textMask.fontSize = 9
        textMask.foregroundColor = NSColor.white.cgColor
        textMask.alignmentMode = .center
        textMask.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        textGradient.mask = textMask
        layer?.addSublayer(fillGradient)
        layer?.addSublayer(borderGradient)
        layer?.addSublayer(textGradient)
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        caTransaction {
            let b = bounds
            fillGradient.frame = b
            borderGradient.frame = b
            borderMask.frame = b
            borderMask.path = CGPath(roundedRect: b.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
            textGradient.frame = b
            let labelFrame = label.frame
            textMask.frame = labelFrame.isEmpty ? b : labelFrame
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers = observeWindowKeyChanges(replacing: windowObservers) { [weak self] in self?.updateColors() }
        // Lazy preference panes can attach after the window becomes key and miss the notification.
        updateColors()
        needsLayout = true
    }

    func setSelected(_ selected: Bool) {
        guard isSelectedState != selected else { return }
        isSelectedState = selected
        updateColors()
    }

    private var isWindowKey: Bool { window?.isKeyWindow ?? false }

    private func updateColors() {
        onWindowKeyChanged?()
        caTransaction {
            if isSelectedState && isWindowKey {
                let white = NSColor.white
                layer?.borderWidth = 1
                layer?.borderColor = white.withAlphaComponent(0.5).cgColor
                layer?.backgroundColor = white.withAlphaComponent(0.15).cgColor
                fillGradient.isHidden = true
                borderGradient.isHidden = true
                textGradient.isHidden = true
                label.textColor = white.withAlphaComponent(0.97)
                label.alphaValue = 1
            } else {
                layer?.borderWidth = 0
                layer?.borderColor = nil
                layer?.backgroundColor = nil
                fillGradient.isHidden = false
                borderGradient.isHidden = false
                textGradient.isHidden = false
                label.alphaValue = 0
            }
        }
    }
}
