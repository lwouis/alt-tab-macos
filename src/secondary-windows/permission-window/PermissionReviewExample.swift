import Cocoa

final class PermissionReviewExample: NSView {
    static let height: CGFloat = 139
    private let checks = (0..<3).map { _ in PermissionIllustratedButton() }
    private let allow = PermissionIllustratedButton()
    private let cursor = NSImageView()
    private var done = Set<Int>()
    private var next: Timer?
    private var visible = false
    private var automatic = false
    private let rtl = PermissionGuide.settingsRTL
    private let checkWidth = max(40, [PermissionGuide.okButton, PermissionGuide.undoButton].map {
        ceil(($0 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10)]).width) + 18
    }.max() ?? 0)
    private var allowWidth: CGFloat { ceil(allow.attributedTitle.size().width) + 16 }
    var minimumWidth: CGFloat { max(241, ceil(allowWidth * 1.26) + 2) }
    var preferredWidth: CGFloat { max(332, ceil(allowWidth * 1.68)) }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.masksToBounds = true
        checks.forEach { configure($0, title: PermissionGuide.okButton) }
        configure(allow, title: PermissionGuide.allowButton)
        allow.font = .systemFont(ofSize: 9)
        cursor.image = NSCursor.arrow.image
        cursor.imageScaling = .scaleProportionallyUpOrDown
        setAccessibilityElement(false)
        setAccessibilityChildren([])
        cursor.setAccessibilityElement(false)
        addSubview(cursor)
        updateButtons()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func configure(_ button: NSButton, title: String) {
        button.controlSize = .mini
        button.font = .systemFont(ofSize: 10)
        button.title = title
        addSubview(button)
    }

    private func rect(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
        PermissionGuideLayout.directionalFrame(CGRect(x: x, y: y, width: width, height: height), in: bounds, rightToLeft: rtl)
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0 else { return }
        for (index, button) in checks.enumerated() {
            button.frame = rect(x: bounds.maxX - 9 - checkWidth, y: bounds.maxY - 43 - CGFloat(index) * 27, width: checkWidth, height: 20)
        }
        allow.frame = rect(x: 8, y: 4, width: allowWidth, height: 20)
    }

    override func draw(_ dirtyRect: NSRect) {
        let frame = bounds.insetBy(dx: 0.5, dy: 0.5)
        let outline = NSBezierPath(roundedRect: frame, xRadius: 9, yRadius: 9)
        NSColor.controlBackgroundColor.setFill()
        outline.fill()
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(rect: CGRect(x: 0, y: 0, width: bounds.width, height: 26)).fill()
        NSColor.separatorColor.setFill()
        NSBezierPath(rect: CGRect(x: 0, y: 26, width: bounds.width, height: 0.75)).fill()
        for (index, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
            color.setFill()
            NSBezierPath(ovalIn: rect(x: 10 + CGFloat(index) * 10, y: bounds.maxY - 13, width: 7, height: 7)).fill()
        }
        for index in checks.indices {
            let y = bounds.maxY - 33 - CGFloat(index) * 27
            let length = (bounds.width - checkWidth - 40) * [0.83, 0.64, 0.76][index]
            NSColor.labelColor.withAlphaComponent(0.25).setFill()
            NSBezierPath(roundedRect: rect(x: 12, y: y, width: length, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
            NSColor.labelColor.withAlphaComponent(0.13).setFill()
            NSBezierPath(roundedRect: rect(x: 12, y: y - 6, width: length * 0.7, height: 2), xRadius: 1, yRadius: 1).fill()
        }
        NSColor.separatorColor.setStroke()
        outline.stroke()
    }

    func setRunning(_ value: Bool) {
        let animate = value && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard visible != value || automatic != animate else { return }
        visible = value
        automatic = animate
        reset()
    }

    private func reset() {
        next?.invalidate()
        next = nil
        checks.forEach { $0.highlight(false) }
        done.removeAll()
        allow.highlight(false)
        updateButtons()
        cursor.isHidden = true
        if automatic { schedule(0.65) { $0.seekNext() } }
    }

    private func updateButtons() {
        for (index, button) in checks.enumerated() {
            let confirmed = done.contains(index)
            button.showAction(confirmed ? PermissionGuide.undoButton : PermissionGuide.okButton, destructive: !confirmed)
        }
        allow.isEnabled = done.count == checks.count
        allow.showAction(PermissionGuide.allowButton, destructive: true)
    }

    private func seekNext() {
        let index = checks.indices.first { !done.contains($0) } ?? checks.count
        let button = index == checks.count ? allow : checks[index]
        let end = CGPoint(x: button.frame.midX + 4, y: button.frame.midY - 22)
        if cursor.isHidden {
            cursor.frame = CGRect(x: end.x + (rtl ? 26 : -26), y: end.y + 10, width: 28, height: 32)
            cursor.isHidden = false
        }
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.43
            $0.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            cursor.animator().setFrameOrigin(end)
        }
        schedule(0.65) { view in
            button.highlight(true)
            view.schedule(0.18) { view in
                button.highlight(false)
                if button === view.allow {
                    view.schedule(1.05) { $0.reset() }
                } else {
                    view.done.insert(index)
                    view.updateButtons()
                    view.schedule(0.52) { $0.seekNext() }
                }
            }
        }
    }

    private func schedule(_ delay: TimeInterval, _ action: @escaping (PermissionReviewExample) -> Void) {
        next?.invalidate()
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.automatic else { return }
            action(self)
        }
        RunLoop.main.add(timer, forMode: .common)
        next = timer
    }
}
