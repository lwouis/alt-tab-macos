import Cocoa

// During onboarding a system close would quit the app. Keep Quit explicit.
final class PermissionsWindow: NSWindow {
    static let contentWidth = CGFloat(482)
    private static let contentInset = CGFloat(22)
    private(set) static var shared: PermissionsWindow?
    private(set) static var wasWalkedThisLaunch = false
    override var canBecomeKey: Bool { SecondaryWindows.canBecomeKey }

    private lazy var accessibilityView = makeAccessibilityView()
    private lazy var screenRecordingView = PermissionView(.screenRecording(grantAfterSkip: Self.grantScreenRecording), showing: Self.flow)
    private lazy var primaryButton = Button(NSLocalizedString("Grant permission", comment: "Permissions window button")) { [weak self] _ in
        self?.performPrimaryAction()
    }
    private lazy var waiveView = makeWaiveView()

    convenience init() {
        self.init(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        delegate = self
        setupWindow()
        setupView()
        Self.shared = self
        Self.updatePermissionViews()
    }

    #if DEBUG
    static var qaForceMissing = false
    #endif

    private static var flow: PermissionFlow {
        #if DEBUG
        if qaForceMissing { return PermissionFlow(accessibility: .notGranted, screenRecording: .notGranted) }
        #endif
        return SystemPermissions.current
    }

    static func updatePermissionViews() {
        shared?.render(flow)
    }

    static func grantScreenRecording() {
        App.showPermissionsWindow()
        PermissionGuide.begin(.screenRecording)
        ScreenRecordingPermission.request()
        ScreenRecordingPermission.unwaive()
    }

    static func show() {
        let window = shared ?? PermissionsWindow()
        guard !window.isVisible else { return }
        wasWalkedThisLaunch = true
        window.center()
        App.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func setupWindow() {
        applySecondaryWindowChrome(NSLocalizedString("AltTab requires some permissions", comment: "Permissions window title"))
        isMovableByWindowBackground = true
        [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].forEach {
            standardWindowButton($0)?.isHidden = true
        }
    }

    private func setupView() {
        let content = NSStackView(views: [makeHeader(), accessibilityView, screenRecordingView])
        content.translatesAutoresizingMaskIntoConstraints = false
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 14
        content.setHuggingPriority(.defaultHigh, for: .vertical)
        let bar = makeBottomBar()
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        root.addSubviews([content, bar])
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.contentInset),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Self.contentInset),
            bar.topAnchor.constraint(equalTo: content.bottomAnchor, constant: 18),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            accessibilityView.widthAnchor.constraint(equalTo: content.widthAnchor),
            screenRecordingView.widthAnchor.constraint(equalTo: content.widthAnchor),
        ])
        contentView = root
    }

    private func makeHeader() -> NSView {
        let iconSize = NSSize(width: 50, height: 50)
        let text = NSTextField(wrappingLabelWithString: title)
        text.translatesAutoresizingMaskIntoConstraints = false
        text.font = .systemFont(ofSize: 19.5, weight: .semibold)
        text.isSelectable = false
        let artwork: NSView
        if #available(macOS 27.3, *) {
            let rabbit = ProMascotView(withDropShadow: true)
            rabbit.fit(iconSize.width, iconSize.height)
            artwork = rabbit
        } else {
            let icon = LightImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.updateContents(.cgImage(App.appIcon), iconSize)
            icon.fit(iconSize.width, iconSize.height)
            artwork = icon
        }
        let header = NSStackView(views: [artwork, text])
        header.translatesAutoresizingMaskIntoConstraints = false
        header.spacing = 14
        header.alignment = .centerY
        return header
    }

    private func makeAccessibilityView() -> PermissionView {
        let explanation: String
        if #available(macOS 27.3, *) {
            explanation = NSLocalizedString("AltTab needs access to all apps to switch between their windows.", comment: "Permission guide")
        } else {
            explanation = NSLocalizedString("AltTab requires this permission to focus windows for you.", comment: "Permissions window")
        }
        return PermissionView(.accessibility(title: Self.accessibilityPermissionName(), explanation: explanation), showing: Self.flow)
    }

    // macOS 27 renamed the Accessibility list to “Device Control and Data Access”.
    private static func accessibilityPermissionName() -> String {
        if #available(macOS 27.3, *) { return PermissionGuide.permissionName }
        if #available(macOS 27.0, *) {
            return NSLocalizedString("Device Control", comment: "Name of the Accessibility permission since macOS 27: the first half of \"Device Control and Data Access\", as System Settings shows it")
        }
        return NSLocalizedString("Accessibility", comment: "")
    }

    private func makeBottomBar() -> NSView {
        let quit = Button(App.quitTitle) { _ in
            App.shared.terminate(nil)
        }
        quit.attributedTitle = NSAttributedString(string: quit.title, attributes: [
            .foregroundColor: NSColor.systemRed,
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
        ])
        primaryButton.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 12).isActive = true
        let bar = PermissionsBottomBar(views: [quit, spacer, waiveView, primaryButton])
        // The spacer is the gap: the stack's spacing on both of its sides made the bar 11pt wider than the window
        bar.setCustomSpacing(0, after: quit)
        bar.setCustomSpacing(0, after: spacer)
        return bar
    }

    private func makeWaiveView() -> NSView {
        let link = Button(NSLocalizedString("Continue without thumbnails", comment: "Permissions window")) { _ in
            ScreenRecordingPermission.waive()
        }
        link.isBordered = false
        link.attributedTitle = NSAttributedString(string: link.title, attributes: [
            .foregroundColor: NSColor.secondaryLabelColor,
            .font: NSFont.systemFont(ofSize: 11.5),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ])
        let warning = NSTextField(labelWithString: "⚠︎ " + NSLocalizedString("Windows will show as app icons", comment: "Permissions window"))
        warning.translatesAutoresizingMaskIntoConstraints = false
        warning.font = .systemFont(ofSize: 10.5)
        warning.textColor = .systemOrange
        let stack = NSStackView(views: [link, warning])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 2
        return stack
    }

    private func performPrimaryAction() {
        switch SystemPermissions.current.primaryAction {
            case .grant: grantLiveStep()
            case .close: close()
        }
    }

    private func grantLiveStep() {
        guard let step = SystemPermissions.current.liveStep else { return }
        Logger.debug { "\(step)" }
        PermissionGuide.begin(step)
        switch step {
            case .accessibility: AccessibilityPermission.request()
            case .screenRecording: ScreenRecordingPermission.request()
        }
    }

    private func render(_ permissions: PermissionFlow) {
        PermissionGuide.finishIfResolved(permissions.liveStep)
        accessibilityView.update(permissions)
        screenRecordingView.update(permissions)
        waiveView.isHidden = !permissions.showsWaiveOption
        primaryButton.title = permissions.primaryAction == .close
            ? NSLocalizedString("Close", comment: "Permissions window button")
            : NSLocalizedString("Grant permission", comment: "Permissions window button")
        guard let contentView else { return }
        contentView.layoutSubtreeIfNeeded()
        setContentSize(contentView.fittingSize)
    }

    override func close() {
        if !PermissionGuide.keepRecordingGuideAfterGrant() { PermissionGuide.stop() }
        hideAppIfLastWindowIsClosed()
        super.close()
    }
}

extension PermissionsWindow: NSWindowDelegate {
    // Command-W can reach this delegate even with the close button hidden.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !SystemPermissions.preStartupPermissionsPassed else { return true }
        Logger.debug { "accessibility:\(AccessibilityPermission.status), screenRecording:\(ScreenRecordingPermission.status)" }
        App.shared.terminate(self)
        return false // prevent the close; termination will close everything once
    }
}

private class PermissionsBottomBar: NSView {
    private let stack: NSStackView

    init(views: [NSView]) {
        stack = NSStackView(views: views)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.alignment = .centerY
        stack.spacing = 16
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
        ])
    }

    func setCustomSpacing(_ spacing: CGFloat, after view: NSView) {
        stack.setCustomSpacing(spacing, after: view)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.underPageBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }
}
