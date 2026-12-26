import Cocoa
import ShortcutRecorder

typealias EventClosure = (NSEvent, NSView) -> Void

class MouseHoverView: NSView {
    var onMouseEntered: EventClosure?
    var onMouseExited: EventClosure?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for trackingArea in trackingAreas {
            removeTrackingArea(trackingArea)
        }
        let newTrackingArea = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(newTrackingArea)
    }

    override func mouseEntered(with event: NSEvent) {
        onMouseEntered?(event, self)
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExited?(event, self)
    }
}

class ClickHoverImageView: MouseHoverView {
    var onClick: EventClosure?
    var searchableStrings = [String]()

    init(infoCircle: NSView) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(infoCircle)
        let clickGesture = NSClickGestureRecognizer(target: self, action: #selector(handleClick(_:)))
        addGestureRecognizer(clickGesture)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func handleClick(_ sender: NSClickGestureRecognizer) {
        if let event = sender.view?.window?.currentEvent {
            onClick?(event, self)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }
}

class LabelAndControl: NSObject {
    private static let overrideSymbolButtonSize = CGFloat(20)

    static func makeImageRadioButtons(_ rawName: String,
                                      _ macroPreferences: [ImageMacroPreference],
                                      extraAction: ActionClosure? = nil,
                                      buttonSpacing: CGFloat = 15,
                                      proGatedIndices: Set<Int> = []) -> NSStackView {
        SettingsSearchIndex.registerStrings(macroPreferences.map { $0.localizedString })
        let selected = Preferences.store.choiceIndex(rawName, macroPreferences)
        let buttonViews = macroPreferences.enumerated().map { (index, preference) -> ImageTextButtonView in
            let state: NSControl.StateValue = selected == index ? .on : .off
            let buttonView = ImageTextButtonView(title: preference.localizedString, rawName: rawName, image: preference.image, state: state)
            buttonView.onClick = { [weak buttonView] control in
                guard let buttonView else { return }
                let siblings = (buttonView.superview as? NSStackView)?.arrangedSubviews.compactMap { $0 as? ImageTextButtonView } ?? []
                if LicenseManager.shared.isProLocked && proGatedIndices.contains(index) {
                    let storedIndex = Preferences.store.choiceIndex(rawName, macroPreferences)
                    siblings.enumerated().forEach { (i, b) in b.state = (i == storedIndex) ? .on : .off }
                    UpgradeTab.navigateToUpgradeTab(for: .styles)
                    return
                }
                siblings.enumerated().forEach { (i, otherButtonView) in
                    if otherButtonView != buttonView {
                        otherButtonView.state = i == index ? .on : .off
                    }
                }
                controlWasChanged(buttonView.button, String(index))
                extraAction?(buttonView.button)
            }
            return buttonView
        }
        let view = NSStackView(views: buttonViews)
        view.orientation = .horizontal
        view.distribution = .fillEqually
        view.spacing = buttonSpacing
        view.alignment = .centerY
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        buttonViews.forEach {
            $0.setContentHuggingPriority(.defaultLow, for: .horizontal)
            $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        return view
    }

    static func makeSwitch(_ rawName: String, extraAction: ActionClosure? = nil) -> Switch {
        let button = Switch(Preferences.store.bool(rawName))
        return setupControl(button, rawName, extraAction: extraAction)
    }

    static func makeOverrideSymbolButton(target: AnyObject? = nil, action: Selector? = nil) -> NSButton {
        let button = NSButton(title: "", target: target, action: action)
        button.imagePosition = .imageOnly
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.contentTintColor = .controlAccentColor
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: overrideSymbolButtonSize).isActive = true
        button.heightAnchor.constraint(equalToConstant: overrideSymbolButtonSize).isActive = true
        button.isHidden = true
        return button
    }

    static func makeInfoButton(size: CGFloat = 16,
                               searchableTooltipTexts: [String] = [],
                               onClick: EventClosure? = nil,
                               onMouseEntered: EventClosure? = nil,
                               onMouseExited: EventClosure? = nil) -> ClickHoverImageView {
        let imageView = TileFontIconView(symbol: .circledInfo, size: size, color: .labelColor)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        let view = ClickHoverImageView(infoCircle: imageView)
        view.searchableStrings = Array(Set(searchableTooltipTexts.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter {
            !$0.isEmpty
        }))
        SettingsSearchIndex.registerStrings(view.searchableStrings)
        SettingsSearchIndex.registerTarget(for: view, SettingsWindow.highlightTarget(view))
        view.onClick = onClick
        view.onMouseEntered = onMouseEntered
        view.onMouseExited = onMouseExited
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: view.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        return view
    }

    static func dropdown_(_ rawName: String, _ macroPreferences: [MacroPreference]) -> NSPopUpButton {
        let popUp = PopupButtonLikeSystemSettings()
        popUp.addItems(withTitles: macroPreferences.map {
            $0.localizedString
        })
        popUp.selectItem(at: Preferences.store.choiceIndex(rawName, macroPreferences))
        return popUp
    }

    static func makeDropdown(_ rawName: String, _ macroPreferences: [MacroPreference], extraAction: ActionClosure? = nil) -> NSPopUpButton {
        let dropdown = dropdown_(rawName, macroPreferences)
        SettingsSearchIndex.registerStrings(macroPreferences.map { $0.localizedString })
        SettingsSearchIndex.registerTarget(for: dropdown, SettingsWindow.highlightTarget(dropdown))
        return setupControl(dropdown, rawName, extraAction: extraAction)
    }

    static func makeRadioButtons(_ rawName: String, _ macroPreferences: [MacroPreference], extraAction: ActionClosure? = nil) -> [NSButton] {
        let selected = Preferences.store.choiceIndex(rawName, macroPreferences)
        return macroPreferences.enumerated().map { index, choice in
            let button = NSButton(radioButtonWithTitle: choice.localizedString, target: nil, action: nil)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.state = selected == index ? .on : .off
            SettingsSearchIndex.registerString(choice.localizedString)
            return setupControl(button, rawName, String(index), extraAction: extraAction)
        }
    }

    static func makeSegmentedControl(_ rawName: String, _ choices: [MacroPreference], segmentWidth: CGFloat,
                                     updateBadge: (() -> Void)? = nil) -> NSSegmentedControl {
        let labels = choices.map { $0.localizedString }
        let button = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: nil, action: nil)
        button.translatesAutoresizingMaskIntoConstraints = false
        SettingsSearchIndex.registerStrings(labels)
        SettingsSearchIndex.registerTarget(for: button, SettingsWindow.highlightTarget(button))
        for (index, choice) in choices.enumerated() {
            let label = labels[index]
            let symbol = (choice as? SfSymbolMacroPreference)?.symbol
            if let symbol { button.setImage(segmentImage(symbol, label, button, segmentWidth), forSegment: index) }
            button.setWidth(segmentWidth, forSegment: index)
            // AppKit hides the text rect. Allow 12 pt for padding plus 20 pt for the symbol and gap.
            let available = segmentWidth - 12 - (symbol == nil ? 0 : 20)
            if segmentLabelWidth(label, button) > available { button.setToolTip(label, forSegment: index) }
        }
        button.widthAnchor.constraint(equalToConstant: segmentWidth * CGFloat(choices.count)).isActive = true
        button.selectedSegment = Preferences.store.choiceIndex(rawName, choices)
        button.identifier = NSUserInterfaceItemIdentifier(rawName)
        button.onAction = { [weak button] _ in
            guard let button else { return }
            if LicenseManager.shared.isProLocked, let gate = ProGatedPreferences.forPreferenceKey(rawName),
               gate.proIndices.contains(button.selectedSegment) {
                button.selectedSegment = Preferences.store.choiceIndex(rawName, choices)
                updateBadge?()
                UpgradeTab.navigateToUpgradeTab(for: gate.feature)
                return
            }
            controlWasChanged(button, nil)
            updateBadge?()
        }
        return button
    }

    // AppKit draws the image on the leading side. The half point keeps clear of AppKit's truncation threshold.
    private static func segmentImage(_ symbol: Symbols, _ label: String, _ control: NSSegmentedControl, _ segmentWidth: CGFloat) -> NSImage {
        let icon = NSImage.fromSymbol(symbol, pointSize: SegmentSymbol.pointSize, margin: SegmentSymbol.margin)
        let glyphWidth = icon.size.width - 2 * SegmentSymbol.margin
        let availableWidth = segmentWidth > 0 ? segmentWidth - 0.5 : .greatestFiniteMagnitude
        let spacing = SegmentSymbol.spacing(glyphWidth: glyphWidth, labelWidth: segmentLabelWidth(label, control), availableWidth: availableWidth)
        let x = (control.userInterfaceLayoutDirection == .rightToLeft ? spacing.after : spacing.before) - SegmentSymbol.margin
        let image = NSImage(size: NSSize(width: spacing.before + glyphWidth + spacing.after, height: icon.size.height), flipped: false) { _ in
            icon.draw(at: NSPoint(x: x, y: 0), from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func segmentLabelWidth(_ label: String, _ control: NSSegmentedControl) -> CGFloat {
        return (label as NSString).size(withAttributes: [.font: control.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)]).width
    }

    static func makeSlider(_ rawName: String, _ minValue: Double, _ maxValue: Double, ticks: Int,
                           unit: String, width: CGFloat) -> (NSSlider, NSTextField) {
        let value = Preferences.store.int(rawName)
        let formatter = MeasurementFormatter()
        formatter.numberFormatter = NumberFormatter()
        let suffixText = formatter.string(from: Measurement(value: Double(value), unit: Unit(symbol: unit)))
        let slider = NSSlider()
        slider.minValue = minValue
        slider.maxValue = maxValue
        slider.stringValue = String(value)
        slider.isContinuous = true
        slider.numberOfTickMarks = ticks
        slider.allowsTickMarkValuesOnly = true
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.addOrUpdateConstraint(slider.widthAnchor, width)
        let suffix = makeSuffix(rawName, suffixText)
        setupControl(slider, rawName) { [weak suffix] control in
            suffix?.stringValue = formatter.string(from: Measurement(value: control.doubleValue, unit: Unit(symbol: unit)))
        }
        return (slider, suffix)
    }

    @discardableResult
    static func setupControl<Control: NSControl>(_ control: Control, _ rawName: String, _ controlId: String? = nil, extraAction: ActionClosure? = nil) -> Control {
        control.identifier = NSUserInterfaceItemIdentifier(rawName)
        control.onAction = {
            controlWasChanged($0, controlId)
            extraAction?($0)
        }
        return control
    }

    static func controlWasChanged(_ senderControl: NSControl, _ controlId: String?) {
        guard let key = senderControl.identifier?.rawValue else { return }
        if let recorderControl = senderControl as? RecorderControl {
            let oldValue = Preferences.shortcut(key)
            let newValue = recorderControl.objectValue
            if oldValue == nil && newValue == nil { return }
            if let oldValue, let newValue, oldValue.isEqual(newValue) { return }
            Preferences.setShortcut(key, newValue, stringRepresentation: recorderControl.stringValue)
            return
        }
        guard let value = controlValue(senderControl, controlId),
              value != UserDefaults.standard.string(forKey: key) else { return }
        Preferences.set(key, value)
    }

    static func makeLabel(_ labelText: String, shouldFit: Bool = true) -> NSTextField {
        let label = TextField(labelText)
        label.isSelectable = false
        label.usesSingleLineMode = true
        label.alignment = .right
        if shouldFit {
            label.fit()
        }
        SettingsSearchIndex.registerString(labelText)
        SettingsSearchIndex.registerTarget(for: label, SettingsSearchHighlight.highlightTarget(label))
        return label
    }

    private static func makeSuffix(_ controlName: String, _ text: String) -> NSTextField {
        let suffix = NSTextField(labelWithString: text)
        suffix.textColor = .gray
        suffix.identifier = NSUserInterfaceItemIdentifier(controlName + "_suffix")
        SettingsSearchIndex.registerTarget(for: suffix, SettingsSearchHighlight.highlightTarget(suffix))
        return suffix
    }

    private static func controlValue(_ control: NSControl, _ controlId: String?) -> String? {
        switch control {
        case let popup as NSPopUpButton:
            return popup.indexOfSelectedItem >= 0 ? String(popup.indexOfSelectedItem) : nil
        case let slider as NSSlider:
            return Int(exactly: slider.doubleValue.rounded(.toNearestOrEven)).map { String($0) }
        case let button as NSButton:
            if let controlId { return button.state == .on ? controlId : nil }
            return String(button.state == .on)
        case let segments as NSSegmentedControl:
            return segments.selectedSegment >= 0 ? String(segments.selectedSegment) : nil
        default:
            return control.stringValue
        }
    }
}
