import Cocoa
import ShortcutRecorder

private protocol ShortcutPane {
    var view: NSView { get }
    func bind(to profile: SwitcherProfile)
}

final class ShortcutEditor {
    private enum Section: Int, CaseIterable {
        case filtering, appearance, ordering

        var title: String {
            switch self {
            case .filtering: NSLocalizedString("Filtering", comment: "")
            case .appearance: NSLocalizedString("Appearance", comment: "")
            case .ordering: NSLocalizedString("Ordering & Grouping", comment: "")
            }
        }

        var keywords: [String] {
            switch self {
            case .filtering: FilterPane.keywords(for: .filtering)
            case .appearance: AppearancePane.searchableStrings
            case .ordering: FilterPane.keywords(for: .ordering)
            }
        }

        func makePane(width: CGFloat) -> any ShortcutPane {
            switch self {
            case .filtering: FilterPane(.filtering, width: width)
            case .appearance: AppearancePane(width: width)
            case .ordering: FilterPane(.ordering, width: width)
            }
        }
    }

    static let triggerLabel = NSLocalizedString("Trigger", comment: "")
    // RecorderControl may have no intrinsic height when the table first measures its rows.
    static let triggerRowContentHeight: CGFloat = 22
    private static var selected = Section.filtering

    let view = NSStackView()
    private let trigger = TriggerBinding()
    private let keyboardTrigger: TableGroupView
    private let gestureTrigger: NSView
    private let tabs: NSSegmentedControl
    private let spacer = NSView()
    private let minimumHeight: NSLayoutConstraint
    private let width: CGFloat
    private var profile = SwitcherProfile.keyboard(.first)
    private var panes = [Section: any ShortcutPane]()

    init(width: CGFloat, gestureTrigger: NSView) {
        self.width = width
        self.gestureTrigger = gestureTrigger
        keyboardTrigger = TableGroupView(width: width)
        keyboardTrigger.addRow(TableGroupView.Row(leftTitle: Self.triggerLabel, rightViews: [trigger.view]))
        let labels = Section.allCases.map(\.title)
        let tabs = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: nil, action: nil)
        self.tabs = tabs
        tabs.selectedSegment = Self.selected.rawValue
        tabs.widthAnchor.constraint(equalToConstant: width).isActive = true
        for index in labels.indices { tabs.setWidth(width / CGFloat(labels.count), forSegment: index) }
        let keywords = Section.allCases.map(\.keywords)
        SettingsSearchIndex.registerTarget(for: tabs, SettingsWindow.highlightTarget(tabs, keywords: keywords))
        SettingsSearchIndex.registerStrings(keywords.flatMap { $0 })
        minimumHeight = view.heightAnchor.constraint(greaterThanOrEqualToConstant: 400)
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .vertical)
        spacer.setContentCompressionResistancePriority(.init(1), for: .vertical)
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = TableGroupSetView.tableGroupSpacing
        view.distribution = .fill
        for item in [keyboardTrigger, gestureTrigger, tabs, spacer] { view.addArrangedSubview(item) }
        view.setCustomSpacing(10, after: keyboardTrigger)
        view.setCustomSpacing(10, after: gestureTrigger)
        tabs.onAction = { [weak self] _ in
            guard let self else { return }
            self.applySelectedSegment(self.tabs.selectedSegment)
        }
    }

    func bind(to profile: SwitcherProfile) {
        self.profile = profile
        keyboardTrigger.isHidden = profile == .gesture
        gestureTrigger.isHidden = profile != .gesture
        minimumHeight.isActive = profile != .gesture
        spacer.isHidden = profile == .gesture
        if case .keyboard(let slot) = profile { trigger.bind(to: slot) }
        show(Self.selected)
    }

    func refreshAppearance() {
        panes[.appearance]?.bind(to: profile)
    }

    func showAppearanceSegment() {
        show(.appearance)
    }

    func applySelectedSegment(_ segment: Int) {
        guard let section = Section(rawValue: segment) else { return }
        show(section)
    }

    private func show(_ section: Section) {
        Self.selected = section
        tabs.selectedSegment = section.rawValue
        if panes[section] == nil {
            let pane = section.makePane(width: width)
            let spacerIndex = view.arrangedSubviews.firstIndex(of: spacer) ?? view.arrangedSubviews.count
            view.insertArrangedSubview(pane.view, at: spacerIndex)
            panes[section] = pane
        }
        for (key, pane) in panes {
            if key == section { pane.bind(to: profile) }
            pane.view.isHidden = key != section
        }
    }
}

