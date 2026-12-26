import Cocoa
import Carbon.HIToolbox
import ShortcutRecorder

enum OnboardingPopover {
    private typealias Page = OnboardingPresentation.Page
    private static let presentation: OnboardingPresentation = OnboardingPresentation(present: present)

    #if DEBUG
    static func closeForQa() { presentation.close() }

    static func ownsForQa(_ window: NSWindow) -> Bool {
        presentation.current?.popover.contentViewController?.view.window === window
    }

    static func showForQa(completion: Bool) {
        guard Menubar.isInitialized else { return }
        presentation.begin(completion ? .completion : .shortcut, announcesTrial: true)
    }
    #endif

    static func show(announcesTrial: Bool) -> Bool {
        guard Menubar.isInitialized else { return false }
        let used = UserDefaults.standard.bool(forKey: "onboardingShortcutUsed")
        presentation.begin(used ? .completion : .shortcut, announcesTrial: announcesTrial)
        return true
    }

    static func switcherWasSummoned() { presentation.switcherWasSummoned() }
    static func switcherWasDismissed() { presentation.switcherWasDismissed() }

    private static func present(_ page: Page) {
        let popover = page.popover
        popover.behavior = .applicationDefined
        popover.delegate = UndismissablePopover.shared
        switch page.step {
        case .shortcut:
            let view = makeTryItView(page)
            guard presentation.current === page else { return }
            popover.present(view, from: Menubar.statusItem)
        case .completion:
            Preferences.set("onboardingShortcutUsed", "true", false)
            LicenseManager.shared.refreshState()
            let trialEnd = trialEndIfNeeded(page)
            let tick = SuccessTickView()
            let view = makeDoneView(page, trialEnd, tick)
            guard presentation.current === page else { return }
            popover.present(view, from: Menubar.statusItem, onShown: { [weak page] in
                guard let page, presentation.current === page else { return }
                if trialEnd != nil { ProTransitionManager.shared.hasSeenWelcome = true }
                celebrate(tick)
            })
        }
    }

    private static func trialEndIfNeeded(_ page: Page) -> Date? {
        guard page.announcesTrial, case .trial = LicenseManager.shared.state else { return nil }
        return LicenseManager.shared.trialEndDate
    }

    private static func celebrate(_ tick: SuccessTickView) {
        guard let window = tick.window, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        tick.pop()
        ConfettiBurst.fire(around: window.convertToScreen(tick.convert(tick.bounds, to: nil)), above: window)
    }

    private static func chooseStyle(_ page: Page) {
        guard presentation.accept(page) else { return }
        Preferences.markSettingsWindowShownOnFirstLaunch()
        ProTransitionManager.shared.state.onboardingInProgress = false
        ProTransitionManager.shared.onAppLaunchComplete()
        App.showAndCenterSettingsWindow()
        SettingsWindow.shared?.navigateToSection(.appearance)
    }

    private static func refreshKeys(_ event: NSEvent, hold: KeycapView, next: KeycapView) {
        let holdFlags = Preferences.shortcut(ShortcutSlot.first.key(.holdShortcut))?.modifierFlags ?? .option
        hold.isPressed = !holdFlags.isEmpty && event.modifierFlags.intersection(.deviceIndependentFlagsMask).isSuperset(of: holdFlags)
        guard event.type != .flagsChanged else { return }
        let nextKeyCode = Preferences.shortcut(ShortcutSlot.first.key(.nextWindowShortcut))?.carbonKeyCode ?? UInt32(kVK_Tab)
        guard UInt32(event.keyCode) == nextKeyCode else { return }
        next.isPressed = event.type == .keyDown
    }

    private static func makeTryItView(_ page: Page) -> NSView {
        let title = OnboardingLayout.title(NSLocalizedString("AltTab is ready", comment: "Onboarding popover"))
        let hold = KeycapWithCaption(NSLocalizedString("hold", comment: "Onboarding popover, above the key to keep down"), OnboardingLayout.holdGlyphs)
        let plus = OnboardingLayout.plusSign()
        let press = KeycapWithCaption(NSLocalizedString("press", comment: "Onboarding popover, above the key to press"), OnboardingLayout.nextGlyphs)
        let keys = NSStackView(views: [hold.stack, plus, press.stack])
        keys.translatesAutoresizingMaskIntoConstraints = false
        keys.alignment = .bottom
        keys.spacing = 10
        plus.centerYAnchor.constraint(equalTo: hold.key.centerYAnchor).isActive = true
        let stack = NSStackView(views: [title, keys, OnboardingLayout.tryItNow()])
        stack.spacing = 16
        let view = OnboardingLayout.root(stack)
        if presentation.current === page {
            page.observeShortcut { [hold = hold.key, next = press.key] event in
                refreshKeys(event, hold: hold, next: next)
            }
        }
        return view
    }

