import Cocoa

class Menubar {
    static var statusItem: NSStatusItem? { statusItemLifecycle.item }
    private struct Commands {
        let upgrade: NSMenuItem
        let support: NSMenuItem
        let account: NSMenuItem
        let callout: PermissionCallout
        let permissionItems: [NSMenuItem]
    }

    private static var commands: Commands?
    static var isInitialized: Bool { commands != nil }
    static let menu = NSMenu(title: App.name)
    private static let menuDelegate = MenubarMenuDelegate()
    private static let statusItemLifecycle = StatusItemLifecycle(
        create: makeStatusItem, update: loadPreferredIcon, observeRemoval: observeRemovalFromMenubar,
        remove: removeStatusItem, onUserRemoval: {
            Preferences.set("menubarIconShown", "false")
        })

    @discardableResult
    private static func addMenuItem(_ title: String, _ action: Selector, _ keyEquivalent: String, _ target: AnyObject) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: keyEquivalent)
        item.target = target
        if #available(macOS 27.0, *) {
            item.preferredImageVisibility = .hidden
        }
        return item
    }

    static func initialize() {
        guard !isInitialized else { return }
        menu.delegate = menuDelegate
        let permissionCalloutMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let callout = PermissionCallout()
        permissionCalloutMenuItem.view = callout
        addMenuItem(NSLocalizedString("Show", comment: "Menubar option"), #selector(App.showUiFromShortcut0), "", App.self)
        menu.addItem(NSMenuItem.separator())
        addMenuItem(NSLocalizedString("Settings…", comment: "Menubar option"), #selector(App.showSettingsWindow), ",", App.self)
        addMenuItem(NSLocalizedString("Check for updates…", comment: "Menubar option"), #selector(App.checkForUpdatesNow), "", App.self)
        addMenuItem(NSLocalizedString("Check permissions…", comment: "Menubar option"), #selector(App.checkPermissions), "", App.self)
        menu.addItem(NSMenuItem.separator())
        addMenuItem(String(format: NSLocalizedString("About %@", comment: "Menubar option. %@ is AltTab"), App.name), #selector(presentApplicationInfo), "", self)
        addMenuItem(NSLocalizedString("Debug Logs", comment: "Menubar option"), #selector(App.showDebugLogsWindow), "", App.self)
        addMenuItem(NSLocalizedString("Send feedback", comment: "Menubar option") + "…", #selector(App.showFeedbackPanel), "", App.self)
        let upgrade = addMenuItem(NSLocalizedString("Get Pro", comment: "Menubar option"), App.upgradeToProAction, "", App.self)
        upgrade.view = UpgradeMenuItemView()
        let account = addMenuItem(NSLocalizedString("My Account", comment: ""), App.openAccountAction, "", App.self)
        let support = addMenuItem(NSLocalizedString("Support this project", comment: "Menubar option"), App.supportProjectAction, "", App.self)
        menu.addItem(NSMenuItem.separator())
        addMenuItem(String(format: NSLocalizedString("Quit %@", comment: "%@ is AltTab"), App.name), #selector(quit(_:)), "q", self)
        commands = Commands(upgrade: upgrade, support: support, account: account, callout: callout,
                            permissionItems: [permissionCalloutMenuItem, .separator()])
        refreshLicenseMenuItems()
        // Configure the icon during insertion. Changing the imageless button after the first layout can trigger _NSDetectedLayoutRecursion.
        applyMenubarIconPreferences()
        #if DEBUG
        installQAMenuMiddleClickMonitor()
        #endif
    }

    // Tahoe infers symbols for About and Quit from their action selectors.
    @objc private static func presentApplicationInfo() {
        App.showAboutWindow()
    }

    @objc private static func quit(_ sender: NSMenuItem) {
        App.shared.terminate(sender)
    }

    #if DEBUG
    private static var qaMenuMiddleClickMonitor: Any?

    // NSStatusBarButton does not forward middle clicks to its action.
    private static func installQAMenuMiddleClickMonitor() {
        qaMenuMiddleClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { event in
            guard event.buttonNumber == 2,
                  let buttonWindow = statusItem?.button?.window,
                  event.window === buttonWindow else { return event }
            QAMenu.toggleVisibility()
            return nil
        }
    }
    #endif

    static func refreshLicenseMenuItems() {
        guard let commands else { return }
        let state = LicenseManager.shared.state
        let visible = state.menuCommands
        commands.support.isHidden = !visible.contains(.support)
        commands.account.isHidden = !visible.contains(.account)
        if visible.contains(.upgrade) {
            if !menu.items.contains(commands.upgrade), let index = menu.items.firstIndex(of: commands.support) {
                menu.insertItem(commands.upgrade, at: index)
            }
            (commands.upgrade.view as? UpgradeMenuItemView)?.updateContent(state)
        } else if menu.items.contains(commands.upgrade) {
            menu.removeItem(commands.upgrade)
        }
    }

    static func refreshPermissionCallout() {
        guard let commands else { return }
        let subject = PermissionCalloutResolver.subject(ScreenRecordingPermission.status, using: Preferences.recordingFeatures)
        if let subject { commands.callout.update(subject) }
        // AppKit can still show hidden menu items with a custom view.
        for (index, item) in commands.permissionItems.enumerated() {
            if subject == nil {
                if menu.items.contains(item) { menu.removeItem(item) }
            } else if !menu.items.contains(item) {
                menu.insertItem(item, at: index)
            }
        }
    }

    @objc static func statusItemOnClick() {
        // NSApp.currentEvent == nil if the icon is "clicked" through VoiceOver
        if let type = NSApp.currentEvent?.type, type != .leftMouseDown {
            App.showUiFromShortcut0()
        } else {
            popUpMenu()
        }
    }

    // A permanent menu swallows right clicks. performClick anchors the menu to the icon and returns after tracking ends.
    static func popUpMenu() {
        guard let statusItem, let button = statusItem.button else { return }
        statusItem.menu = menu
        defer { statusItem.menu = nil }
        button.performClick(nil)
    }

    static func menubarIconCallback(_: NSControl?) {
        guard isInitialized else { return }
        applyMenubarIconPreferences()
    }

    static private func applyMenubarIconPreferences() {
        statusItemLifecycle.setVisible(Preferences.menubarIconShown)
    }

    private static func makeStatusItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.toolTip = App.name
        item.button?.target = self
        item.button?.action = #selector(statusItemOnClick)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        return item
    }

    private static func removeStatusItem(_ item: NSStatusItem) {
        badgeDotLayer?.removeFromSuperlayer()
        badgeDotLayer = nil
        // On macOS 15.8.1 a hidden status item could intercept Apple-menu clicks (#6142). Remove it completely.
        NSStatusBar.system.removeStatusItem(item)
    }

    static private func observeRemovalFromMenubar(_ item: NSStatusItem, onRemoval: @escaping () -> Void) -> (() -> Void) {
        item.behavior = .removalAllowed
        let observation = item.observe(\.isVisible, options: [.old, .new]) { _, change in
            if change.oldValue == true && change.newValue == false {
                deliverOnMain(onRemoval)
            }
        }
        return { observation.invalidate() }
    }

    private(set) static var badgeDotLayer: CALayer?

    private static func loadPreferredIcon(_ statusItem: NSStatusItem) {
        guard let button = statusItem.button else { return }
        button.image = Preferences.menubarIcon.image()
        statusItem.isVisible = true
        button.imageScaling = .scaleProportionallyUpOrDown
        updateBadgeDotOverlay()
    }

    // An NSStatusBarButton subview can cause recursive layout during scene updates. A CALayer avoids frame-change notifications.
    static private func updateBadgeDotOverlay() {
        badgeDotLayer?.removeFromSuperlayer()
        badgeDotLayer = nil
        guard ProTransitionManager.shared.shouldShowBadgeDot, let button = statusItem?.button else { return }
        button.wantsLayer = true
        guard let buttonLayer = button.layer else { return }
        let dotSize: CGFloat = 7
        let imageRect = button.cell?.imageRect(forBounds: button.bounds) ?? button.bounds
        // AppKit reports the image in y-up coordinates. The layer is y-down.
        let dot = CALayer()
        dot.frame = NSRect(
            x: imageRect.maxX - dotSize,
            y: button.bounds.height - imageRect.minY - dotSize,
            width: dotSize, height: dotSize)
        dot.backgroundColor = NSColor.systemOrange.cgColor
        dot.cornerRadius = dotSize / 2
        dot.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        dot.autoresizingMask = [.layerMinXMargin, .layerMinYMargin]
        buttonLayer.addSublayer(dot)
        badgeDotLayer = dot
    }
}

extension MenubarIconPreference {
    func image() -> NSImage {
        // AppKit keeps a 22-point working band even on the taller menu bar in Tahoe.
        let image = NSImage.initCopy(asset)
        image.isTemplate = isTemplate
        image.size = NSSize(width: 22, height: 22)
        return image
    }
}

final class UpgradeMenuItemView: NSView {
    private static let backdropInsets = NSEdgeInsets(top: 1, left: 5, bottom: 1, right: 5)
    private static let labelInsets = NSEdgeInsets(top: 3, left: 16, bottom: 3, right: 14)

    private let label = NSTextField(labelWithString: "")
    private let backdrop = NSView()
    private var highlightObservation: NSKeyValueObservation?
    private let gradientLayer = ProGradient.makeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        backdrop.wantsLayer = true
        gradientLayer.cornerRadius = 7
        gradientLayer.masksToBounds = true
        backdrop.layer?.addSublayer(gradientLayer)
        addSubview(backdrop)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.maximumNumberOfLines = 3
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.isBezeled = false
        label.alignment = .left
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.labelInsets.left),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Self.labelInsets.right),
            label.topAnchor.constraint(equalTo: topAnchor, constant: Self.labelInsets.top),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.labelInsets.bottom),

            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.backdropInsets.left),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.backdropInsets.right),
            backdrop.topAnchor.constraint(equalTo: topAnchor, constant: Self.backdropInsets.top),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.backdropInsets.bottom),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let labelSize = label.intrinsicContentSize
        return NSSize(width: ceil(labelSize.width) + Self.labelInsets.left + Self.labelInsets.right,
                      height: ceil(labelSize.height) + Self.labelInsets.top + Self.labelInsets.bottom)
    }

    override func layout() {
        super.layout()
        caTransaction { gradientLayer.frame = backdrop.bounds }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        highlightObservation = enclosingMenuItem?.observe(\.isHighlighted, options: [.new]) { [weak self] _, change in
            if change.newValue == true { deliverOnMain { [weak self] in self?.playShineAnimation() } }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for ta in trackingAreas { removeTrackingArea(ta) }
        addTrackingArea(NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        playShineAnimation()
    }

    private func playShineAnimation() {
        ProGradient.playShine(over: gradientLayer)
    }

    func updateContent(_ state: LicenseState) {
        let menuFontSize = NSFont.menuFont(ofSize: 0).pointSize
        let mainAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.white,
            .font: NSFont.systemFont(ofSize: menuFontSize, weight: .regular),
        ]
        let secondaryAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.white.withAlphaComponent(0.8),
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
        ]
        let trialText: String
        if case .trial(let days) = state {
            trialText = String(format: NSLocalizedString("Trial: %d days remaining", comment: ""), days.remaining)
        } else if case .proExpired = state {
            trialText = NSLocalizedString("License doesn't cover this version", comment: "")
        } else {
            trialText = NSLocalizedString("Trial expired", comment: "")
        }
        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: trialText, attributes: secondaryAttrs))
        result.append(NSAttributedString(string: "\n", attributes: mainAttrs))
        result.append(NSAttributedString(string: NSLocalizedString("Get Pro", comment: "Menubar option"), attributes: mainAttrs))
        label.attributedStringValue = result
        invalidateIntrinsicContentSize()
        let height = intrinsicContentSize.height
        if frame.height != height { frame.size.height = height }
    }

    override func mouseUp(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.contains(location) else { return }
        enclosingMenuItem?.menu?.cancelTracking()
        App.upgradeToPro()
    }
}

