import Cocoa

enum SettingsSidebar {
    static let horizontalPadding = CGFloat(10)

    static func width(fitting button: NSButton) -> CGFloat {
        max(175, button.intrinsicContentSize.width.rounded(.up) + 2 * horizontalPadding)
    }
}

func sidebarSeparatorView() -> NSBox {
    let separator = NSBox()
    separator.boxType = .separator
    separator.translatesAutoresizingMaskIntoConstraints = false
    return separator
}

func makeSidebarEditorContainer(sidebar: NSView, editor: NSView, minHeight: CGFloat? = nil) -> SidebarListContainer {
    let separator = sidebarSeparatorView()
    separator.widthAnchor.constraint(equalToConstant: 1).isActive = true
    let content = NSStackView(views: [sidebar, separator, editor])
    content.orientation = .horizontal
    content.alignment = .top
    content.spacing = 0
    content.translatesAutoresizingMaskIntoConstraints = false
    sidebar.heightAnchor.constraint(equalTo: editor.heightAnchor).isActive = true
    let container = SidebarListContainer()
    container.widthAnchor.constraint(equalToConstant: SettingsWindow.contentWidth).isActive = true
    if let minHeight {
        container.heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight).isActive = true
    }
    container.addSubview(content)
    NSLayoutConstraint.activate([
        content.topAnchor.constraint(equalTo: container.topAnchor),
        content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
        content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        content.bottomAnchor.constraint(equalTo: container.bottomAnchor),
    ])
    return container
}

// NSTrackingArea misses rows scrolled under a stationary cursor.
func observeSidebarListScroll(_ scrollView: NSScrollView, replacing previous: NSObjectProtocol?,
                              _ onScroll: @escaping () -> Void) -> NSObjectProtocol {
    if let previous {
        NotificationCenter.default.removeObserver(previous)
    }
    return NotificationCenter.default.observeOnMain(NSView.boundsDidChangeNotification, object: scrollView.contentView, onScroll)
}

func sidebarListRowAtCursor(_ scrollView: NSScrollView) -> SidebarListRow? {
    guard let window = scrollView.window else { return nil }
    let cursorInScrollView = scrollView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
    guard scrollView.bounds.contains(cursorInScrollView) else { return nil }
    guard let documentView = scrollView.documentView else { return nil }
    let cursorInDocumentView = documentView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
    var current = documentView.hitTest(cursorInDocumentView)
    while let candidate = current {
        if let row = candidate as? SidebarListRow { return row }
        current = candidate.superview
    }
    return nil
}

class SidebarListContainer: NSView {
    enum ArrowDirection { case up, down }

    var onArrowKey: ((ArrowDirection) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = TableGroupView.cardCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        let card = TableGroupView.makeCard()
        addSubview(card)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor),
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { onArrowKey != nil }

    override func keyDown(with event: NSEvent) {
        guard let onArrowKey else {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 126: onArrowKey(.up)
        case 125: onArrowKey(.down)
        default: super.keyDown(with: event)
        }
    }
}