    private static func makeDoneView(_ page: Page, _ trialEnd: Date?, _ tick: SuccessTickView) -> NSView {
        let title = OnboardingLayout.title(NSLocalizedString("That's it", comment: "Onboarding popover, once the shortcut was used"))
        let reminder = pressAnyTime()
        let button = AccentButton(NSLocalizedString("Choose a style", comment: "Onboarding popover; opens Settings on Appearance")) { [weak page] in
            if let page { chooseStyle(page) }
        }
        let trial = trialEnd.map { TrialCard($0) }
        let stack = NSStackView(views: [tick, title, reminder, trial, button].compactMap { $0 })
        stack.spacing = 8
        stack.setCustomSpacing(14, after: tick)
        stack.setCustomSpacing(14, after: title)
        stack.setCustomSpacing(18, after: reminder)
        if let trial {
            trial.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        stack.setCustomSpacing(22, after: trial ?? reminder)
        // wider when the sentence needs it (French, Russian), rather than cutting it off
        return OnboardingLayout.root(stack, width: max(290, reminder.fittingSize.width + 2 * OnboardingLayout.horizontalInset))
    }

    private static func pressAnyTime() -> NSView {
        let template = NSLocalizedString("Press %@ any time", comment: "Onboarding popover, once the shortcut was used; %@ is the keyboard shortcut")
        let shortcut = (hold: OnboardingLayout.holdGlyphs, next: OnboardingLayout.nextGlyphs)
        let sentence = LocalizedInstruction(template, [shortcut])
        let row = NSStackView()
        row.orientation = .horizontal
        row.translatesAutoresizingMaskIntoConstraints = false
        row.alignment = .centerY
        row.spacing = 6
        for part in sentence.lines.joined() {
            switch part {
            case .text(let word):
                let text = word.trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { continue }
                let label = NSTextField(labelWithString: text)
                label.font = .systemFont(ofSize: 15)
                label.textColor = .secondaryLabelColor
                row.addArrangedSubview(label)
            case .control(let keys):
                let plus = NSTextField(labelWithString: "+")
                plus.font = .systemFont(ofSize: 13)
                plus.textColor = .tertiaryLabelColor
                row.addArrangedSubview(KeycapView(keys.hold, name: OnboardingLayout.keyName(keys.hold), scale: .small))
                row.addArrangedSubview(plus)
                row.addArrangedSubview(KeycapView(keys.next, name: OnboardingLayout.keyName(keys.next), scale: .small))
            }
        }
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.staticText)
        row.setAccessibilityLabel(sentence.message { $0.hold + $0.next })
        return row
    }
}

// Escape and outside clicks consult the delegate. close() bypasses it.
private class UndismissablePopover: NSObject, NSPopoverDelegate {
    static let shared = UndismissablePopover()

    func popoverShouldClose(_ popover: NSPopover) -> Bool { false }
}

private enum OnboardingLayout {
    static let horizontalInset = CGFloat(24)

    static func title(_ text: String) -> NSTextField {
        let title = NSTextField(labelWithString: text)
        title.translatesAutoresizingMaskIntoConstraints = false
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        return title
    }

