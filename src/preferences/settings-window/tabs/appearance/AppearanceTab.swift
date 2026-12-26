import Cocoa

class IllustratedImageThemeView: ClickHoverImageView {
    override var acceptsFirstResponder: Bool { false }
    static let padding = CGFloat(4)
    // The source artwork has a 12 pt radius on a 320 pt canvas.
    private static let artworkCornerRatio = CGFloat(12) / 320
    static let placeholderLabelText = NSLocalizedString("Applies in other Appearances", comment: "")
    private let style: AppearanceStylePreference
    private let imageView: LocalizedIllustrationView
    private let placeholder = NSTextField(labelWithString: IllustratedImageThemeView.placeholderLabelText)
    private let imageCornerRadius: CGFloat

    init(_ style: AppearanceStylePreference, _ width: CGFloat) {
        self.style = style
        let imageWidth = width - IllustratedImageThemeView.padding
        imageCornerRadius = imageWidth * Self.artworkCornerRatio
        imageView = LocalizedIllustrationView(style.artwork)
        super.init(infoCircle: imageView)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.layer?.masksToBounds = true
        imageView.layer?.cornerRadius = imageCornerRadius
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        let imageHeight = imageWidth / 1.6
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalToConstant: imageWidth),
            imageView.heightAnchor.constraint(equalToConstant: imageHeight),
            imageView.topAnchor.constraint(equalTo: topAnchor, constant: IllustratedImageThemeView.padding),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -IllustratedImageThemeView.padding),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: IllustratedImageThemeView.padding),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -IllustratedImageThemeView.padding),
        ])
        placeholder.font = NSFont.systemFont(ofSize: NSFont.systemFontSize + 3)
        placeholder.textColor = .secondaryLabelColor
        placeholder.alignment = .center
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        placeholder.isHidden = true
        addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: centerYAnchor),
            placeholder.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: IllustratedImageThemeView.padding + 8),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -(IllustratedImageThemeView.padding + 8)),
        ])
        show(style.artwork)
        onClick = { [weak self] _, _ in self?.show(style.artwork) }
    }

    required init?(coder: NSCoder) { nil }

    private func show(_ artwork: String?) {
        layer?.cornerRadius = imageCornerRadius + Self.padding
        layer?.borderColor = (artwork == style.artwork ? NSColor.lightGray : NSColor.systemAccentColor).cgColor
        layer?.borderWidth = 3
        placeholder.isHidden = artwork != nil
        imageView.isHidden = artwork == nil
        if let artwork { imageView.artwork = artwork }
    }

    func showTitles(_ preference: ShowTitlesPreference) {
        show(preference.artwork(in: style))
    }

    func show(_ detail: AppearanceDetail, hidden: Bool) {
        show(detail.artwork(in: style, hidden: hidden))
    }

    func resetWhenLeaving(_ event: NSEvent, _ view: NSView) {
        guard !view.bounds.contains(view.convert(event.locationInWindow, from: nil)) else { return }
        show(style.artwork)
    }
}

class Popover: NSPopover {
    static let shared = Popover()
    private var hidingInitiated = true
    private var searchQuery: SettingsSearch.Query?
    private var currentMessage = ""
    private weak var currentMessageLabel: NSTextField?
    private var appearanceObservation: NSKeyValueObservation?

    override init() {
        super.init()
        delegate = self
        contentViewController = NSViewController()
        behavior = .semitransient
    }

    required init?(coder: NSCoder) { nil }

    func hide() {
        performClose(nil)
    }

    func updateSearchContext(_ query: SettingsSearch.Query?) {
        searchQuery = query
        applySearchHighlightToCurrentMessage()
    }

    func show(event: NSEvent, positioningView: NSView, message: String, extraView: NSView? = nil) {
        if !hidingInitiated { return }
        hidingInitiated = false
        let view = NSView()
        let label = NSTextField(labelWithString: message)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        label.isEditable = false
        label.isSelectable = true
        label.font = NSFont.systemFont(ofSize: 12)
        let actualView: NSView = extraView.map { StackView([label, $0], .vertical) as NSView } ?? label
        view.addSubview(actualView)
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(lessThanOrEqualToConstant: 400),
            actualView.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            actualView.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
            actualView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            actualView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
        ])
        currentMessage = message
        currentMessageLabel = label
        applySearchHighlightToCurrentMessage()
        contentViewController?.view = view
        let locationInWindow = event.locationInWindow
        let locationInPositioningView = positioningView.convert(locationInWindow, from: nil)
        let rect = CGRect(origin: locationInPositioningView, size: .zero)
        appearanceObservation = observeUI(positioningView, \.effectiveAppearance, initial: true) { [weak self] view in
            self?.appearance = view.effectiveAppearance
        }
        show(relativeTo: rect, of: positioningView, preferredEdge: .minX)
    }

    private func applySearchHighlightToCurrentMessage() {
        guard let label = currentMessageLabel else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: label.font ?? NSFont.systemFont(ofSize: 12),
            .foregroundColor: label.textColor ?? NSColor.labelColor
        ]
        let text = HighlightedText(currentMessage, matching: searchQuery?.ranges(in: currentMessage) ?? [])
        label.attributedStringValue = text.attributed(attributes, inlineBackground: true)
    }
}