private final class TriggerBinding {
    let view: NSStackView
    private let hold = CustomRecorderControl(nil, false, ShortcutSlot.first.key(.holdShortcut))
    private let next = CustomRecorderControl(nil, true, ShortcutSlot.first.key(.nextWindowShortcut))
    private static let holdLabel = NSLocalizedString("Hold", comment: "")
    private static let nextLabel = NSLocalizedString("Select next window", comment: "")
    private var current: ShortcutSlot?

    init() {
        let holdText = LabelAndControl.makeLabel(Self.holdLabel)
        let pressText = LabelAndControl.makeLabel(NSLocalizedString("and press", comment: ""))
        view = NSStackView(views: [holdText, hold, pressText, next])
        view.orientation = .horizontal
        view.alignment = .centerY
        view.spacing = TableGroupView.spacing
        view.heightAnchor.constraint(equalToConstant: ShortcutEditor.triggerRowContentHeight).isActive = true
        for recorder in [hold, next] {
            recorder.onAction = { LabelAndControl.controlWasChanged($0, nil) }
        }
    }

    func bind(to slot: ShortcutSlot) {
        if let current, current != slot {
            ControlsTab.shortcutControls[current.key(.holdShortcut)] = nil
            ControlsTab.shortcutControls[current.key(.nextWindowShortcut)] = nil
        }
        current = slot
        func assign(_ recorder: CustomRecorderControl, _ binding: ShortcutSlot.Binding, _ name: String) {
            let key = slot.key(binding)
            recorder.identifier = NSUserInterfaceItemIdentifier(key)
            recorder.objectValue = Preferences.shortcut(key)
            ControlsTab.shortcutControls[key] = (recorder, name)
        }
        assign(hold, .holdShortcut, Self.holdLabel)
        assign(next, .nextWindowShortcut, Self.nextLabel)
        next.restrictModifiers(hold.objectValue?.modifierFlags ?? [])
        hold.restrictModifiers(next.objectValue?.modifierFlags ?? [])
    }
}

private final class FilterPane: ShortcutPane {
    enum Group {
        case filtering, ordering

        var fields: [ShortcutFilter] {
            switch self {
            case .filtering: [.appsToShow, .spacesToShow, .screensToShow, .showMinimizedWindows,
                              .showHiddenWindows, .showFullscreenWindows, .showWindowlessApps]
            case .ordering: [.showAppsOrWindows, .showTabsAsWindows, .windowOrder]
            }
        }
    }

    static func keywords(for group: Group) -> [String] {
        group.fields.flatMap { [$0.title] + $0.options.map(\.localizedString) }
    }

    let view: NSView
    private let controls: [(ShortcutFilter, NSPopUpButton)]

    init(_ group: Group, width: CGFloat) {
        let table = TableGroupView(width: width)
        controls = group.fields.map { field in
            let popup = PopupButtonLikeSystemSettings(frame: .zero, pullsDown: false)
            popup.addItems(withTitles: field.options.map(\.localizedString))
            popup.onAction = { LabelAndControl.controlWasChanged($0, nil) }
            switch field {
            case .appsToShow, .spacesToShow, .screensToShow:
                table.addRow(leftViews: [TableGroupView.makeText(field.title)], rightViews: [popup])
            default:
                table.addRow(TableGroupView.Row(leftTitle: field.title, rightViews: [popup]))
            }
            return (field, popup)
        }
        view = table
    }

