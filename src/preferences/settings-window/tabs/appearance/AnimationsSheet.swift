import Cocoa

class AnimationsSheet: SheetWindow {
    private static let title = NSLocalizedString("Animations", comment: "")
    private static let labelDelay = NSLocalizedString("Apparition delay of Switcher", comment: "")
    private static let labelFadeOut = NSLocalizedString("Fade out animation of Switcher", comment: "")
    private static let labelFadeIn = NSLocalizedString("Fade in animation of Preview", comment: "")

    /// Pre-build search index for the open-button. See `SettingsSearchIndex.sheetSearchableStrings`.
    static let searchableStrings: [String] = [title, labelDelay, labelFadeOut, labelFadeIn]

    override func makeContentView() -> NSView {
        let table = TableGroupView(title: Self.title, width: SheetWindow.width)
        let (slider, indicator) = LabelAndControl.makeSlider("windowDisplayDelay", 0, 900, ticks: 19, unit: "ms", width: 180)
        indicator.alignment = .right
        indicator.fit(56, indicator.fittingSize.height)
        table.addRow(leftText: Self.labelDelay, rightViews: [slider, indicator])
        table.addRow(leftText: Self.labelFadeOut, rightViews: LabelAndControl.makeSwitch("fadeOutAnimation"))
        table.addRow(leftText: Self.labelFadeIn, rightViews: LabelAndControl.makeSwitch("previewFadeInAnimation"))
        return table
    }
}