class SidebarListRow: ClickHoverStackView {
    private let iconView = NSImageView()
    private var iconWidthConstraint: NSLayoutConstraint?
    private var iconHeightConstraint: NSLayoutConstraint?
    private let titleLabel = DynamicColorTextField(labelWithString: "")
    private let titleRow = NSStackView()
    private let summaryLabel = DynamicColorTextField(labelWithString: "")
    private let chevronLabel = DynamicColorTextField(labelWithString: "›")
    private let textColumn = NSStackView()
    private var proBadge: ProBadgeView?
    private var isSelectedRow = false
    private var isHoveredRow = false
    private var windowObservers = [NSObjectProtocol]()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = TableGroupView.cornerRadius
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.isHidden = true
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 0
        textColumn.translatesAutoresizingMaskIntoConstraints = false
        let spacer = NSView()
        titleLabel.alignment = .left
        titleLabel.lineBreakMode = .byTruncatingHead
        titleLabel.cell?.usesSingleLineMode = true
        summaryLabel.alignment = .left
        summaryLabel.font = NSFont.systemFont(ofSize: 11)
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.cell?.usesSingleLineMode = true
        chevronLabel.font = NSFont.systemFont(ofSize: 22)
        chevronLabel.setContentHuggingPriority(.required, for: .horizontal)
        chevronLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.colorProvider = { [weak self] in self?.textColor(for: .title) ?? .labelColor }
        summaryLabel.colorProvider = { [weak self] in self?.textColor(for: .summary) ?? .secondaryLabelColor }
        chevronLabel.colorProvider = { [weak self] in self?.textColor(for: .chevron) ?? .secondaryLabelColor }
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6
        titleRow.translatesAutoresizingMaskIntoConstraints = false
        titleRow.addArrangedSubview(titleLabel)
        textColumn.addArrangedSubview(titleRow)
        textColumn.addArrangedSubview(summaryLabel)
        addArrangedSubview(iconView)
        addArrangedSubview(textColumn)
        addArrangedSubview(spacer)
        addArrangedSubview(chevronLabel)
        iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: TableGroupView.padding).isActive = true
        textColumn.leadingAnchor.constraint(greaterThanOrEqualTo: iconView.trailingAnchor, constant: 8).isActive = true
        textColumn.trailingAnchor.constraint(lessThanOrEqualTo: chevronLabel.leadingAnchor, constant: -8).isActive = true
        chevronLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -TableGroupView.padding).isActive = true
        updateStyle()
    }

    required init?(coder: NSCoder) { nil }

    // Take hits at the row so noninteractive labels and badges do not intercept clicks.
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) != nil ? self : nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers = observeWindowKeyChanges(replacing: windowObservers) { [weak self] in self?.updateStyle() }
        updateStyle()
    }

    func setContent(_ title: String, _ summary: String) {
        titleLabel.stringValue = title
        summaryLabel.stringValue = summary
        toolTip = summary.isEmpty ? title : "\(title)\n\(summary)"
    }

    func registerSearchContent() {
        SettingsSearchIndex.registerString(titleLabel.stringValue)
        SettingsSearchIndex.registerString(summaryLabel.stringValue)
        SettingsSearchIndex.registerTarget(for: titleLabel, SettingsSearchHighlight.highlightTarget(titleLabel))
        SettingsSearchIndex.registerTarget(for: summaryLabel, SettingsSearchHighlight.highlightTarget(summaryLabel))
    }

    func setIcon(_ image: NSImage?, size: CGFloat = 32) {
        if let image {
            if iconView.image !== image { iconView.image = image }
            iconView.isHidden = false
            if iconWidthConstraint?.constant == size && iconHeightConstraint?.constant == size { return }
            iconWidthConstraint?.isActive = false
            iconHeightConstraint?.isActive = false
            let w = iconView.widthAnchor.constraint(equalToConstant: size)
            let h = iconView.heightAnchor.constraint(equalToConstant: size)
            w.isActive = true
            h.isActive = true
            iconWidthConstraint = w
            iconHeightConstraint = h
        } else {
            iconView.image = nil
            iconView.isHidden = true
        }
    }

    func setSelected(_ selected: Bool) {
        isSelectedRow = selected
        updateStyle()
    }

    func setHovered(_ hovered: Bool) {
        isHoveredRow = hovered
        updateStyle()
    }

    func setProBadge(_ show: Bool) {
        guard show != (proBadge != nil) else { return }
        proBadge?.superview?.removeFromSuperview()
        proBadge = nil
        if show {
            let badge = ProBadgeView()
            let wrapper = NSView()
            wrapper.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(badge)
            NSLayoutConstraint.activate([
                badge.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                badge.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                badge.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor, constant: 1),
                wrapper.heightAnchor.constraint(equalTo: badge.heightAnchor),
            ])
            titleRow.addArrangedSubview(wrapper)
            proBadge = badge
        }
    }

    private var isWindowKey: Bool { window?.isKeyWindow ?? false }

    private enum LabelRole { case title, summary, chevron }

    // Layer colors do not adapt to the key-window state like AppKit's source-list cells.
    private func textColor(for role: LabelRole) -> NSColor {
        if isSelectedRow {
            return isWindowKey ? .alternateSelectedControlTextColor : .labelColor
        }
        switch role {
            case .title: return .labelColor
            case .summary, .chevron: return .secondaryLabelColor
        }
    }

    private func updateStyle() {
        let isKey = isWindowKey
        let selectedBackground: NSColor
        selectedBackground = isKey ? .controlAccentColor : .unemphasizedSelectedContentBackgroundColor
        let backgroundColor: NSColor
        if isSelectedRow {
            backgroundColor = selectedBackground
        } else if isHoveredRow {
            backgroundColor = selectedBackground.withAlphaComponent(0.14)
        } else {
            backgroundColor = .clear
        }
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: isSelectedRow ? .semibold : .regular)
        withDrawingAppearance { layer?.backgroundColor = backgroundColor.cgColor }
        titleLabel.needsDisplay = true
        summaryLabel.needsDisplay = true
        chevronLabel.needsDisplay = true
        proBadge?.setSelected(isSelectedRow && isKey)
    }
}