extension Popover: NSPopoverDelegate {
    func popoverWillClose(_ notification: Notification) {
        appearanceObservation = nil
        hidingInitiated = true
        currentMessage = ""
        currentMessageLabel = nil
    }
}

class AppearanceTab: NSObject {
    static let labelSize = NSLocalizedString("Size", comment: "")
    static let labelTheme = NSLocalizedString("Theme", comment: "")
    static let labelShortcutStyle = NSLocalizedString("After keys are released", comment: "")
    static let labelPreviewSelectedWindow = NSLocalizedString("Preview selected window", comment: "")

    private static weak var styleButtonsStack: NSStackView?
    private static var autoSegmentOverlayRef: ProBadgeView.SegmentOverlay?
    private static var shortcutStyleSegmentOverlayRef: ProBadgeView.SegmentOverlay?
    private static var proLockObserver: NSObjectProtocol?

    private static var overrideInfoIcons = [AppearanceOverride: NSButton]()

    static func initTab(_ window: SettingsWindow) -> NSView {
        if proLockObserver == nil {
            proLockObserver = NotificationCenter.default.observeOnMain(ProTransitionManager.proLockStateDidChangeNotification) { refreshProLockUi() }
        }
        return makeView(window)
    }

    static func cleanup() {
        NotificationCenter.default.removeObserver(&proLockObserver)
        autoSegmentOverlayRef = nil
        shortcutStyleSegmentOverlayRef = nil
        overrideInfoIcons.removeAll()
    }

