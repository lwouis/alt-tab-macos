import Cocoa

final class WindowlessAppIndicator: NSView {
    init(tooltip: String?) {
        super.init(frame: .zero)
        applySize()
        toolTip = tooltip
    }

    required init?(coder: NSCoder) { nil }

    func applySize() {
        let titles = Appearance.layout.style == .titles
        let width: CGFloat = (titles ? 6 : 10) + (Appearance.layout.resolvedSize == .large ? 2 : 0)
        let size = CGSize(width: width, height: titles ? 3 : 5)
        if frame.size != size { frame.size = size }
    }

    override func draw(_ dirtyRect: NSRect) {
        Appearance.fontColor.withAlphaComponent(0.5).setFill()
        let radius: CGFloat = bounds.height == 3 ? 1 : 2
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}
