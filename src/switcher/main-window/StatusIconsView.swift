import Cocoa

final class StatusIconsView: NSView {
    enum Space: Equatable {
        struct Number: Equatable {
            let value: Int32

            init?(_ index: Int?) {
                guard let index, index > 0, let valid = Int32(exactly: index) else { return nil }
                value = valid
            }
        }

        case suppressed, unknown, all, numbered(Number)

        init(show: Bool, all: Bool, first: Int?) {
            if !show { self = .suppressed }
            else if all { self = .all }
            else if let number = Number(first) { self = .numbered(number) }
            else { self = .unknown }
        }

        var symbol: String? {
            switch self {
            case .suppressed, .unknown: return nil
            case .all: return Symbols.circledStar.rawValue
            case .numbered(let number):
                let index = Int(number.value) - 1
                return Self.numbers.indices.contains(index) ? Self.numbers[index] : Symbols.circledStar.rawValue
            }
        }

        var tooltip: String? {
            switch self {
            case .suppressed, .unknown: nil
            case .all: NSLocalizedString("Window is on every Space", comment: "")
            case .numbered(let number): String(format: NSLocalizedString("Window is on Space %d", comment: ""), number.value)
            }
        }

        // The bundled font uses noncontiguous private code points for the first ten digits.
        static let numbers = "􀀺􀀼􀀾􀁀􀁂􀁄􀁆􀁈􀁊􀓵􀓶􀓷􀓸􀓹􀓺􀓻􀓼􀓽􀓾􀓿􀔀􀔁􀔂􀔃􀔄􀔅􀔆􀔇􀔈􀔉".map(String.init)
    }

    struct State: Equatable {
        let space: Space
        let hidden: Bool
        let fullscreen: Bool
        let minimized: Bool

        var count: Int {
            (space.symbol == nil ? 0 : 1) + (hidden ? 1 : 0) + (fullscreen ? 1 : 0) + (minimized ? 1 : 0)
        }
    }

    private struct Palette {
        let size: CGFloat
        let color: NSColor
        let glyphs: [String: NSAttributedString]
        let cellSize: NSSize

        init(size: CGFloat, color: NSColor) {
            self.size = size
            self.color = color
            let attributes = Symbols.attributes(size: size, color: color)
            let symbols: [Symbols] = [.circledPlusSign, .circledMinusSign, .circledSlashSign, .circledStar]
            glyphs = Dictionary(uniqueKeysWithValues: (symbols.map(\.rawValue) + Space.numbers).map {
                ($0, NSAttributedString(string: $0, attributes: attributes))
            })
            cellSize = NSAttributedString(string: Symbols.circledNumber0.rawValue, attributes: attributes).size()
        }
    }

    private static var palette = Palette(size: 16, color: .labelColor)
    static func prepare(size: CGFloat, color: NSColor) {
        guard size != palette.size || color != palette.color else { return }
        palette = Palette(size: size, color: color)
    }

    private(set) var state = State(space: .suppressed, hidden: false, fullscreen: false, minimized: false)
    private var tooltipsDirty = true
    private var tooltipStrings: [NSView.ToolTipTag: String] = [:]
    override var isFlipped: Bool { true }
    var totalWidth: CGFloat { CGFloat(state.count) * Self.palette.cellSize.width }

    // periphery:ignore - AppKit private override
    @objc func _windowChangedKeyState() {}
    // periphery:ignore - AppKit private override
    @objc func _layoutSubtreeWithOldSize(_ oldSize: NSSize) {}

    func update(_ next: State) {
        guard next != state else { return }
        state = next
        tooltipsDirty = true
        needsDisplay = true
    }

    func layoutIcons(hWidth: CGFloat, hHeight: CGFloat, edgeInsets: CGFloat) {
        let indicatorSpace = totalWidth
        let isLTR = NSApplication.shared.userInterfaceLayoutDirection == .leftToRight
        let x = isLTR ? edgeInsets + hWidth - indicatorSpace : edgeInsets
        let target = NSRect(x: x, y: edgeInsets, width: indicatorSpace, height: hHeight)
        if frame != target {
            frame = target
            tooltipsDirty = true
        }
        needsDisplay = true
    }

    func ensureTooltipsInstalled() {
        guard tooltipsDirty else { return }
        tooltipsDirty = false
        removeAllToolTips()
        tooltipStrings.removeAll(keepingCapacity: true)
        forEachVisibleIcon { icon, rect in
            guard let tooltip = icon.tooltip else { return }
            tooltipStrings[addToolTip(rect, owner: self, userData: nil)] = tooltip
        }
    }

    private enum Icon {
        case space(Space), hidden, fullscreen, minimized

        var symbol: String? {
            switch self {
            case .space(let space): space.symbol
            case .hidden: Symbols.circledSlashSign.rawValue
            case .fullscreen: Symbols.circledPlusSign.rawValue
            case .minimized: Symbols.circledMinusSign.rawValue
            }
        }

        var tooltip: String? {
            switch self {
            case .space(let space): space.tooltip
            case .hidden: NSLocalizedString("App is hidden", comment: "")
            case .fullscreen: NSLocalizedString("Window is fullscreen", comment: "")
            case .minimized: NSLocalizedString("Window is minimized", comment: "")
            }
        }
    }

    private func forEachVisibleIcon(_ body: (Icon, NSRect) -> Void) {
        let size = Self.palette.cellSize
        let isLTR = NSApplication.shared.userInterfaceLayoutDirection == .leftToRight
        let y = ((frame.height - size.height) / 2).rounded()
        var offset: CGFloat = 0
        func visit(_ icon: Icon) {
            let x = isLTR ? frame.width - offset - size.width : offset
            body(icon, NSRect(origin: NSPoint(x: x, y: y), size: size))
            offset += size.width
        }
        if state.space.symbol != nil { visit(.space(state.space)) }
        if state.hidden { visit(.hidden) }
        if state.fullscreen { visit(.fullscreen) }
        if state.minimized { visit(.minimized) }
    }

    // periphery:ignore - NSViewToolTipOwner
    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        tooltipStrings[tag] ?? ""
    }

    override func draw(_ dirtyRect: NSRect) {
        guard state.count > 0 else { return }
        forEachVisibleIcon { icon, rect in
            if let symbol = icon.symbol { Self.palette.glyphs[symbol]?.draw(at: rect.origin) }
        }
    }
}
