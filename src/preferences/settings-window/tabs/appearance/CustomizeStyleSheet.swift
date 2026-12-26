import Cocoa

private extension AppearanceDetail {
    var title: String {
        switch self {
        case .hideStatusIcons: NSLocalizedString("Hide status icons", comment: "")
        case .hideSpaceNumberLabels: NSLocalizedString("Hide Space number labels", comment: "")
        case .hideColoredCircles: NSLocalizedString("Hide colored circles on mouse hover", comment: "")
        }
    }

    var explanation: String? {
        guard self == .hideStatusIcons else { return nil }
        return NSLocalizedString("AltTab will show if the window is currently minimized or fullscreen with a status icon.", comment: "")
    }
}

final class CustomizeStyleSheet: SheetWindow {
    private static let labelShowTitles = NSLocalizedString("Show titles", comment: "")
    private static let labelTitleTruncation = NSLocalizedString("Title truncation", comment: "")

    static let searchableStrings: [String] = {
        var strings = [labelShowTitles, labelTitleTruncation, IllustratedImageThemeView.placeholderLabelText]
        for detail in AppearanceDetail.allCases {
            strings.append(detail.title)
            if let explanation = detail.explanation { strings.append(explanation) }
        }
        strings += ShowTitlesPreference.allCases.map { $0.localizedString }
        strings += TitleTruncationPreference.allCases.map { $0.localizedString }
        return strings
    }()

    override func makeContentView() -> NSView {
        let artwork = IllustratedImageThemeView(Preferences.appearanceStyle, Self.width)
        let detailTable = TableGroupView(width: Self.width)
        for option in AppearanceDetail.allCases {
            var controls = [NSView]()
            if let explanation = option.explanation {
                controls.append(LabelAndControl.makeInfoButton(searchableTooltipTexts: [explanation], onMouseEntered: { event, view in
                    Popover.shared.show(event: event, positioningView: view, message: explanation)
                }, onMouseExited: { _, _ in Popover.shared.hide() }))
            }
            let toggle = LabelAndControl.makeSwitch(option.rawValue) { [weak artwork] sender in
                guard let toggle = sender as? Switch else { return }
                artwork?.show(option, hidden: toggle.state == .on)
            }
            controls.append(toggle)
            detailTable.addRow(leftViews: [TableGroupView.makeText(option.title)], rightViews: controls, onClick: { [weak toggle] _, _ in
                guard let toggle else { return }
                toggle.state = toggle.state == .on ? .off : .on
            }, onMouseEntered: { [weak artwork, weak toggle] _, _ in
                artwork?.show(option, hidden: toggle?.state == .on)
            })
        }
        let advancedTable = TableGroupView(width: Self.width)
        let showTitles = LabelAndControl.makeDropdown("showTitles", ShowTitlesPreference.allCases) { [weak artwork] _ in
            artwork?.showTitles(Preferences.showTitles)
        }
        advancedTable.addRow(leftText: Self.labelShowTitles, rightViews: showTitles, onMouseEntered: { [weak artwork] _, _ in
            artwork?.showTitles(Preferences.showTitles)
        })
        advancedTable.addRow(leftText: Self.labelTitleTruncation,
                             rightViews: LabelAndControl.makeRadioButtons("titleTruncation", TitleTruncationPreference.allCases))
        for table in [detailTable, advancedTable] {
            table.onMouseExited = { [weak artwork] event, view in artwork?.resetWhenLeaving(event, view) }
        }
        let details = TableGroupSetView(originalViews: [detailTable], padding: 0)
        let advanced = TableGroupSetView(originalViews: [advancedTable], padding: 0)
        return TableGroupSetView(originalViews: [artwork, details, advanced], padding: 0)
    }
}
