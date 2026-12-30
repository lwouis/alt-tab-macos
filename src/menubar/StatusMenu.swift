import Cocoa

/// Stable menu items keep their shortcut targets and tracking state across openings.
final class StatusMenu {
    struct Action {
        let title: String
        let selector: Selector
        let target: AnyObject

        init(_ title: String, _ selector: Selector, _ target: AnyObject) {
            self.title = title
            self.selector = selector
            self.target = target
        }
    }

    private let menu: NSMenu
    private let check: NSMenuItem
    private let sequence: NSMenuItem?
    private let upgrade: NSMenuItem
    private let account: NSMenuItem
    private let support: NSMenuItem
    private let reinsertionAnchor: NSMenuItem
    private let button: UpgradeMenuItemView

    init(menu: NSMenu, show: Action, endSequence: Action? = nil, settings: Action,
         updates: Action, permissions: Action, about: Action, logs: Action, feedback: Action,
         upgrade: Action, account: Action, support: Action, quit: Action,
         reinsertUpgradeAfterAccount: Bool = false, onUpgrade: @escaping () -> Void) {
        @discardableResult
        func add(_ action: Action, key: String = "") -> NSMenuItem {
            let item = menu.addItem(withTitle: action.title, action: action.selector, keyEquivalent: key)
            item.target = action.target
            if #available(macOS 27.0, *) { item.preferredImageVisibility = .hidden }
            return item
        }
        self.menu = menu
        add(show)
        sequence = endSequence.map { add($0) }
        sequence?.isHidden = true
        menu.addItem(.separator())
        add(settings, key: ",")
        check = add(updates)
        add(permissions)
        menu.addItem(.separator())
        add(about)
        add(logs)
        add(feedback)
        self.upgrade = add(upgrade)
        button = UpgradeMenuItemView(frame: .zero)
        button.onUpgrade = onUpgrade
        self.upgrade.view = button
        self.account = add(account)
        self.support = add(support)
        reinsertionAnchor = reinsertUpgradeAfterAccount ? self.support : self.account
        menu.addItem(.separator())
        add(quit, key: "q")
    }

    func updateActions(updatesAvailable: Bool, endSequenceTitle: String?) {
        check.isEnabled = updatesAvailable
        sequence?.isHidden = endSequenceTitle == nil
        sequence?.title = endSequenceTitle ?? ""
    }

    func updateLicense(_ state: LicenseState, subtitle: @autoclosure () -> String) {
        let visible = state.menuCommands
        support.isHidden = !visible.contains(.support)
        account.isHidden = !visible.contains(.account)
        // Items with custom views can still appear when hidden by AppKit.
        if visible.contains(.upgrade) {
            if upgrade.menu == nil, let index = menu.items.firstIndex(of: reinsertionAnchor) {
                menu.insertItem(upgrade, at: index)
            }
            button.updateContent(title: upgrade.title, subtitle: subtitle())
        } else if upgrade.menu != nil {
            menu.removeItem(upgrade)
        }
    }

    static func observeRemoval(_ item: NSStatusItem, onRemoval: @escaping () -> Void) -> (() -> Void) {
        item.behavior = .removalAllowed
        let observation = item.observe(\.isVisible, options: [.old, .new]) { _, change in
            if change.oldValue == true && change.newValue == false {
                if Thread.isMainThread { onRemoval() }
                else { DispatchQueue.main.async { onRemoval() } }
            }
        }
        return { observation.invalidate() }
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
            guard change.newValue == true else { return }
            if Thread.isMainThread { self?.playShineAnimation() }
            else { DispatchQueue.main.async { [weak self] in self?.playShineAnimation() } }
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

    var onUpgrade: (() -> Void)?

    func updateContent(title: String, subtitle: String) {
        let menuFontSize = NSFont.menuFont(ofSize: 0).pointSize
        let mainAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.white,
            .font: NSFont.systemFont(ofSize: menuFontSize, weight: .regular),
        ]
        let secondaryAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.white.withAlphaComponent(0.8),
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
        ]
        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: subtitle, attributes: secondaryAttrs))
        result.append(NSAttributedString(string: "\n", attributes: mainAttrs))
        result.append(NSAttributedString(string: title, attributes: mainAttrs))
        label.attributedStringValue = result
        invalidateIntrinsicContentSize()
        let height = intrinsicContentSize.height
        if frame.height != height { frame.size.height = height }
    }

    override func mouseUp(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.contains(location) else { return }
        enclosingMenuItem?.menu?.cancelTracking()
        onUpgrade?()
    }
}
