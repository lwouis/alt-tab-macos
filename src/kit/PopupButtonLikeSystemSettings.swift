import Cocoa

// AppKit reserves space for the longest menu item. Measuring one item on every layout
// pass cost about 50 ms per focus change across the Settings window on macOS 26.
final class PopupButtonLikeSystemSettings: NSPopUpButton {
    private struct Metrics: Equatable {
        let title: String
        let imageSize: NSSize?
        let font: NSFont?
        let controlSize: NSControl.ControlSize
        let bezel: NSButton.BezelStyle
        let arrow: UInt
        let position: NSControl.ImagePosition
        let hoverBorder: Bool
    }
    private var measurement: (metrics: Metrics, size: NSSize)?

    convenience init() {
        self.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    override var intrinsicContentSize: NSSize {
        guard let selectedItem, let cell = cell as? NSPopUpButtonCell else { return super.intrinsicContentSize }
        let image = selectedItem.image
        let metrics = Metrics(title: title, imageSize: image?.size, font: font, controlSize: controlSize,
                              bezel: cell.bezelStyle, arrow: cell.arrowPosition.rawValue,
                              position: cell.imagePosition, hoverBorder: showsBorderOnlyWhileMouseInside)
        if let measurement, measurement.metrics == metrics { return measurement.size }
        let probe = NSPopUpButton()
        probe.addItem(withTitle: metrics.title)
        guard let item = probe.item(at: 0), let probeCell = probe.cell as? NSPopUpButtonCell else {
            return super.intrinsicContentSize
        }
        item.image = image
        probe.controlSize = metrics.controlSize
        probe.font = metrics.font
        probeCell.bezelStyle = metrics.bezel
        probeCell.arrowPosition = cell.arrowPosition
        probeCell.imagePosition = metrics.position
        probe.showsBorderOnlyWhileMouseInside = metrics.hoverBorder
        probe.sizeToFit()
        let size = probe.intrinsicContentSize
        measurement = (metrics, size)
        return size
    }
}