    static func root(_ stack: NSStackView, width: CGFloat? = nil) -> NSView {
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: horizontalInset),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -horizontalInset),
        ])
        width.map { root.widthAnchor.constraint(equalToConstant: $0).isActive = true }
        return root
    }

    static func plusSign() -> NSTextField {
        let plus = NSTextField(labelWithString: "+")
        plus.translatesAutoresizingMaskIntoConstraints = false
        plus.font = .systemFont(ofSize: 15)
        plus.textColor = .tertiaryLabelColor
        return plus
    }

    static func tryItNow() -> NSView {
        let dot = DotView(color: .systemGreen, diameter: 7)
        let label = NSTextField(labelWithString: NSLocalizedString("Try it right now", comment: "Onboarding popover"))
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 13, weight: .medium)
        let row = NSStackView(views: [dot, label])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.alignment = .centerY
        row.spacing = 6
        return row
    }

    // Setup can resume after the user edits the shortcut.
    static var holdGlyphs: String { Preferences.shortcut(ShortcutSlot.first.key(.holdShortcut))?.description ?? "⌥" }
    static var nextGlyphs: String { Preferences.shortcut(ShortcutSlot.first.key(.nextWindowShortcut))?.description ?? "⇥" }

    // Key names intentionally match the lowercase English legends on physical keyboards.
    static func keyName(_ glyphs: String) -> String? {
        ["⌘": "command", "⌥": "option", "⌃": "control", "⇧": "shift", "⇥": "tab"][glyphs]
    }
}

private class TrialCard: NSView {
    private let gradient = ProGradient.makeLayer(alpha: 0.12)

    init(_ trialEnd: Date) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.addSublayer(gradient)
        let title = NSTextField(wrappingLabelWithString: ProFeatureCopy.includedUntil(trialEnd))
        title.translatesAutoresizingMaskIntoConstraints = false
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.isSelectable = false
        let body = NSTextField(wrappingLabelWithString: ProFeatureCopy.trialPromise)
        body.translatesAutoresizingMaskIntoConstraints = false
        body.font = .systemFont(ofSize: 11)
        body.textColor = .secondaryLabelColor
        body.isSelectable = false
        let stack = NSStackView(views: [title, body])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        gradient.frame = bounds
    }
}

// AppKit stops tinting a default button when its popover loses key status.
private class AccentButton: NSButton {
    private static let padding = NSSize(width: 16, height: 6)
    override var wantsUpdateLayer: Bool { true }

    convenience init(_ title: String, _ onClick: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        onAction = { _ in onClick() }
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        keyEquivalent = "\r"
        wantsLayer = true
        layer?.cornerRadius = 7
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ])
    }

    override var intrinsicContentSize: NSSize {
        let title = attributedTitle.size()
        return NSSize(width: ceil(title.width) + 2 * Self.padding.width, height: ceil(title.height) + 2 * Self.padding.height)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateLayer() {
        let tint = NSColor.controlAccentColor
        layer?.backgroundColor = (isHighlighted ? tint.shadow(withLevel: 0.2) ?? tint : tint).cgColor
    }
}

private struct KeycapWithCaption {
    let key: KeycapView
    let stack: NSStackView

    init(_ caption: String, _ glyphs: String) {
        let label = NSTextField(labelWithString: caption)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        key = KeycapView(glyphs, name: OnboardingLayout.keyName(glyphs), scale: .large)
        stack = NSStackView(views: [label, key])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 5
    }
}

private class KeycapView: NSView {
    struct Scale {
        let minSize: NSSize
        let glyphFont: NSFont
        let nameFont: NSFont
        let inset: CGFloat
        let cornerRadius: CGFloat
        let lift: CGFloat
        static let large = Scale(minSize: NSSize(width: 64, height: 52), glyphFont: .systemFont(ofSize: 14), nameFont: .systemFont(ofSize: 11),
            inset: 7, cornerRadius: 7, lift: 2)
        static let small = Scale(minSize: NSSize(width: 40, height: 38), glyphFont: .systemFont(ofSize: 12), nameFont: .systemFont(ofSize: 10),
            inset: 4, cornerRadius: 5, lift: 1.5)
    }

    private let scale: Scale
    private let glyph: NSTextField
    private let name: NSTextField?
    private var sinkingConstraints = [(NSLayoutConstraint, CGFloat)]()
    var isPressed = false {
        didSet {
            guard isPressed != oldValue else { return }
            sinkingConstraints.forEach { $0.0.constant = $0.1 + (isPressed ? scale.lift / 2 : 0) }
            refreshTextColors()
            needsDisplay = true
        }
    }