private final class MenubarMenuDelegate: NSObject, NSMenuDelegate {
    // Recompute trial days at opening because the date can change while the menu is closed.
    func menuWillOpen(_ menu: NSMenu) {
        LicenseManager.shared.refreshState()
        Menubar.refreshPermissionCallout()
    }
}

final class PermissionCallout: StackView {
    private let label = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton()

    convenience init() {
        self.init([], .vertical, false, top: 8, right: 15, bottom: 10, left: 15)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.textColor = .white
        label.preferredMaxLayoutWidth = 250
        label.isSelectable = false
        label.addOrUpdateConstraint(label.widthAnchor, 250)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.attributedTitle = NSAttributedString(string: NSLocalizedString("Grant permission", comment: "Menubar callout button"), attributes: [NSAttributedString.Key.foregroundColor: NSColor.white])
        addArrangedSubview(label)
        addArrangedSubview(button)
        fit()
        wantsLayer = true
        layer?.backgroundColor = NSColor.purple.cgColor
    }

    // AppKit menu tracking swallows button actions in custom views. Route the mouse release through the container (#5771).
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) != nil ? self : nil
    }

    override func mouseUp(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard button.frame.contains(location) else { return }
        enclosingMenuItem?.menu?.cancelTracking()
        PermissionsWindow.grantScreenRecording()
    }

    func update(_ dependentFeatures: PermissionCalloutResolver.Features) {
        let message = Self.message(dependentFeatures)
        guard label.stringValue != message else { return }
        label.stringValue = message
        // The last required height would otherwise constrain fittingSize and clip the final line (#5771).
        constraints.filter {
            ($0.firstAnchor == widthAnchor || $0.firstAnchor == heightAnchor) && $0.secondAnchor == nil
        }.forEach { $0.isActive = false }
        fit()
    }

    static func message(_ dependentFeatures: PermissionCalloutResolver.Features) -> String {
        let subject: String
        switch dependentFeatures {
            case .thumbnails: subject = NSLocalizedString("Thumbnails", comment: "")
            case .previews: subject = NSLocalizedString("Window previews", comment: "Menubar callout subject: the preview-selected-window feature")
            case .both: subject = NSLocalizedString("Thumbnails and window previews", comment: "Menubar callout subject")
        }
        return String(format: NSLocalizedString("AltTab is running without Screen Recording permissions. %@ won’t show.", comment: "Menubar callout. %@ is one or more feature names, e.g. Thumbnails"), subject)
    }
}