    func bind(to profile: SwitcherProfile) {
        for (field, popup) in controls {
            let key = profile.key(field.rawValue)
            popup.identifier = NSUserInterfaceItemIdentifier(key)
            popup.selectItem(at: Preferences.store.choiceIndex(key, field.options))
        }
    }
}

private extension ShortcutFilter {
    var title: String {
        switch self {
        case .appsToShow: NSLocalizedString("Show windows from applications", comment: "")
        case .spacesToShow: NSLocalizedString("Show windows from Spaces", comment: "")
        case .screensToShow: NSLocalizedString("Show windows from screens", comment: "")
        case .showMinimizedWindows: NSLocalizedString("Show minimized windows", comment: "")
        case .showHiddenWindows: NSLocalizedString("Show hidden windows", comment: "")
        case .showFullscreenWindows: NSLocalizedString("Show fullscreen windows", comment: "")
        case .showWindowlessApps: NSLocalizedString("Show apps with no open window", comment: "")
        case .showAppsOrWindows: NSLocalizedString("Group apps", comment: "")
        case .showTabsAsWindows: NSLocalizedString("Group tabs", comment: "")
        case .windowOrder: NSLocalizedString("Order windows by", comment: "")
        }
    }

    var options: [MacroPreference] {
        switch self {
        case .appsToShow: AppsToShowPreference.allCases
        case .spacesToShow: SpacesToShowPreference.allCases
        case .screensToShow: ScreensToShowPreference.allCases
        case .showMinimizedWindows, .showHiddenWindows, .showWindowlessApps: ShowHowPreference.allCases
        case .showFullscreenWindows: [ShowHowPreference.show, ShowHowPreference.hide]
        case .showAppsOrWindows: GroupAppsPreference.allCases
        case .showTabsAsWindows: GroupTabsPreference.allCases
        case .windowOrder: WindowOrderPreference.allCases
        }
    }
}

private final class AppearancePane: ShortcutPane {
    static let searchableStrings: [String] = [
        AppearanceTab.labelSize,
        AppearanceTab.labelTheme,
        AppearanceTab.labelShortcutStyle,
        AppearanceTab.labelPreviewSelectedWindow,
        ProBadgeView.proLabel,
    ] + AppearanceStylePreference.allCases.map { $0.localizedString }
      + AppearanceSizePreference.allCases.map { $0.localizedString }
      + AppearanceThemePreference.allCases.map { $0.localizedString }
      + ShortcutStylePreference.allCases.map { $0.localizedString }

    let view: NSView
    private let controls = AppearanceOverride.allCases.map { OverrideControl($0) }

    init(width: CGFloat) {
        let table = TableGroupView(width: width)
        for control in controls {
            let views = [control.view, control.unlink]
            switch control.field {
            case .appearanceStyle:
                let row = NSStackView(views: views)
                row.orientation = .horizontal
                row.alignment = .centerY
                row.spacing = TableGroupView.padding
                table.addRow(secondaryViews: [row], secondaryViewsAlignment: .centerX)
            case .appearanceSize: table.addRow(leftText: AppearanceTab.labelSize, rightViews: views)
            case .appearanceTheme: table.addRow(leftText: AppearanceTab.labelTheme, rightViews: views)
            case .shortcutStyle: table.addRow(leftText: AppearanceTab.labelShortcutStyle, rightViews: views)
            case .previewFocusedWindow: table.addRow(leftText: AppearanceTab.labelPreviewSelectedWindow, rightViews: views)
            }
        }
        view = table
    }

    func bind(to profile: SwitcherProfile) {
        for control in controls { control.bind(to: profile) }
    }
}

private final class OverrideControl {
    private enum Input {
        case radios(NSStackView, [ImageTextButtonView])
        case segments(NSSegmentedControl, ProBadgeView.SegmentOverlay?)
        case toggle(Switch)
    }

    private static let syncImage = NSImage.fromSymbol(.link, pointSize: 14)
    let field: AppearanceOverride
    let unlink = LabelAndControl.makeOverrideSymbolButton()
    private let input: Input
    private var profile = SwitcherProfile.keyboard(.first)
    private var key: String { field.key(profile.index) }
    private var stored: Lookup<Int> { Preferences.store.overrideIndex(field, profile.index) }

