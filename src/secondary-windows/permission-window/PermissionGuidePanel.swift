import Cocoa

enum PermissionGuideControl: String {
    case plus, minus, ok, allow, chooseOverride, add, done, later, toggle, appEntry

    var title: String {
        switch self {
        case .appEntry: return "AltTab"
        case .plus: return "+"
        case .minus: return "−"
        case .ok: return PermissionGuide.okButton
        case .allow: return PermissionGuide.allowButton
        case .chooseOverride: return PermissionGuide.overrideButton
        case .add: return PermissionGuide.addButton
        case .done: return PermissionGuide.doneButton
        case .later: return PermissionGuide.laterButton
        case .toggle: return NSLocalizedString("Screen Recording", comment: "")
        }
    }

    func sample() -> NSView {
        if self == .appEntry { return GuideAppEntry() }
        if self == .toggle {
            let toggle = PermissionIllustratedSwitch()
            toggle.refusesFirstResponder = true
            toggle.setAccessibilityElement(false)
            toggle.controlSize = .mini
            toggle.state = .off
            // Before the popover opens, sizeToFit() can use the regular switch frame.
            toggle.layoutSubtreeIfNeeded()
            toggle.frame.size = toggle.intrinsicContentSize
            return toggle
        }
        let button = PermissionIllustratedButton()
        button.title = title
        button.font = .systemFont(ofSize: NSFont.systemFontSize)
        switch self {
        case .plus, .minus:
            button.image = NSImage(systemSymbolName: self == .plus ? "plus" : "minus", accessibilityDescription: nil)
            button.imagePosition = .imageOnly
            button.symbolConfiguration = .init(pointSize: 12, weight: .regular)
            button.controlSize = .small
        case .add, .done:
            button.showPrimary(minimumWidth: self == .done ? 64 : 80)
            // Leave room for the accent outline outside the identically tinted bezel.
            let holder = NSView(frame: CGRect(origin: .zero, size: button.frame.insetBy(dx: -3, dy: -3).size))
            button.setFrameOrigin(CGPoint(x: 3, y: 3))
            holder.addSubview(button)
            return holder
        case .later:
            if #available(macOS 26, *) { button.borderShape = .capsule }
        case .ok, .allow:
            button.showAction(title, destructive: true)
        default: break
        }
        button.sizeToFit()
        if self == .plus || self == .minus { button.frame.size = CGSize(width: 23, height: 23) }
        if self == .ok { button.frame.size.width = max(53, button.frame.width) }
        return button
    }
}

/// The popover illustrates controls in another window. Only its close button accepts input.
final class PermissionIllustratedButton: NSButton {
    override init(frame: NSRect) {
        super.init(frame: frame)
        bezelStyle = .rounded
        if #available(macOS 26, *) { borderShape = .roundedRectangle }
        refusesFirstResponder = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    func showPrimary(minimumWidth: CGFloat) {
        sizeToFit()
        frame.size.width = max(minimumWidth, frame.width)
        // AppKit mutes default bezels when Settings owns focus. Its borderless button
        // cell accepts a dynamic background without registering Return in the popover.
        isBordered = false
        (cell as? NSButtonCell)?.backgroundColor = .controlAccentColor
        attributedTitle = NSAttributedString(string: title, attributes: [.font: font!, .foregroundColor: NSColor.selectedMenuItemTextColor])
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
    }

    func showAction(_ text: String, destructive: Bool) {
        hasDestructiveAction = destructive
        let color: NSColor = isEnabled ? (destructive ? .systemRed : .labelColor) : .disabledControlTextColor
        attributedTitle = NSAttributedString(string: text, attributes: [.font: font!, .foregroundColor: color])
    }

    override func accessibilityPerformPress() -> Bool { false }
}

private final class PermissionIllustratedSwitch: NSSwitch {
    override func accessibilityPerformPress() -> Bool { false }
}

private final class GuideAppEntry: NSView {
    init() {
        super.init(frame: .zero)
        let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
        let name = NSTextField(labelWithString: "AltTab")
        name.font = .systemFont(ofSize: 13)
        name.sizeToFit()
        let labelSize = CGSize(width: ceil(name.frame.width) + 6, height: ceil(name.frame.height) + 2)
        frame.size = CGSize(width: 8 + 17 + 3 + labelSize.width + 8, height: max(25, labelSize.height + 4))
        let rtl = PermissionGuide.settingsRTL
        icon.frame = CGRect(x: rtl ? frame.width - 25 : 8, y: floor((frame.height - 17) / 2), width: 17, height: 17)
        name.frame = CGRect(origin: CGPoint(x: rtl ? 8 : 28, y: floor((frame.height - labelSize.height) / 2)), size: labelSize)
        addSubviews([icon, name])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        NSColor.controlBackgroundColor.withAlphaComponent(0.82).setFill()
        shape.fill()
        NSColor.separatorColor.setStroke()
        shape.stroke()
    }
}

final class PermissionGuidePanel: NSPanel, SwitcherAuxiliarySurface {
    #if DEBUG
    var hintForQA: String? { bubble.isShown ? content.message : nil }
    var anchorForQA: CGRect? { bubble.isShown ? presentation?.anchor : nil }
    #endif

