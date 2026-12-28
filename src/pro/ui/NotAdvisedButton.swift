import Cocoa

class NotAdvisedButton: NSButton {
    convenience init(_ title: String) {
        self.init(title: title, target: nil, action: nil)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: NSColor.secondaryLabelColor,
            .font: NSFont.systemFont(ofSize: 11),
        ])
    }
}