    var view: NSView {
        switch input {
        case .radios(let stack, _): stack
        case .segments(let segments, _): segments
        case .toggle(let button): button
        }
    }

    private var globalIndex: Int {
        switch field {
        case .appearanceStyle: Preferences.appearanceStyle.index
        case .appearanceTheme: Preferences.appearanceTheme.index
        case .appearanceSize: Preferences.appearanceSize.index
        case .shortcutStyle: Preferences.shortcutStyle.index
        case .previewFocusedWindow: Preferences.previewSelectedWindow ? 1 : 0
        }
    }

    init(_ field: AppearanceOverride) {
        self.field = field
        let key = field.key(0)
        unlink.toolTip = NSLocalizedString("Sync with global value", comment: "")
        switch field {
        case .appearanceStyle:
            let stack = LabelAndControl.makeImageRadioButtons(key, AppearanceStylePreference.allCases, buttonSpacing: 10)
            AppearanceTab.addProBadgesToStyleButtons(stack)
            input = .radios(stack, stack.arrangedSubviews.compactMap { $0 as? ImageTextButtonView })
        case .appearanceSize:
            let control = LabelAndControl.makeSegmentedControl(key, AppearanceSizePreference.allCases, segmentWidth: 100)
            input = .segments(control, AppearanceTab.addProBadgeToAutoSegment(control))
        case .appearanceTheme:
            input = .segments(LabelAndControl.makeSegmentedControl(key, AppearanceThemePreference.allCases, segmentWidth: 100), nil)
        case .shortcutStyle:
            let control = LabelAndControl.makeSegmentedControl(key, ShortcutStylePreference.allCases, segmentWidth: 100)
            input = .segments(control, AppearanceTab.addProBadgeToShortcutStyleSegment(control))
        case .previewFocusedWindow:
            input = .toggle(LabelAndControl.makeSwitch(key))
        }
        unlink.onAction = { [weak self] _ in
            guard let self else { return }
            Preferences.removeOverride(field, self.profile.index)
            self.render()
        }
        switch input {
        case .radios(_, let buttons):
            for (index, button) in buttons.enumerated() {
                button.onClick = { [weak self] _ in self?.choose(index) }
            }
        case .segments(let control, _):
            control.onAction = { [weak self, weak control] _ in
                guard let control else { return }
                self?.choose(control.selectedSegment)
            }
        case .toggle(let button):
            button.onAction = { [weak self, weak button] _ in
                guard let button else { return }
                self?.choose(button.state == .on ? 1 : 0)
            }
        }
    }

    func bind(to profile: SwitcherProfile) {
        self.profile = profile
        view.identifier = NSUserInterfaceItemIdentifier(key)
        render()
    }

    private func render() {
        let selection = stored
        let index = selection.value ?? globalIndex
        if selection != .absent, unlink.image == nil { unlink.image = Self.syncImage }
        unlink.isHidden = selection == .absent
        switch input {
        case .radios(_, let buttons):
            for (offset, button) in buttons.enumerated() { button.state = offset == index ? .on : .off }
        case .segments(let control, let overlay):
            control.selectedSegment = index
            overlay?.refresh()
        case .toggle(let button):
            button.setSilently(index == 1 ? .on : .off)
        }
    }

    private func choose(_ index: Int) {
        guard field.indices.contains(index) else { return render() }
        if LicenseManager.shared.isProLocked, let gate = ProGatedPreferences.forPreferenceKey(field.rawValue),
           gate.proIndices.contains(index) {
            render()
            UpgradeTab.navigateToUpgradeTab(for: gate.feature)
            return
        }
        let decision = OverrideClickResolver.decide(newIndex: index, stored: stored, globalIndex: globalIndex, valueAtIndex: field.encode)
        if case .write(let value) = decision { Preferences.set(key, value) }
        render()
    }
}
