import Cocoa

class DynamicColorTextField: NSTextField {
    var colorProvider: (() -> NSColor)?

    override func viewWillDraw() {
        super.viewWillDraw()
        if let newColor = colorProvider?(), textColor != newColor {
            textColor = newColor
        }
    }
}
