import Cocoa

class ShortcutsWhenActiveSheet: SheetWindow {
    private static let title = NSLocalizedString("Shortcuts when active", comment: "")
    private static let commands = Preferences.staticShortcutKeys.map { (key: $0, label: ControlsTab.staticShortcutLabels[$0]!) }
    static let searchableStrings = [title] + commands.map { $0.label } + [ProBadgeView.proLabel]

    override func makeContentView() -> NSView {
        let table = TableGroupView(title: Self.title, width: SheetWindow.width)
        for (key, label) in Self.commands {
            let input = CustomRecorderControl(Preferences.shortcut(key), true, key)
            _ = LabelAndControl.setupControl(input, key, extraAction: ControlsTab.shortcutChangedCallback)
            ControlsTab.shortcutChangedCallback(input)
            ControlsTab.shortcutControls[key] = (input, label)
            let row = table.addRow(leftText: label, rightViews: input)
            if key == "searchShortcut" { addProBadgeToLeftLabel(row) }
        }
        return table
    }

    private func addProBadgeToLeftLabel(_ rowInfo: TableGroupView.RowInfo) {
        guard let label = rowInfo.leftViews?.first else { return }
        let badge = ProBadgeView()
        label.superview?.addSubview(badge)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 4),
            badge.centerYAnchor.constraint(equalTo: label.centerYAnchor, constant: 1),
        ])
    }
}
