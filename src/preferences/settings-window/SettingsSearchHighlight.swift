import Cocoa

final class SettingsSearchHighlightTarget {
    private let matchRanges: (SettingsSearch.Query) -> [Range<Int>]
    private let applyHighlight: ([Range<Int>]) -> Void
    private let clearHighlight: () -> Void

    init(_ matchRanges: @escaping (SettingsSearch.Query) -> [Range<Int>], _ applyHighlight: @escaping ([Range<Int>]) -> Void, _ clearHighlight: @escaping () -> Void) {
        self.matchRanges = matchRanges
        self.applyHighlight = applyHighlight
        self.clearHighlight = clearHighlight
    }

    convenience init(_ hasMatch: @escaping (SettingsSearch.Query) -> Bool, _ applyHighlight: @escaping () -> Void, _ clearHighlight: @escaping () -> Void) {
        self.init({ query in
            hasMatch(query) ? [0..<1] : []
        }, { _ in
            applyHighlight()
        }, clearHighlight)
    }

    func hasMatch(_ query: SettingsSearch.Query) -> Bool {
        !matchRanges(query).isEmpty
    }

    @discardableResult
    func updateHighlight(_ query: SettingsSearch.Query) -> Bool {
        let ranges = matchRanges(query)
        if ranges.isEmpty {
            clearHighlight()
        } else {
            applyHighlight(ranges)
        }
        return !ranges.isEmpty
    }

    func clear() {
        clearHighlight()
    }
}

enum SettingsSearchHighlight {
    private static let roundedHighlightLayerName = "settingsSearchRoundedHighlight"

    static func highlightTarget(_ textField: NSTextField) -> SettingsSearchHighlightTarget? {
        guard !textField.stringValue.isEmpty else { return nil }
        var isHighlighted = false
        return SettingsSearchHighlightTarget({ query in
            query.ranges(in: textField.stringValue)
        }, { ranges in
            let text = HighlightedText(textField.stringValue, matching: ranges)
            // AppKit overrides selection colors when a sidebar label is given an explicit font.
            textField.attributedStringValue = text.attributed()
            applyRoundedHighlights(to: textField, text)
            isHighlighted = true
        }, {
            guard isHighlighted else { return }
            // Self-assignment discards the cell's attributed text without losing edits.
            textField.stringValue = textField.stringValue
            clearRoundedHighlights(from: textField)
            isHighlighted = false
        })
    }

    static func highlightTarget(_ label: LightLabel) -> SettingsSearchHighlightTarget? {
        guard !label.stringValue.isEmpty else { return nil }
        return SettingsSearchHighlightTarget({ $0.ranges(in: label.stringValue) }, label.highlight, { label.highlight([]) })
    }

    private static func clearRoundedHighlights(from view: NSView) {
        view.layer?.sublayers?.filter { $0.name == roundedHighlightLayerName }.forEach { $0.removeFromSuperlayer() }
    }

    private static func applyRoundedHighlights(to field: NSTextField, _ text: HighlightedText) {
        clearRoundedHighlights(from: field)
        guard !text.ranges.isEmpty else { return }
        field.layoutSubtreeIfNeeded()
        let rect = field.cell?.drawingRect(forBounds: field.bounds) ?? field.bounds
        guard rect.width > 0, rect.height > 0 else { return }
        field.wantsLayer = true
        let font = field.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        for box in text.backgrounds(for: text.attributed([.font: font]), in: rect, placement: .field,
                                    rtl: field.userInterfaceLayoutDirection == .rightToLeft,
                                    lines: field.maximumNumberOfLines, mode: field.lineBreakMode) {
            let layer = noAnimation { CAShapeLayer() }
            layer.name = roundedHighlightLayerName
            layer.fillColor = Appearance.searchMatchHighlightColor.cgColor
            layer.path = CGPath(roundedRect: box, cornerWidth: 4, cornerHeight: 4, transform: nil)
            field.layer?.insertSublayer(layer, at: 0)
        }
    }
}