    var dismissGuide: (() -> Void)?
    private let bubble = NSPopover()
    private let content = PermissionGuideContent(frame: CGRect(x: 0, y: 0, width: 240, height: 66))
    private var appearanceObservation: NSKeyValueObservation?
    private var displayOptions: NSObjectProtocol?
    private var presentation: Presentation?
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private struct Presentation: Equatable {
        let anchor: CGRect
        let size: CGSize
        let edge: NSRectEdge
    }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.modalPanel.rawValue + 1)
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        animationBehavior = .none
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle, .transient]
        contentView = NSView()
        bubble.behavior = .applicationDefined
        bubble.animates = false
        let controller = NSViewController()
        controller.view = content
        appearanceObservation = NSApplication.shared.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] app, _ in
            self?.bubble.appearance = app.effectiveAppearance
        }
        bubble.contentViewController = controller
        content.closeButton.target = self
        content.closeButton.action = #selector(closeGuide)
        content.hoverChanged = { [weak self] in self?.updateAppearance() }
        displayOptions = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in self?.updateAppearance() }
    }

    deinit {
        if let displayOptions { NSWorkspace.shared.notificationCenter.removeObserver(displayOptions) }
    }

    override func orderOut(_ sender: Any?) {
        guard isVisible || bubble.isShown else { return }
        presentation = nil
        content.setActive(false)
        if bubble.isShown { bubble.close() }
        if isVisible { super.orderOut(sender) }
    }

    func present(_ message: String, target: CGRect, sheet: CGRect, screen: CGRect, sides: [PermissionGuideLayout.Side],
                 controls: [PermissionGuideControl], illustratesOK: Bool) {
        content.configure(message, controls, illustratesOK)
        var candidates = sides.map { ($0, target) }
        if illustratesOK {
            candidates = PermissionGuideLayout.reviewAnchors(around: sheet, rightToLeft: PermissionGuide.settingsRTL)
        }
        for (side, anchor) in candidates {
            let width: CGFloat
            switch side {
            case .left: width = anchor.minX - screen.minX - 32
            case .right: width = screen.maxX - anchor.maxX - 32
            default: width = screen.width - 18
            }
            guard width >= content.minimumWidth else { continue }
            let size = content.size(maxWidth: width)
            guard PermissionGuideLayout.fits(size, near: anchor, in: screen, on: side) else { continue }
            let edge: NSRectEdge
            switch side {
            case .above: edge = .maxY
            case .below: edge = .minY
            case .left: edge = .minX
            case .right: edge = .maxX
            }
            show(.init(anchor: anchor, size: size, edge: edge))
            guard illustratesOK, let actual = content.window?.frame else { return }
            // AppKit can flip the requested edge. Reject a bubble that landed on the
            // opposite side of its anchor before trying the next exterior position.
            let outside: Bool
            switch side {
            case .right: outside = actual.minX >= anchor.minX - 4
            case .left: outside = actual.maxX <= anchor.maxX + 4
            case .above: outside = actual.minY >= anchor.minY - 4
            case .below: outside = actual.maxY <= anchor.maxY + 4
            }
            if outside { return }
            orderOut(nil)
        }
        let visible = target.intersection(screen)
        guard !visible.isEmpty, !visible.isNull, screen.width >= content.minimumWidth + 16 else { orderOut(nil); return }
        let size = content.size(maxWidth: screen.width - 16)
        guard size.height + 16 <= screen.height else { orderOut(nil); return }
        show(.init(anchor: visible, size: size, edge: .maxY))
    }

    private func show(_ next: Presentation) {
        guard presentation != next || !bubble.isShown else { return }
        if bubble.isShown && presentation?.edge != next.edge { bubble.close() }
        presentation = next
        if frame != next.anchor { setFrame(next.anchor, display: false) }
        if !isVisible { orderFrontRegardless() }
        content.frame.size = next.size
        bubble.contentSize = next.size
        guard let view = contentView else { return }
        bubble.show(relativeTo: view.bounds, of: view, preferredEdge: next.edge)
        guard let window = content.window else { return }
        window.hidesOnDeactivate = false
        window.level = level
        if let panel = window as? NSPanel { panel.becomesKeyOnlyIfNeeded = true }
        if let chrome = window.contentView?.superview ?? window.contentView { keepMaterialActive(in: chrome) }
        updateAppearance()
    }

    private func keepMaterialActive(in view: NSView) {
        if let effect = view as? NSVisualEffectView { effect.state = .active }
        view.subviews.forEach { keepMaterialActive(in: $0) }
    }

    private func updateAppearance() {
        guard bubble.isShown, let window = content.window else { return }
        let over = window.convertToScreen(content.convert(content.bounds, to: nil)).contains(NSEvent.mouseLocation)
        content.closeButton.isHidden = !over
        content.setActive(true)
    }

    @objc private func closeGuide() { dismissGuide?() }
}