    init(_ glyphs: String, name: String?, scale: Scale) {
        self.scale = scale
        glyph = NSTextField(labelWithString: glyphs)
        glyph.translatesAutoresizingMaskIntoConstraints = false
        // the system font draws ⇥ visibly smaller than the modifier symbols next to it
        glyph.font = glyphs == "⇥" ? scale.glyphFont.withSize(scale.glyphFont.pointSize * 1.15) : scale.glyphFont
        self.name = name.map { NSTextField(labelWithString: $0) }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(glyph)
        // as narrow as the name allows: without an intrinsic width, a stack view would stretch the key
        let narrowest = widthAnchor.constraint(equalToConstant: scale.minSize.width)
        // below the name's resistance to being cut, which is `.defaultHigh` too
        narrowest.priority = .defaultHigh - 1
        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: scale.minSize.width),
            narrowest,
            heightAnchor.constraint(equalToConstant: scale.minSize.height),
        ])
        if let label = self.name { layOutGlyphAndName(label) } else { layOutGlyphAlone() }
        refreshTextColors()
    }

    required init?(coder: NSCoder) { nil }

    private func layOutGlyphAndName(_ label: NSTextField) {
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = scale.nameFont
        addSubview(label)
        let glyphTop = glyph.topAnchor.constraint(equalTo: topAnchor, constant: 1 + scale.inset)
        let nameBottom = label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -(1 + scale.lift + scale.inset))
        sinkingConstraints = [(glyphTop, glyphTop.constant), (nameBottom, nameBottom.constant)]
        NSLayoutConstraint.activate([
            glyphTop,
            glyph.centerXAnchor.constraint(equalTo: centerXAnchor),
            nameBottom,
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 1 + scale.inset + 2),
        ])
    }

    private func layOutGlyphAlone() {
        let centerY = glyph.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -scale.lift / 2)
        sinkingConstraints = [(centerY, centerY.constant)]
        NSLayoutConstraint.activate([
            centerY,
            glyph.centerXAnchor.constraint(equalTo: centerXAnchor),
            glyph.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 1 + scale.inset),
        ])
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let r = scale.cornerRadius
        let edge = NSRect(x: 1, y: 1, width: bounds.width - 2, height: bounds.height - 2 - scale.lift)
        let face = edge.offsetBy(dx: 0, dy: isPressed ? scale.lift / 2 : scale.lift)
        NSColor(calibratedWhite: 0, alpha: dark ? 0.5 : 0.28).setFill()
        NSBezierPath(roundedRect: edge, xRadius: r, yRadius: r).fill()
        let facePath = NSBezierPath(roundedRect: face, xRadius: r, yRadius: r)
        (isPressed ? NSColor.controlAccentColor : NSColor(calibratedWhite: dark ? 0.32 : 1, alpha: 1)).setFill()
        facePath.fill()
        NSColor(calibratedWhite: dark ? 0.42 : 0.8, alpha: 1).setStroke()
        facePath.lineWidth = 0.75
        facePath.stroke()
    }

    private func refreshTextColors() {
        glyph.textColor = isPressed ? .white : .labelColor
        name?.textColor = isPressed ? .white : .secondaryLabelColor
    }
}

private class DotView: NSView {
    private let color: NSColor

    init(color: NSColor, diameter: CGFloat) {
        self.color = color
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: diameter),
            heightAnchor.constraint(equalToConstant: diameter),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

class SuccessTickView: NSView {
    private static let diameter = CGFloat(50)

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.diameter),
            heightAnchor.constraint(equalToConstant: Self.diameter),
        ])
    }

    func pop() {
        guard let layer else { return }
        let center = CGPoint(x: bounds.width * (0.5 - layer.anchorPoint.x), y: bounds.height * (0.5 - layer.anchorPoint.y))
        let toCenter = CATransform3DMakeTranslation(-center.x, -center.y, 0)
        let small = CATransform3DConcat(CATransform3DConcat(toCenter, CATransform3DMakeScale(0.4, 0.4, 1)), CATransform3DInvert(toCenter))
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: small)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.damping = 9
        spring.stiffness = 180
        spring.initialVelocity = 6
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemGreen.setFill()
        NSBezierPath(ovalIn: bounds).fill()
        let check = NSBezierPath()
        check.move(to: NSPoint(x: bounds.width * 0.30, y: bounds.height * 0.52))
        check.line(to: NSPoint(x: bounds.width * 0.44, y: bounds.height * 0.36))
        check.line(to: NSPoint(x: bounds.width * 0.72, y: bounds.height * 0.66))
        check.lineWidth = 4
        check.lineCapStyle = .round
        check.lineJoinStyle = .round
        NSColor.white.setStroke()
        check.stroke()
    }
}