    private static func makeView(_ window: SettingsWindow) -> NSStackView {
        let appearanceView = makeAppearanceView(window)
        let animationsButton = window.sheetButton(.animations)
        let multipleScreensView = makeMultipleScreensView()
        let view = TableGroupSetView(originalViews: [appearanceView, multipleScreensView, animationsButton], titleTableGroupSpacing: 15, padding: 0, bottomPadding: 0)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: view.fittingSize.width).isActive = true
        return view
    }

    private static func makeAppearanceView(_ window: SettingsWindow) -> NSView {
        let table = TableGroupView(subTitle: NSLocalizedString("Switch between 3 different styles. You can customize them.", comment: ""),
            width: SettingsWindow.contentWidth)
        let styleButtons = LabelAndControl.makeImageRadioButtons("appearanceStyle", AppearanceStylePreference.allCases, extraAction: { [weak window] _ in
            window?.link(.style).invalidate()
        }, buttonSpacing: 10, proGatedIndices: ProGatedPreferences.appearanceStyle.proIndices)
        addProBadgesToStyleButtons(styleButtons)
        styleButtonsStack = styleButtons
        let styleOverrideIcon = makeOverrideIcon(.appearanceStyle)
        let styleRow = NSStackView(views: [styleButtons, styleOverrideIcon])
        styleRow.orientation = .horizontal
        styleRow.alignment = .centerY
        styleRow.spacing = TableGroupView.padding
        table.addRow(secondaryViews: [styleRow], secondaryViewsAlignment: .centerX)
        let sizeControl = LabelAndControl.makeSegmentedControl("appearanceSize", AppearanceSizePreference.allCases,
                                                               segmentWidth: 105, updateBadge: { autoSegmentOverlayRef?.refresh() })
        autoSegmentOverlayRef = addProBadgeToAutoSegment(sizeControl)
        table.addRow(leftText: AppearanceTab.labelSize,
            rightViews: [sizeControl, makeOverrideIcon(.appearanceSize)])
        table.addRow(leftText: AppearanceTab.labelTheme,
            rightViews: [LabelAndControl.makeSegmentedControl("appearanceTheme", AppearanceThemePreference.allCases, segmentWidth: 105),
                         makeOverrideIcon(.appearanceTheme)])
        addAfterKeysReleasedRow(table)
        addPreviewSelectedWindowRow(table)
        table.addRow(rightViews: window.sheetButton(.style))
        refreshAllOverrideInfoLabels()
        return table
    }

    private static let overrideImage = NSImage.fromSymbol(.arrowTriangleBranch, pointSize: 14, rotated180: true)

    private static func makeOverrideIcon(_ field: AppearanceOverride) -> NSButton {
        let button = LabelAndControl.makeOverrideSymbolButton(target: self, action: #selector(overrideInfoClicked(_:)))
        button.identifier = NSUserInterfaceItemIdentifier(field.key(0))
        overrideInfoIcons[field] = button
        return button
    }

    private static func refreshOverrideInfoIcon(_ field: AppearanceOverride) {
        guard let icon = overrideInfoIcons[field] else { return }
        let indices = Preferences.shortcutIndicesWithDifferentValue(field)
        if indices.isEmpty {
            icon.isHidden = true
            icon.toolTip = nil
        } else {
            let numbers = indices.map { String($0 + 1) }.joined(separator: ", ")
            icon.toolTip = NSLocalizedString("Overridden in Shortcut:", comment: "") + " " + numbers
            if icon.image == nil { icon.image = overrideImage }
            icon.tag = indices[0]
            icon.isHidden = false
        }
    }

    static func refreshAllOverrideInfoLabels() {
        let refresh = {
            for field in AppearanceOverride.allCases {
                refreshOverrideInfoIcon(field)
            }
        }
        if let window = SettingsWindow.shared {
            window.preserveScrollPosition(during: refresh)
        } else {
            refresh()
        }
    }

    @objc static func overrideInfoClicked(_ sender: NSButton) {
        SettingsWindow.shared?.navigateToSection(.controls)
        ControlsTab.selectShortcutAndShowAppearance(sender.tag)
    }

    private static func addAfterKeysReleasedRow(_ table: TableGroupView) {
        let control = LabelAndControl.makeSegmentedControl("shortcutStyle", ShortcutStylePreference.allCases,
            segmentWidth: 105, updateBadge: { shortcutStyleSegmentOverlayRef?.refresh() })
        shortcutStyleSegmentOverlayRef = addProBadgeToShortcutStyleSegment(control)
        table.addRow(leftText: AppearanceTab.labelShortcutStyle,
            rightViews: [control, makeOverrideIcon(.shortcutStyle)])
    }

    static func addProBadgeToShortcutStyleSegment(_ control: NSSegmentedControl) -> ProBadgeView.SegmentOverlay? {
        let selection = ShortcutStylePreference.searchOnRelease
        return ProBadgeView.attachToLastSegment(of: control, label: selection.localizedString, symbol: selection.symbol)
    }

    private static func addPreviewSelectedWindowRow(_ table: TableGroupView) {
        let switchControl = LabelAndControl.makeSwitch("previewFocusedWindow")
        _ = table.addRow(leftText: AppearanceTab.labelPreviewSelectedWindow,
            rightViews: [switchControl, makeOverrideIcon(.previewFocusedWindow)])
    }

    private static func makeMultipleScreensView() -> NSView {
        let table = TableGroupView(title: NSLocalizedString("Multiple screens", comment: ""), width: SettingsWindow.contentWidth)
        _ = table.addRow(leftText: NSLocalizedString("Show on", comment: ""),
            rightViews: LabelAndControl.makeDropdown("showOnScreen", ShowOnScreenPreference.allCases))
        return table
    }

    static func addProBadgeToAutoSegment(_ control: NSSegmentedControl) -> ProBadgeView.SegmentOverlay? {
        let selection = AppearanceSizePreference.auto
        return ProBadgeView.attachToLastSegment(of: control, label: selection.localizedString, symbol: selection.symbol)
    }

    static func addProBadgesToStyleButtons(_ stackView: NSStackView) {
        for (index, view) in stackView.arrangedSubviews.enumerated() {
            guard ProGatedPreferences.appearanceStyle.proIndices.contains(index), let buttonView = view as? ImageTextButtonView else { continue }
            let badge = ProBadgeView()
            buttonView.addSubview(badge)
            NSLayoutConstraint.activate([
                badge.leadingAnchor.constraint(equalTo: buttonView.label.trailingAnchor, constant: 4),
                badge.centerYAnchor.constraint(equalTo: buttonView.label.centerYAnchor, constant: 1),
            ])
        }
    }

    static func refreshProLockUi() {
        if let styleButtons = styleButtonsStack {
            let storedStyle = Preferences.store.choiceIndex("appearanceStyle", AppearanceStylePreference.allCases)
            for (index, view) in styleButtons.arrangedSubviews.enumerated() {
                guard let buttonView = view as? ImageTextButtonView else { continue }
                buttonView.state = (index == storedStyle) ? .on : .off
            }
        }
        autoSegmentOverlayRef?.select(Preferences.store.choiceIndex("appearanceSize", AppearanceSizePreference.allCases))
        shortcutStyleSegmentOverlayRef?.select(Preferences.store.choiceIndex("shortcutStyle", ShortcutStylePreference.allCases))
    }

}