private class GuideHoverView: NSView {
    var hoverChanged: (() -> Void)?
    private var tracking: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hoverChanged?() }
    override func mouseExited(with event: NSEvent) { hoverChanged?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class PermissionGuideContent: GuideHoverView {
    let closeButton = NSButton()
    private let rabbit = ProMascotView()
    private let example = PermissionReviewExample()
    private let instruction = NSTextView()
    private var samples = [(index: Int, view: NSView, outline: CALayer)]()
    private var naturalTextWidth: CGFloat = 0
    private(set) var message = ""
    private var template: String?
    private var controls = [PermissionGuideControl]()
    private var review = false
    private let rtl = Locale.characterDirection(forLanguage: Bundle.main.preferredLocalizations.first ?? "en") == .rightToLeft
    private let horizontalInset: CGFloat = 18
    private let verticalInset: CGFloat = 12
    private var textInset: CGFloat { horizontalInset + 34 + 8 }
    var minimumWidth: CGFloat {
        let widest = samples.map { $0.view.frame.width }.max() ?? 0
        return max(review ? example.minimumWidth + 2 * horizontalInset : 0, textInset + widest + horizontalInset + 5)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateOutlineColors), name: NSColor.systemColorsDidChangeNotification, object: nil)
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = CGSize(width: 0, height: -1)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
        rabbit.wantsLayer = true
        rabbit.shadow = shadow
        rabbit.setAccessibilityElement(false)
        instruction.drawsBackground = false
        instruction.isEditable = false
        instruction.isSelectable = false
        instruction.isHorizontallyResizable = false
        instruction.isVerticallyResizable = false
        instruction.textContainerInset = .zero
        instruction.textContainer?.lineFragmentPadding = 0
        instruction.textContainer?.widthTracksTextView = false
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: NSLocalizedString("Close", comment: ""))
        closeButton.isBordered = false
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.refusesFirstResponder = true
        closeButton.isHidden = true
        addSubviews([rabbit, instruction, example, closeButton])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ text: String, _ symbols: [PermissionGuideControl], _ showsExample: Bool) {
        guard template != text || controls != symbols || review != showsExample else { return }
        template = text
        controls = symbols
        message = String(format: text, arguments: symbols.map(\.title))
        review = showsExample
        example.isHidden = !review
        samples.forEach { $0.view.removeFromSuperview() }
        samples.removeAll()
        naturalTextWidth = 0
        // A Settings label can occur inside another label (e.g. Hebrew OK begins the final button’s title).
        let marked = String(format: text, arguments: symbols.map { "{\($0.rawValue)}" })
        let attributed = NSMutableAttributedString(string: "")
        for (i, line) in marked.components(separatedBy: "\n").enumerated() {
            if i > 0 { attributed.append(NSAttributedString(string: "\n")) }
            naturalTextWidth = max(naturalTextWidth, appendInstruction(line, symbols: symbols, to: attributed))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.baseWritingDirection = rtl ? .rightToLeft : .leftToRight
        paragraph.alignment = rtl ? .right : .left
        paragraph.paragraphSpacing = 6
        paragraph.lineSpacing = 3
        attributed.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: attributed.length))
        instruction.textStorage?.setAttributedString(attributed)
        updateOutlineColors()
        if window?.isVisible == true { setActive(true) }
        instruction.setAccessibilityValue(message)
        setAccessibilityChildren([instruction, closeButton])
        needsLayout = true
    }

    private func appendInstruction(_ line: String, symbols: [PermissionGuideControl], to output: NSMutableAttributedString) -> CGFloat {
        let source = line as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.textColor]
        var offset = 0
        var width: CGFloat = 0
        func appendText(_ string: String) {
            let text = NSAttributedString(string: string, attributes: attributes)
            output.append(text)
            width += text.size().width
        }
        let matches = symbols.compactMap { symbol -> (NSRange, PermissionGuideControl)? in
            let range = source.range(of: "{\(symbol.rawValue)}")
            return range.location == NSNotFound ? nil : (range, symbol)
        }.sorted { $0.0.location < $1.0.location }
        for (range, symbol) in matches {
            appendText(source.substring(with: NSRange(location: offset, length: range.location - offset)))
            let view = symbol.sample()
            let size = view.frame.size
            let attachment = NSTextAttachment()
            attachment.bounds = CGRect(x: 0, y: 5 - size.height / 2, width: size.width + 4, height: size.height)
            attachment.image = NSImage(size: attachment.bounds.size)
            view.wantsLayer = true
            let outline = CALayer()
            outline.opacity = 0
            outline.borderWidth = 1.5
            outline.zPosition = 1
            let capsule = symbol == .appEntry || symbol == .toggle || symbol == .later
            let primary = symbol == .done || symbol == .add
            let verticalInset: CGFloat = capsule || primary ? 0 : 1
            outline.frame = view.bounds.insetBy(dx: 0, dy: verticalInset)
            outline.cornerRadius = capsule ? outline.bounds.height / 2 : (primary ? 9 : 5)
            view.layer?.addSublayer(outline)
            samples.append((output.length, view, outline))
            output.append(NSAttributedString(attachment: attachment))
            addSubview(view)
            width += size.width + 4
            offset = NSMaxRange(range)
        }
        appendText(source.substring(from: offset))
        return width
    }

    private func textHeight(at width: CGFloat) -> CGFloat {
        guard let manager = instruction.layoutManager, let container = instruction.textContainer else { return .zero }
        container.containerSize = CGSize(width: max(1, width), height: .greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        return ceil(manager.usedRect(for: container).height)
    }

    func size(maxWidth: CGFloat) -> CGSize {
        let natural = ceil(naturalTextWidth) + textInset + horizontalInset + 2
        let ideal = max(natural, review ? example.preferredWidth + 2 * horizontalInset : minimumWidth)
        let width = min(maxWidth, ideal)
        let row = max(34, textHeight(at: width - textInset - horizontalInset))
        return CGSize(width: width, height: row + 2 * verticalInset + (review ? PermissionReviewExample.height + 13 : 0))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.withAlphaComponent(0.94).setFill()
        dirtyRect.fill()
    }

    private func rect(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
        PermissionGuideLayout.directionalFrame(CGRect(x: x, y: y, width: width, height: height), in: bounds, rightToLeft: rtl)
    }

    override func layout() {
        super.layout()
        let width = max(1, bounds.width - textInset - horizontalInset)
        let height = textHeight(at: width)
        let rowMid = bounds.maxY - verticalInset - max(34, height) / 2
        rabbit.frame = rect(x: horizontalInset, y: rowMid - 17, width: 34, height: 34)
        instruction.frame = rect(x: textInset, y: floor(rowMid - height / 2), width: width, height: height)
        if review, let manager = instruction.layoutManager, manager.numberOfGlyphs > 0 {
            let first = convert(manager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil), from: instruction)
            rabbit.frame = rect(x: horizontalInset, y: first.midY - 15, width: 30, height: 30)
        }
        for (index, sample, _) in samples {
            guard let manager = instruction.layoutManager, let container = instruction.textContainer else { continue }
            let glyph = manager.glyphIndexForCharacter(at: index)
            let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let location = manager.location(forGlyphAt: glyph)
            // TextKit places the attachment glyph at its bottom edge in the flipped text view.
            // The line fragment also includes spacing before the next instruction.
            let attachment = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            let rect = CGRect(x: attachment.minX + 2, y: line.minY + location.y - sample.frame.height,
                width: sample.frame.width, height: sample.frame.height)
            sample.frame = convert(rect, from: instruction)
        }
        closeButton.frame = rect(x: bounds.maxX - 21, y: bounds.maxY - 24, width: 18, height: 18)
        if review { example.frame = CGRect(x: horizontalInset, y: verticalInset, width: bounds.width - 2 * horizontalInset, height: PermissionReviewExample.height) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let view = super.hitTest(point) else { return nil }
        return view === closeButton || view.isDescendant(of: closeButton) ? view : self
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateOutlineColors()
    }

    @objc private func updateOutlineColors() {
        withDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            samples.forEach { $0.outline.borderColor = NSColor.controlAccentColor.cgColor }
            CATransaction.commit()
        }
    }

    func setActive(_ active: Bool) {
        example.setRunning(active && review)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let start = CACurrentMediaTime()
        let slot = 1.65
        let duration = Double(samples.count) * slot + 0.35
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for (index, sample) in samples.enumerated() {
            let outline = sample.outline
            outline.opacity = active && reduceMotion ? 0.75 : 0
            guard active && !reduceMotion else { outline.removeAnimation(forKey: "highlight"); continue }
            guard outline.animation(forKey: "highlight") == nil else { continue }
            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.values = [0, 0.95, 0.95, 0, 0]
            pulse.keyTimes = [0, 0.45 / duration, 0.9 / duration, 1.55 / duration, 1].map { NSNumber(value: $0) }
            pulse.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 4)
            pulse.duration = duration
            pulse.beginTime = outline.convertTime(start, from: nil) + Double(index) * slot
            pulse.repeatCount = .infinity
            outline.add(pulse, forKey: "highlight")
        }
    }
}
